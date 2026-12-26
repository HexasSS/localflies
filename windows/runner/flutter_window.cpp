#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project, Start start)
    : start_(start), project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  ListenToSettings();
  background_.Attach(GetHandle(), start_ == Start::kInTray, [this](bool hidden) {
    if (channel_) {
      channel_->InvokeMethod(hidden ? "hidden" : "shown", nullptr);
    }
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (start_ == Start::kShown) {
      this->Show();
    } else if (start_ == Start::kMinimized && !IsWindowVisible(GetHandle())) {
      // Unless the person opened it again before this first frame.
      ShowWindow(GetHandle(), SW_SHOWMINNOACTIVE);
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::ListenToSettings() {
  channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "localfiles/windows",
          &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "show") {
      background_.ShowIfHidden();
      result->Success();
      return;
    }
    const auto* values =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (call.method_name() != "apply" || !values) {
      result->NotImplemented();
      return;
    }
    const auto is = [values](const char* name) {
      const auto found = values->find(flutter::EncodableValue(name));
      if (found == values->end()) return false;
      const bool* value = std::get_if<bool>(&found->second);
      return value && *value;
    };
    if (!background_.Apply(is("startWithWindows"), is("keepInTray"),
                           is("turnedOn"))) {
      result->Error("refused", "Windows did not save the setting.");
      return;
    }
    result->Success(
        flutter::EncodableValue(Background::IsStartBlocked()));
  });
}

void FlutterWindow::OnDestroy() {
  channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Before Flutter, which would end the app when the window is closed.
  if (const std::optional<LRESULT> handled =
          background_.Handle(message, wparam, lparam)) {
    return *handled;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
