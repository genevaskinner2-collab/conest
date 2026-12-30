#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <shellapi.h>

#include <cstdint>
#include <memory>
#include <string>

#include "network_cost.h"
#include "win32_window.h"
#if defined(CONEST_LAB_NATIVE_FRAME_OBSERVER)
#include "lab_frame_observer.h"
#endif

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

  // Started at login (--hidden): the window stays hidden, in the tray,
  // until Dart shows it (it does when there is no tray).
  void SetStartHidden(bool hidden) { start_hidden_ = hidden; }
#if defined(CONEST_LAB_NATIVE_FRAME_OBSERVER)
  void EnableLabFrameObservation() { lab_observer_enabled_ = true; }
#endif

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
#if defined(CONEST_LAB_NATIVE_FRAME_OBSERVER)
  void ObserveLabFrame(LabFrameEvent event);
  bool lab_observer_enabled_ = false;
  LabFrameObserver lab_observer_{true};
  UINT_PTR lab_observer_timer_ = 0;
  unsigned lab_observer_ticks_ = 0;
#endif
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // dev.conest.conest/window: closing to the tray (setCloseToTray), show
  // and quit; "quitRequested" goes to Dart from the tray menu.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      network_cost_channel_;
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
      network_cost_reply_;
  WindowsNetworkCost::Owner network_cost_;
  void ReplyNetworkCost(DWORD value);

  // A queued redraw belongs to this HWND and the current Dart listener.
  int64_t redraw_generation_ = 0;
  bool redraw_listener_ = false;
  bool redraw_pending_ = false;
  bool redraw_posted_ = false;
  uintptr_t redraw_ticket_ = 0;
  void RequestRedraw();
  void RedrawIfVisible();

  UINT taskbar_created_ = 0;
  UINT_PTR tray_retry_ = 0;
  UINT_PTR tray_turn_ = WM_APP + 3;
  std::wstring tray_tooltip_;
  bool tray_wanted_ = false;
  void CancelTrayRetry();
  void InstallTrayIcon(bool restoring);
  bool close_to_tray_ = false;
  bool start_hidden_ = false;
  bool tray_added_ = false;
  NOTIFYICONDATAW tray_icon_ = {};
  std::wstring tray_show_label_ = L"Show Conest";
  std::wstring tray_quit_label_ = L"Quit";
  // The chat of the notification last shown from the tray icon.
  std::string notified_chat_;

  void SetTray(bool enabled, const std::wstring& tooltip);
  void ShowFromTray();
  void ShowTrayMenu();
  bool Notify(const std::string& chat, const std::wstring& title,
              const std::wstring& body, bool silent = false);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
