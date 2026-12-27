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
constexpr UINT_PTR kCloseTimer = 0x6c67;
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

std::wstring ProgramOf(DWORD id) {
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, id);
  if (process == nullptr) return L"";
  const std::wstring path = ProgramPath(process);
  CloseHandle(process);
  return path;
}

void Tell(const wchar_t* text) {
  MessageBoxW(nullptr, text, L"localflies",
              MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
}

constexpr const wchar_t kAsAdministrator[] =
    L"localflies is already running as administrator. Quit that one first.";

}  // namespace

bool Background::ClaimSingleInstance(const wchar_t* title, bool from_startup) {
  // Owned until the process ends, so it is never closed or released. Only
  // the access to wait is asked for, which a copy run as administrator gives.
  HANDLE mutex = CreateMutexExW(nullptr, kMutex, 0, SYNCHRONIZE);
  if (mutex == nullptr) {
    if (GetLastError() != ERROR_ACCESS_DENIED) return true;
    if (!from_startup) Tell(kAsAdministrator);
    return false;
  }
  // Also true when the one that owned it has ended.
  const auto owns = [mutex](DWORD milliseconds) {
    const DWORD result = WaitForSingleObject(mutex, milliseconds);
    return result == WAIT_OBJECT_0 || result == WAIT_ABANDONED;
  };
  if (owns(0)) return true;

  // The other one may still be starting, or already closing.
  const ULONGLONG deadline = GetTickCount64() + 20000;
  do {
    HWND other = FindWindowW(kWindowClass, title);
    if (other != nullptr) {
      DWORD id = 0;
      GetWindowThreadProcessId(other, &id);
      const std::wstring theirs = ProgramOf(id);
      const std::wstring ours = ProgramPath(GetCurrentProcess());
      if (!theirs.empty() && lstrcmpiW(theirs.c_str(), ours.c_str()) != 0) {
        if (from_startup) return false;
        const std::wstring question =
            L"localflies is already running from another folder:\n\n" +
            theirs +
            L"\n\nClose that one and open this one? A copy it is making stops.";
        if (MessageBoxW(nullptr, question.c_str(), L"localflies",
                        MB_YESNO | MB_ICONQUESTION | MB_SETFOREGROUND) !=
            IDYES) {
          return false;
        }
        if (!PostMessageW(other, RegisterWindowMessageW(kQuitMessage), 0, 0) &&
            GetLastError() == ERROR_ACCESS_DENIED) {
          Tell(kAsAdministrator);
          return false;
        }
        if (owns(10000)) return true;
        // Unless yet another copy has taken its place meanwhile.
        DWORD now = 0;
        GetWindowThreadProcessId(FindWindowW(kWindowClass, title), &now);
        if (now == id) {
          Tell(L"The other one did not close. Quit it from its icon near the "
               L"clock, then try again.");
        }
        return false;
      }
      if (from_startup) return false;
      AllowSetForegroundWindow(id);
      // Answered with 1 only by a window that is there to stay.
      DWORD_PTR shown = 0;
      if (SendMessageTimeoutW(other, RegisterWindowMessageW(kShowMessage), 0,
                              0, SMTO_ABORTIFHUNG, 2000, &shown)) {
        if (shown == 1) return false;
      } else if (GetLastError() == ERROR_ACCESS_DENIED) {
        Tell(kAsAdministrator);
        return false;
      }
    }
    if (owns(100)) return true;
  } while (GetTickCount64() < deadline);
  if (!from_startup) {
    Tell(L"localflies is already running, but does not answer. End it in Task "
         L"Manager, then try again.");
  }
  return false;
}

void Background::Attach(HWND window, bool start_in_tray,
                        std::function<void(bool)> on_hidden) {
  window_ = window;
  on_hidden_ = std::move(on_hidden);
  taskbar_created_ = RegisterWindowMessageW(L"TaskbarCreated");
  // So that a copy without administrator rights can reach one with them.
  for (const wchar_t* name : {kShowMessage, kQuitMessage}) {
    ChangeWindowMessageFilterEx(window, RegisterWindowMessageW(name),
                                MSGFLT_ALLOW, nullptr);
  }
  keep_in_tray_ = hidden_ = start_in_tray;
  if (keep_in_tray_) AddIcon();
}

bool Background::Apply(bool start_with_windows, bool keep_in_tray,
                       bool turned_on) {
  // The entry first, so that nothing changes when Windows refuses it.
  if (!WriteEntry(start_with_windows, keep_in_tray, turned_on)) return false;
  keep_in_tray_ = keep_in_tray;
  if (keep_in_tray_) {
    AddIcon();
  } else {
    // Never without a window and without an icon.
    ShowIfHidden();
    RemoveIcon();
  }
  return true;
}

void Background::ShowIfHidden() {
  if (hidden_) Show();
}

bool Background::WriteEntry(bool start_with_windows, bool keep_in_tray,
                            bool turned_on) {
  if (!start_with_windows) {
    const LSTATUS status =
        RegDeleteKeyValueW(HKEY_CURRENT_USER, kRunKey, kEntry);
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  // Written every time, because every version is extracted to a new folder.
  const std::wstring command =
      L"\"" + ProgramPath(GetCurrentProcess()) + L"\" " +
      (keep_in_tray ? kTrayArgument : kMinimizedArgument);
  if (RegSetKeyValueW(
          HKEY_CURRENT_USER, kRunKey, kEntry, REG_SZ, command.c_str(),
          static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) !=
      ERROR_SUCCESS) {
    return false;
  }
  if (turned_on) {
    RegDeleteKeyValueW(HKEY_CURRENT_USER, kApprovedKey, kEntry);
  }
  return true;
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
  if (message == WM_CLOSE) {
    if (!keep_in_tray_ || quitting_) {
      closing_ = true;
      if (CancelDialog()) return 0;
      return std::nullopt;
    }
    ShowWindow(window_, SW_HIDE);
    AddIcon();
    hidden_ = true;
    on_hidden_(true);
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
  if (message == WM_TIMER && wparam == kCloseTimer) {
    KillTimer(window_, kCloseTimer);
    PostMessageW(window_, WM_CLOSE, 0, 0);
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
    if (closing_ || quitting_) return 0;
    Show();
    return 1;
  }
  if (message == RegisterWindowMessageW(kQuitMessage)) {
    Quit();
    return 0;
  }
  return std::nullopt;
}

bool Background::CancelDialog() {
  // The innermost one that takes input, or the window itself without any.
  HWND dialog = GetWindow(window_, GW_ENABLEDPOPUP);
  if (dialog == nullptr || dialog == window_ || !IsWindowVisible(dialog)) {
    return false;
  }
  // One that insists on an answer does not hold up the end for ever.
  if (++cancels_ > 50) return false;
  PostMessageW(dialog, WM_CLOSE, 0, 0);
  SetTimer(window_, kCloseTimer, 100, nullptr);
  return true;
}

void Background::AddIcon() {
  if (has_icon_) return;
  NOTIFYICONDATAW data = IconData(window_);
  // A change of scaling also announces a new taskbar, while the icon is still
  // there and adding it again would fail.
  Shell_NotifyIconW(NIM_DELETE, &data);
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
  if (!hidden_) return;
  hidden_ = false;
  on_hidden_(false);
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
