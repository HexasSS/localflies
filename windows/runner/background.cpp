#include "background.h"

#include <shellapi.h>

#include <string>
#include <utility>

#include "resource.h"

namespace {

// The app's old name, as in other identifiers.
constexpr const wchar_t kMutex[] = L"Local\\localfiles-pc";
constexpr const wchar_t kShowMessage[] = L"localfiles-show";
constexpr const wchar_t kQuitMessage[] = L"localfiles-quit";
constexpr const wchar_t kWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr const wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr const wchar_t kApprovedKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\"
    L"StartupApproved\\Run";
constexpr const wchar_t kEntry[] = L"localflies";

constexpr UINT kIconMessage = WM_APP + 1;
constexpr UINT_PTR kRetryTimer = 0x6c66;
constexpr UINT kOpenCommand = 1;
constexpr UINT kQuitCommand = 2;

std::wstring ProgramPath(HANDLE process) {
  wchar_t path[32768];
  DWORD length = 32768;
  if (!QueryFullProcessImageNameW(process, 0, path, &length)) return L"";
  return std::wstring(path, length);
}

NOTIFYICONDATAW IconData(HWND window) {
  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = 1;
  return data;
}

}  // namespace

bool Background::ClaimSingleInstance(const wchar_t* title, bool from_startup) {
  // Held until the process ends, so it is never closed.
  HANDLE mutex = CreateMutexW(nullptr, FALSE, kMutex);
  if (mutex == nullptr || GetLastError() != ERROR_ALREADY_EXISTS) return true;

  // The other one may still be starting.
  HWND other = nullptr;
  for (int i = 0; i < 50 && other == nullptr; i++) {
    other = FindWindowW(kWindowClass, title);
    if (other == nullptr) Sleep(100);
  }
  if (other == nullptr) return false;

  DWORD id = 0;
  GetWindowThreadProcessId(other, &id);
  HANDLE process = OpenProcess(
      PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, id);
  const std::wstring theirs = process ? ProgramPath(process) : L"";
  const std::wstring ours = ProgramPath(GetCurrentProcess());
  bool take_over = false;
  if (theirs.empty() || lstrcmpiW(theirs.c_str(), ours.c_str()) == 0) {
    if (!from_startup) {
      AllowSetForegroundWindow(id);
      PostMessageW(other, RegisterWindowMessageW(kShowMessage), 0, 0);
    }
  } else if (!from_startup) {
    const std::wstring question =
        L"localflies is already running from another folder:\n\n" + theirs +
        L"\n\nClose that one and open this one? A copy it is making stops.";
    if (MessageBoxW(nullptr, question.c_str(), L"localflies",
                    MB_YESNO | MB_ICONQUESTION | MB_SETFOREGROUND) == IDYES) {
      PostMessageW(other, RegisterWindowMessageW(kQuitMessage), 0, 0);
      take_over = WaitForSingleObject(process, 10000) == WAIT_OBJECT_0;
      if (!take_over) {
        MessageBoxW(nullptr,
                    L"The other one did not close. Quit it from its icon near "
                    L"the clock, then try again.",
                    L"localflies", MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
      }
    }
  }
  if (process) CloseHandle(process);
  return take_over;
}

void Background::Attach(HWND window, bool start_in_tray,
                        std::function<void()> on_hidden) {
  window_ = window;
  on_hidden_ = std::move(on_hidden);
  taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
  keep_in_tray_ = start_in_tray;
  if (keep_in_tray_) AddIcon();
}

bool Background::Apply(bool start_with_windows, bool keep_in_tray,
                       bool turned_on) {
  keep_in_tray_ = keep_in_tray;
  if (keep_in_tray_) {
    AddIcon();
  } else {
    // Never without a window and without an icon.
    if (has_icon_ && !IsWindowVisible(window_)) Show();
    RemoveIcon();
  }

  if (!start_with_windows) {
    const LSTATUS status = RegDeleteKeyValueW(HKEY_CURRENT_USER, kRunKey, kEntry);
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  // Written every time, because every version is extracted to a new folder.
  const std::wstring command =
      L"\"" + ProgramPath(GetCurrentProcess()) + L"\" " +
      (keep_in_tray ? kTrayArgument : kMinimizedArgument);
  if (turned_on) {
    RegDeleteKeyValueW(HKEY_CURRENT_USER, kApprovedKey, kEntry);
  }
  return RegSetKeyValueW(
             HKEY_CURRENT_USER, kRunKey, kEntry, REG_SZ, command.c_str(),
             static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) ==
         ERROR_SUCCESS;
}

bool Background::IsStartBlocked() {
  BYTE value[64];
  DWORD size = sizeof(value);
  // An odd first byte means turned off.
  return RegGetValueW(HKEY_CURRENT_USER, kApprovedKey, kEntry,
                      RRF_RT_REG_BINARY, nullptr, value,
                      &size) == ERROR_SUCCESS &&
         size > 0 && (value[0] & 1) != 0;
}

std::optional<LRESULT> Background::Handle(UINT message, WPARAM wparam,
                                          LPARAM lparam) {
  if (window_ == nullptr) return std::nullopt;
  if (message == WM_CLOSE && keep_in_tray_ && !quitting_) {
    ShowWindow(window_, SW_HIDE);
    AddIcon();
    on_hidden_();
    return 0;
  }
  if (message == WM_DESTROY) {
    RemoveIcon();
    window_ = nullptr;
    return std::nullopt;
  }
  if (message == WM_TIMER && wparam == kRetryTimer) {
    KillTimer(window_, kRetryTimer);
    if (keep_in_tray_) AddIcon();
    return 0;
  }
  if (message == kIconMessage) {
    if (lparam == WM_LBUTTONUP) Show();
    if (lparam == WM_RBUTTONUP) ShowMenu();
    return 0;
  }
  // Explorer restarted, and its icons are gone.
  if (message == taskbar_created_) {
    has_icon_ = false;
    if (keep_in_tray_) AddIcon();
    return 0;
  }
  if (message == RegisterWindowMessageW(kShowMessage)) {
    Show();
    return 0;
  }
  if (message == RegisterWindowMessageW(kQuitMessage)) {
    Quit();
    return 0;
  }
  return std::nullopt;
}

void Background::AddIcon() {
  if (has_icon_) return;
  NOTIFYICONDATAW data = IconData(window_);
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  data.uCallbackMessage = kIconMessage;
  data.hIcon = static_cast<HICON>(LoadImageW(
      GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
      LR_SHARED));
  lstrcpynW(data.szTip, L"localflies", ARRAYSIZE(data.szTip));
  has_icon_ = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  // Right after signing in, the taskbar may not take icons yet.
  if (!has_icon_) SetTimer(window_, kRetryTimer, 2000, nullptr);
}

void Background::RemoveIcon() {
  KillTimer(window_, kRetryTimer);
  if (!has_icon_) return;
  NOTIFYICONDATAW data = IconData(window_);
  Shell_NotifyIconW(NIM_DELETE, &data);
  has_icon_ = false;
}

void Background::Show() {
  ShowWindow(window_, IsIconic(window_) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(window_);
}

void Background::Quit() {
  quitting_ = true;
  PostMessageW(window_, WM_CLOSE, 0, 0);
}

void Background::ShowMenu() {
  HMENU menu = CreatePopupMenu();
  if (menu == nullptr) return;
  AppendMenuW(menu, MF_STRING, kOpenCommand, L"Open localflies");
  AppendMenuW(menu, MF_STRING, kQuitCommand, L"Quit");
  POINT point;
  GetCursorPos(&point);
  // Without this the menu stays open when the person clicks elsewhere.
  SetForegroundWindow(window_);
  const BOOL command =
      TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, point.x, point.y, 0,
                     window_, nullptr);
  DestroyMenu(menu);
  if (command == static_cast<BOOL>(kOpenCommand)) Show();
  if (command == static_cast<BOOL>(kQuitCommand)) Quit();
}
