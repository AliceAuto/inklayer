#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

namespace {
// Private WM_COPYDATA discriminator for warm inklayer:// links.
constexpr ULONG_PTR kDeepLinkCopyDataId = 0x494C4B31;  // "ILK1"
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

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

  deeplink_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "app.inklayer.flutter/deeplink",
          &flutter::StandardMethodCodec::GetInstance());
  deeplink_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "bringToFront") {
          BringToFront();
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  if (!pending_deeplink_.empty()) {
    SendDeepLink(pending_deeplink_);
    pending_deeplink_.clear();
  }

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  ink_overlay_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "app.inklayer.flutter/ink_overlay",
          &flutter::StandardMethodCodec::GetInstance());
  ink_overlay_ = std::make_unique<NativeInkOverlay>(
      flutter_controller_->view()->GetNativeWindow(), GetHandle(),
      ink_overlay_channel_.get());
  ink_overlay_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "configure") {
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            ink_overlay_->Configure(*args);
          }
          result->Success();
        } else {
          result->NotImplemented();
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::SendDeepLink(const std::string& url) {
  if (!deeplink_channel_) {
    pending_deeplink_ = url;
    return;
  }
  deeplink_channel_->InvokeMethod(
      "link", std::make_unique<flutter::EncodableValue>(url));
}

void FlutterWindow::BringToFront() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  if (IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  } else {
    ShowWindow(hwnd, SW_SHOW);
  }
  SetForegroundWindow(hwnd);
}

void FlutterWindow::OnDestroy() {
  ink_overlay_.reset();
  ink_overlay_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
    case WM_COPYDATA: {
      const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (data != nullptr && data->dwData == kDeepLinkCopyDataId &&
          data->lpData != nullptr && data->cbData > 0) {
        const auto* bytes = static_cast<const char*>(data->lpData);
        SendDeepLink(std::string(bytes, data->cbData));
        BringToFront();
        return 0;
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
