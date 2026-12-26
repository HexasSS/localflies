#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>

#include "background.h"
#include "win32_window.h"

// A window that hosts a Flutter view, and can go on running while hidden.
class FlutterWindow : public Win32Window {
 public:
  // How the window first appears.
  enum class Start { kShown, kMinimized, kInTray };

  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  FlutterWindow(const flutter::DartProject& project, Start start);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Answers the Dart side about starting with Windows and the icon.
  void ListenToSettings();

  Start start_;
  Background background_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
