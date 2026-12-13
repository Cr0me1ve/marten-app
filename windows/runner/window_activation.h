#ifndef RUNNER_WINDOW_ACTIVATION_H_
#define RUNNER_WINDOW_ACTIVATION_H_

#include <windows.h>

namespace marten {

// Request that Windows reveal and raise the existing application window.
bool RequestWindowActivation(HWND window) noexcept;

bool HandleTrayWindowActivation(HWND window, UINT message, LPARAM event) noexcept;

}  // namespace marten

#endif  // RUNNER_WINDOW_ACTIVATION_H_
