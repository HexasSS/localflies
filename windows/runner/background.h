#ifndef RUNNER_BACKGROUND_H_
#define RUNNER_BACKGROUND_H_

#include <windows.h>

#include <functional>
#include <optional>

// What keeps the photo backup going without an open window: the icon near the
// clock, starting with Windows, and running only once. Plain Win32, so that it
// can be tried without Flutter.
class Background {
 public:
  // Passed by the entry that starts the app with Windows.
  static constexpr const wchar_t kTrayArgument[] = L"--tray";
  static constexpr const wchar_t kMinimizedArgument[] = L"--minimized";

  // False when this process must end, because the app is already running. A
  // running copy from the same folder is shown instead. One from another folder,
  // usually an older version, is closed if the person says so.
  static bool ClaimSingleInstance(const wchar_t* title, bool from_startup);

  // |window| is the app's window. |on_hidden| is told when closing it only hid
  // it, and when it is back. With |start_in_tray| the icon is there at once.
  void Attach(HWND window, bool start_in_tray,
              std::function<void(bool)> on_hidden);

  // Writes the entry that starts this copy of the app with Windows, or removes
  // it, and adds or removes the icon. |turned_on| is true when the person just
  // switched starting with Windows on, which also lifts a block set in Task
  // Manager. False when Windows refused to save the entry.
  bool Apply(bool start_with_windows, bool keep_in_tray, bool turned_on);

  // Brings back a window that was closed to the icon, or started there.
  void ShowIfHidden();

  // Whether the person turned the entry off in Task Manager or in Settings.
  static bool IsStartBlocked();

  // The result, when the message needs no further handling.
  std::optional<LRESULT> Handle(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  static bool WriteEntry(bool start_with_windows, bool keep_in_tray,
                         bool turned_on);
  // Folder and file dialogs run on another thread, and the app cannot end while
  // one is open. True while one is still closing, and then WM_CLOSE comes again.
  bool CancelDialog();
  void AddIcon();
  void RemoveIcon();
  void Show();
  void Quit();
  void ShowMenu();

  HWND window_ = nullptr;
  std::function<void(bool)> on_hidden_;
  bool keep_in_tray_ = false;
  bool has_icon_ = false;
  bool hidden_ = false;
  bool quitting_ = false;
  bool closing_ = false;
  int cancels_ = 0;
  UINT taskbar_created_ = 0;
};

#endif  // RUNNER_BACKGROUND_H_
