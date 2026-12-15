#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

#include "native_ink_overlay.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native inklayer:// bridge. The same channel receives warm deep links from
  // a second instance and lets Dart ask the runner to restore the window.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      deeplink_channel_;
  std::string pending_deeplink_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      ink_overlay_channel_;
  std::unique_ptr<NativeInkOverlay> ink_overlay_;

  void SendDeepLink(const std::string& url);
  void BringToFront();
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
