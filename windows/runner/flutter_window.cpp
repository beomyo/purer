#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <cstdio>
#include <cwchar>
#include <optional>
#include <string>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

namespace {

// The window toggles itself between the normal framed window and a borderless
// fullscreen window. This mirrors the Android app's "full screen" setting,
// which hides the system bars; on the desktop the whole window goes fullscreen.
constexpr char kWindowChannelName[] = "io.github.beomyo/purer/window_win";
constexpr wchar_t kBoundsFileName[] = L"window_bounds.txt";

// Reads the persisted normal window rectangle (x y w h) next to the executable.
bool ReadSavedBounds(RECT* out) {
  wchar_t path[MAX_PATH];
  const DWORD length = ::GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (length == 0 || length >= static_cast<DWORD>(MAX_PATH)) return false;
  wchar_t* slash = wcsrchr(path, L'\\');
  if (slash == nullptr) return false;
  *(slash + 1) = L'\0';
  wcscat_s(path, MAX_PATH, kBoundsFileName);

  FILE* file = nullptr;
  if (_wfopen_s(&file, path, L"rb") != 0 || file == nullptr) return false;
  long x = 0, y = 0, w = 0, h = 0;
  const int read = fscanf_s(file, "%ld %ld %ld %ld", &x, &y, &w, &h);
  fclose(file);
  if (read != 4 || w <= 0 || h <= 0) return false;

  // Only accept bounds that intersect a monitor, so a window remembered on a
  // display that is no longer attached does not open off-screen.
  RECT candidate = {static_cast<LONG>(x), static_cast<LONG>(y),
                    static_cast<LONG>(x + w), static_cast<LONG>(y + h)};
  HMONITOR monitor = ::MonitorFromRect(&candidate, MONITOR_DEFAULTTONULL);
  if (monitor == nullptr) return false;

  // Leave room for the title bar; a saved position can otherwise put it above
  // the top of the monitor.
  MONITORINFO info = {};
  info.cbSize = static_cast<DWORD>(sizeof(info));
  ::GetMonitorInfo(monitor, &info);
  const LONG min_visible = 48;
  if (candidate.bottom < info.rcMonitor.top + min_visible) return false;
  if (candidate.top > info.rcMonitor.bottom - min_visible) return false;

  *out = candidate;
  return true;
}

void WriteSavedRect(const RECT& rect) {
  wchar_t path[MAX_PATH];
  const DWORD length = ::GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (length == 0 || length >= static_cast<DWORD>(MAX_PATH)) return;
  wchar_t* slash = wcsrchr(path, L'\\');
  if (slash == nullptr) return;
  *(slash + 1) = L'\0';
  wcscat_s(path, MAX_PATH, kBoundsFileName);

  FILE* file = nullptr;
  if (_wfopen_s(&file, path, L"wb") != 0 || file == nullptr) return;
  fwprintf_s(file, L"%ld %ld %ld %ld\n", static_cast<long>(rect.left),
             static_cast<long>(rect.top),
             static_cast<long>(rect.right - rect.left),
             static_cast<long>(rect.bottom - rect.top));
  fclose(file);
}

void WriteSavedBounds(HWND hwnd) {
  if (hwnd == nullptr || ::IsIconic(hwnd) != 0) return;
  RECT rect;
  if (!::GetWindowRect(hwnd, &rect)) return;
  WriteSavedRect(rect);
}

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  RegisterWindowChannel();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::RegisterWindowChannel() {
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kWindowChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();
        if (method == "setFullscreen") {
          const bool on = call.arguments() != nullptr &&
                          std::holds_alternative<bool>(*call.arguments()) &&
                          std::get<bool>(*call.arguments());
          if (on && !is_fullscreen_) {
            EnterFullscreen();
          } else if (!on && is_fullscreen_) {
            ExitFullscreen();
          }
          result->Success(flutter::EncodableValue(is_fullscreen_));
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::EnterFullscreen() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  // Remember the normal style and placement so ExitFullscreen restores them.
  saved_style_ = ::GetWindowLongPtr(hwnd, GWL_STYLE);
  saved_placement_.length = static_cast<UINT>(sizeof(WINDOWPLACEMENT));
  ::GetWindowPlacement(hwnd, &saved_placement_);
  // Remove the frame and cover the monitor the window is currently on.
  const LONG_PTR popup_style = static_cast<LONG_PTR>(
      (saved_style_ & ~static_cast<LONG_PTR>(WS_OVERLAPPEDWINDOW)) |
      static_cast<LONG_PTR>(WS_POPUP));
  ::SetWindowLongPtr(hwnd, GWL_STYLE, popup_style);
  MONITORINFO monitor_info = {};
  monitor_info.cbSize = static_cast<DWORD>(sizeof(MONITORINFO));
  ::GetMonitorInfo(::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                   &monitor_info);
  const RECT& rect = monitor_info.rcMonitor;
  ::SetWindowPos(hwnd, HWND_TOP, rect.left, rect.top, rect.right - rect.left,
                 rect.bottom - rect.top,
                 SWP_NOOWNERZORDER | SWP_FRAMECHANGED | SWP_SHOWWINDOW);
  is_fullscreen_ = true;
}

void FlutterWindow::ExitFullscreen() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  ::SetWindowLongPtr(hwnd, GWL_STYLE, saved_style_);
  saved_placement_.length = static_cast<UINT>(sizeof(WINDOWPLACEMENT));
  ::SetWindowPlacement(hwnd, &saved_placement_);
  ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED |
                     SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  is_fullscreen_ = false;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::ApplyRestoredGeometry() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) return;
  RECT rect;
  if (ReadSavedBounds(&rect) && !IsFullscreen()) {
    ::SetWindowPos(hwnd, nullptr, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, SWP_NOZORDER | SWP_NOACTIVATE);
  }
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
    case WM_CLOSE:
      // Remember where the window was for the next launch (only while it is a
      // normal framed window).
      if (!is_fullscreen_) {
        WriteSavedBounds(hwnd);
      } else if (saved_placement_.length ==
                     static_cast<UINT>(sizeof(WINDOWPLACEMENT)) &&
                 (saved_placement_.showCmd ==
                      static_cast<UINT>(SW_SHOWNORMAL) ||
                  saved_placement_.showCmd ==
                      static_cast<UINT>(SW_SHOWMAXIMIZED))) {
        // closing while fullscreen: remember the normal placement it returns to
        WriteSavedRect(saved_placement_.rcNormalPosition);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
