#include <flutter/dart_project.h>
#include <windows.h>

#include <cstdlib>

#include "app_links/app_links_plugin_c_api.h"
#include "flutter_window.h"
#include "utils.h"
#include "window_activation.h"

namespace {

constexpr wchar_t kWindowTitle[] = L"Marten";

bool ActivateRunningMarten() {
  HWND window = Win32Window::FindExistingWindow(kWindowTitle);
  if (!marten::RequestWindowActivation(window)) {
    return false;
  }

  SendAppLink(window);
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  if (ActivateRunningMarten()) {
    return EXIT_SUCCESS;
  }

  HANDLE instance_mutex = ::CreateMutexW(nullptr, TRUE, L"Global\\MartenMutex");
  const DWORD mutex_status = ::GetLastError();
  if (instance_mutex == nullptr) {
    return EXIT_FAILURE;
  }
  if (mutex_status == ERROR_ALREADY_EXISTS) {
    ActivateRunningMarten();
    ::CloseHandle(instance_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  const HRESULT com_result = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  int exit_code = EXIT_FAILURE;
  {
    flutter::DartProject project(L"data");
    project.set_dart_entrypoint_arguments(GetCommandLineArguments());

    FlutterWindow window(project);
    Win32Window::Point origin(10, 10);
    Win32Window::Size size(1280, 720);
    if (window.Create(kWindowTitle, origin, size)) {
      window.SetQuitOnClose(true);

      MSG message;
      BOOL result;
      while ((result = ::GetMessageW(&message, nullptr, 0, 0)) > 0) {
        ::TranslateMessage(&message);
        ::DispatchMessageW(&message);
      }
      exit_code = result == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
    }
  }
  if (SUCCEEDED(com_result)) {
    ::CoUninitialize();
  }
  ::ReleaseMutex(instance_mutex);
  ::CloseHandle(instance_mutex);
  return exit_code;
}
