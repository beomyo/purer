#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view, plus the small Win32
// window channel the app uses to toggle a borderless full screen (the desktop
// equivalent of the Android full-screen setting).
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

  // Re-applies the window rectangle saved by the previous run (a no-op on a
  // first launch). Called from main() right after Create().
  void ApplyRestoredGeometry();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Borderless fullscreen. The normal style/placement is remembered so leaving
  // fullscreen restores it exactly.
  void EnterFullscreen();
  void ExitFullscreen();
  bool IsFullscreen() const { return is_fullscreen_; }

  // The channel that lets Dart toggle fullscreen and read/write the bounds.
  void RegisterWindowChannel();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;

  bool is_fullscreen_ = false;
  // The window style/placement to restore when leaving fullscreen.
  LONG_PTR saved_style_ = 0;
  WINDOWPLACEMENT saved_placement_ = {};
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
