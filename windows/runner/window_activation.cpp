#include "window_activation.h"

namespace marten {

bool RequestWindowActivation(HWND window) noexcept {
  if (!::IsWindow(window)) {
    return false;
  }

  const int show_mode = ::IsIconic(window) ? SW_RESTORE : SW_SHOW;
  const bool show_requested = ::ShowWindowAsync(window, show_mode) != FALSE;
  const bool raise_requested =
      ::SetWindowPos(window, HWND_TOP, 0, 0, 0, 0,
                     SWP_ASYNCWINDOWPOS | SWP_SHOWWINDOW | SWP_NOMOVE |
                         SWP_NOSIZE | SWP_NOACTIVATE) != FALSE;
  if (!show_requested && !raise_requested) {
    return false;
  }

  if (!::SetForegroundWindow(window)) {
    FLASHWINFO notification{sizeof(FLASHWINFO), window, FLASHW_TRAY, 1, 0};
    ::FlashWindowEx(&notification);
  }
  return true;
}

bool HandleTrayWindowActivation(HWND window, UINT message, LPARAM event) noexcept {
  // tray_manager 0.5.0 registers this Shell_NotifyIcon callback on the runner.
  if (message != WM_USER + 1 || event != WM_LBUTTONUP) {
    return false;
  }

  RequestWindowActivation(window);
  return true;
}

}  // namespace marten
