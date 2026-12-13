#ifndef NOMINMAX
#define NOMINMAX
#endif

#include "window_activation.h"

#include <windows.h>
#include <shellapi.h>

#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <future>
#include <iostream>
#include <iterator>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr wchar_t kWindowClassName[] = L"MartenWindowActivationRegressionWindow";
constexpr wchar_t kWindowTitle[] = L"Marten window activation regression test";
constexpr wchar_t kMartenRunnerWindowClassName[] =
    L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr wchar_t kMartenWindowTitle[] = L"Marten";
constexpr wchar_t kMartenExecutableName[] = L"Marten.exe";
constexpr DWORD kBlockedWindowWaitMilliseconds = 1000;
constexpr DWORD kThreadShutdownWaitMilliseconds = 3000;
constexpr DWORD kShortcutProcessTimeoutMilliseconds = 15000;

HDESK g_test_desktop = nullptr;
HDESK g_original_desktop = nullptr;
HINSTANCE g_instance = nullptr;
std::wstring g_test_desktop_name;

[[noreturn]] void Fail(const char* message) {
  std::cerr << "FAIL: " << message << '\n';
  std::exit(EXIT_FAILURE);
}

void Check(bool condition, const char* message) {
  if (!condition) {
    Fail(message);
  }
}

LRESULT CALLBACK TestWindowProc(HWND window, UINT message, WPARAM wparam,
                                LPARAM lparam) {
  if (message == WM_DESTROY) {
    ::PostQuitMessage(0);
    return 0;
  }
  return ::DefWindowProcW(window, message, wparam, lparam);
}

void RegisterWindowClass(const wchar_t* class_name) {
  WNDCLASSEXW window_class{};
  window_class.cbSize = sizeof(window_class);
  window_class.lpfnWndProc = TestWindowProc;
  window_class.hInstance = g_instance;
  window_class.lpszClassName = class_name;
  window_class.hCursor = ::LoadCursorW(nullptr, IDC_ARROW);

  Check(::RegisterClassExW(&window_class) != 0,
        "RegisterClassExW failed on the isolated test desktop");
}

void RegisterTestWindowClass() {
  RegisterWindowClass(kWindowClassName);
}

HWND CreateHiddenWindow(const wchar_t* class_name, const wchar_t* title) {
  HWND window = ::CreateWindowExW(
      0, class_name, title, WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
      640, 480, nullptr, nullptr, g_instance, nullptr);
  Check(window != nullptr, "CreateWindowExW failed on the isolated test desktop");
  return window;
}

HWND CreateHiddenTestWindow() {
  return CreateHiddenWindow(kWindowClassName, kWindowTitle);
}

void PumpMessages() {
  MSG message{};
  while (::PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
    ::TranslateMessage(&message);
    ::DispatchMessageW(&message);
  }
}

template <typename Predicate>
bool PumpUntil(Predicate predicate, DWORD timeout_milliseconds) {
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(timeout_milliseconds);
  while (std::chrono::steady_clock::now() < deadline) {
    PumpMessages();
    if (predicate()) {
      return true;
    }
    ::Sleep(5);
  }
  PumpMessages();
  return predicate();
}

void DestroyTestWindow(HWND window) {
  if (::IsWindow(window)) {
    Check(::DestroyWindow(window) != FALSE, "DestroyWindow failed");
    PumpMessages();
  }
}

void TestInvalidWindowIsRejected() {
  const HWND invalid_window =
      reinterpret_cast<HWND>(static_cast<INT_PTR>(0xDEAD));
  Check(!marten::RequestWindowActivation(nullptr),
        "activation must reject a null HWND");
  Check(!marten::RequestWindowActivation(invalid_window),
        "activation must reject a stale or invalid HWND");
}

void TestTrayMessagesAreFilteredAndActivateTheWindow() {
  HWND window = CreateHiddenTestWindow();
  Check(!::IsWindowVisible(window), "test window must start hidden");

  Check(!marten::HandleTrayWindowActivation(window, WM_USER + 1, WM_RBUTTONUP),
        "right-button tray callback must not be consumed as activation");
  Check(!marten::HandleTrayWindowActivation(window, WM_USER + 2, WM_LBUTTONUP),
        "unrelated window message must not be consumed as activation");
  PumpMessages();
  Check(!::IsWindowVisible(window),
        "nonmatching tray messages must leave the window hidden");

  Check(marten::HandleTrayWindowActivation(window, WM_USER + 1, WM_LBUTTONUP),
        "tray_manager left-button callback must be consumed");
  Check(PumpUntil([&] { return ::IsWindowVisible(window) != FALSE; }, 2000),
        "matching tray callback must reveal the hidden window");

  ::ShowWindow(window, SW_MINIMIZE);
  PumpMessages();
  Check(::IsIconic(window) != FALSE, "test window must be minimized");
  Check(marten::HandleTrayWindowActivation(window, WM_USER + 1, WM_LBUTTONUP),
        "matching tray callback must be consumed for a minimized window");
  Check(PumpUntil(
            [&] {
              return ::IsWindowVisible(window) != FALSE &&
                     ::IsIconic(window) == FALSE;
            },
            2000),
        "matching tray callback must restore a minimized window");

  DestroyTestWindow(window);
}

void TestMaximizedPlacementSurvivesHideAndMinimize() {
  HWND window = CreateHiddenTestWindow();

  ::ShowWindow(window, SW_SHOWMAXIMIZED);
  PumpMessages();
  Check(::IsZoomed(window) != FALSE, "test window must be maximized");

  ::ShowWindow(window, SW_HIDE);
  PumpMessages();
  Check(::IsWindowVisible(window) == FALSE,
        "maximized test window must be hidden before activation");
  Check(marten::RequestWindowActivation(window),
        "activation request must accept a valid hidden HWND");
  Check(PumpUntil(
            [&] {
              return ::IsWindowVisible(window) != FALSE &&
                     ::IsZoomed(window) != FALSE;
            },
            2000),
        "showing a hidden maximized window must preserve its maximized state");

  ::ShowWindow(window, SW_MINIMIZE);
  PumpMessages();
  Check(::IsIconic(window) != FALSE,
        "maximized test window must be minimized before restoration");
  Check(marten::RequestWindowActivation(window),
        "activation request must accept a valid minimized HWND");
  Check(PumpUntil(
            [&] {
              return ::IsWindowVisible(window) != FALSE &&
                     ::IsIconic(window) == FALSE &&
                     ::IsZoomed(window) != FALSE;
            },
            2000),
        "restoring a minimized maximized window must retain maximized state");

  DestroyTestWindow(window);
}

void TestShortcutRequestDoesNotWaitForTargetWindowThread() {
  HANDLE allow_message_pump =
      ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
  Check(allow_message_pump != nullptr,
        "CreateEventW failed for blocked-window test");

  std::promise<HWND> window_ready;
  std::promise<void> target_stopped;
  std::future<void> target_stopped_future = target_stopped.get_future();
  std::thread target_thread([&] {
    if (!::SetThreadDesktop(g_test_desktop)) {
      window_ready.set_value(nullptr);
      return;
    }

    HWND window = CreateHiddenTestWindow();
    window_ready.set_value(window);

    // Deliberately do not dispatch messages until the caller has had time to
    // issue an activation request. The timeout bounds failure cleanup too.
    ::WaitForSingleObject(allow_message_pump, kBlockedWindowWaitMilliseconds);

    MSG message{};
    BOOL result;
    while ((result = ::GetMessageW(&message, nullptr, 0, 0)) > 0) {
      ::TranslateMessage(&message);
      ::DispatchMessageW(&message);
    }

    if (::IsWindow(window)) {
      ::DestroyWindow(window);
    }
    target_stopped.set_value();
  });

  HWND window = window_ready.get_future().get();
  Check(window != nullptr, "target window thread could not attach to test desktop");
  ::Sleep(50);

  const auto started = std::chrono::steady_clock::now();
  const bool accepted = marten::RequestWindowActivation(window);
  const auto elapsed = std::chrono::steady_clock::now() - started;

  ::SetEvent(allow_message_pump);
  const bool became_visible = PumpUntil(
      [&] {
        return ::IsWindow(window) != FALSE &&
               ::IsWindowVisible(window) != FALSE;
      },
      2000);
  Check(::PostMessageW(window, WM_CLOSE, 0, 0) != FALSE,
        "could not close the blocked test window");
  if (target_stopped_future.wait_for(
          std::chrono::milliseconds(kThreadShutdownWaitMilliseconds)) ==
      std::future_status::ready) {
    target_thread.join();
  } else {
    Fail("blocked-window test thread did not stop within its bound");
  }
  ::CloseHandle(allow_message_pump);

  Check(accepted, "activation request must accept the waiting target HWND");
  Check(elapsed < std::chrono::milliseconds(750),
        "shortcut activation must return without waiting for the target thread");
  Check(became_visible,
        "the waiting target thread must consume the queued activation after it resumes");
}

HDESK CreateIsolatedTestDesktop() {
  g_test_desktop_name =
      L"MartenWindowActivationTest-" +
      std::to_wstring(::GetCurrentProcessId()) + L"-" +
      std::to_wstring(::GetTickCount64());
  HDESK desktop = ::CreateDesktopW(
      g_test_desktop_name.c_str(), nullptr, nullptr, 0,
      DESKTOP_CREATEWINDOW | DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS |
          DESKTOP_ENUMERATE,
      nullptr);
  Check(desktop != nullptr,
        "CreateDesktopW failed; run this regression test in an interactive Windows session");
  Check(::SetThreadDesktop(desktop) != FALSE,
        "SetThreadDesktop failed before test HWND creation");
  return desktop;
}

std::wstring GetWindowStationName() {
  HWINSTA station = ::GetProcessWindowStation();
  Check(station != nullptr, "GetProcessWindowStation failed");

  DWORD required_bytes = 0;
  ::GetUserObjectInformationW(station, UOI_NAME, nullptr, 0, &required_bytes);
  Check(required_bytes >= sizeof(wchar_t),
        "could not determine the current window station name");

  std::vector<wchar_t> buffer(required_bytes / sizeof(wchar_t) + 1, L'\0');
  Check(::GetUserObjectInformationW(
            station, UOI_NAME, buffer.data(),
            static_cast<DWORD>(buffer.size() * sizeof(wchar_t)),
            &required_bytes) != FALSE,
        "could not read the current window station name");
  return std::wstring(buffer.data());
}

struct MartenWindowEnumeration {
  HWND expected_window = nullptr;
  unsigned matching_windows = 0;
  unsigned visible_windows = 0;
  HWND visible_window = nullptr;
};

BOOL CALLBACK CountMartenRunnerWindows(HWND window, LPARAM context) {
  auto* enumeration = reinterpret_cast<MartenWindowEnumeration*>(context);
  wchar_t class_name[128]{};
  wchar_t title[128]{};
  if (::GetClassNameW(window, class_name,
                      static_cast<int>(std::size(class_name))) == 0 ||
      ::GetWindowTextW(window, title,
                       static_cast<int>(std::size(title))) == 0) {
    return TRUE;
  }

  if (std::wstring(class_name) != kMartenRunnerWindowClassName ||
      std::wstring(title) != kMartenWindowTitle) {
    return TRUE;
  }

  ++enumeration->matching_windows;
  if (::IsWindowVisible(window)) {
    ++enumeration->visible_windows;
    enumeration->visible_window = window;
  }
  return TRUE;
}

void CheckOnlyPlaceholderMartenWindowIsVisible(HWND placeholder) {
  MartenWindowEnumeration enumeration{};
  enumeration.expected_window = placeholder;
  Check(::EnumDesktopWindows(
            g_test_desktop, CountMartenRunnerWindows,
            reinterpret_cast<LPARAM>(&enumeration)) != FALSE,
        "EnumDesktopWindows failed on the isolated desktop");
  Check(enumeration.matching_windows == 1,
        "shortcut launch must not create another Marten runner window");
  Check(enumeration.visible_windows == 1 &&
            enumeration.visible_window == enumeration.expected_window,
        "only the owned placeholder Marten window may become visible");
}

std::wstring GetOptionalMartenExecutablePath() {
  int argument_count = 0;
  LPWSTR* arguments = ::CommandLineToArgvW(::GetCommandLineW(), &argument_count);
  Check(arguments != nullptr, "CommandLineToArgvW failed");
  Check(argument_count <= 2,
        "pass at most one optional full path to Marten.exe");

  std::wstring executable_path;
  if (argument_count == 2) {
    executable_path = arguments[1];
  }
  ::LocalFree(arguments);
  return executable_path;
}

DWORD WaitForShortcutProcessWithMessagePump(HANDLE process) {
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(
                            kShortcutProcessTimeoutMilliseconds);
  for (;;) {
    PumpMessages();
    const DWORD result = ::WaitForSingleObject(process, 10);
    if (result != WAIT_TIMEOUT) {
      return result;
    }
    if (std::chrono::steady_clock::now() >= deadline) {
      return WAIT_TIMEOUT;
    }
  }
}

void TestShortcutActivationWithMartenExecutable(
    const std::wstring& executable_path) {
  const std::filesystem::path executable(executable_path);
  Check(executable.is_absolute(),
        "optional Marten.exe path must be absolute");
  Check(::CompareStringOrdinal(executable.filename().c_str(), -1,
                               kMartenExecutableName, -1, TRUE) == CSTR_EQUAL,
        "optional path must point to Marten.exe");
  const DWORD file_attributes = ::GetFileAttributesW(executable.c_str());
  Check(file_attributes != INVALID_FILE_ATTRIBUTES &&
            (file_attributes & FILE_ATTRIBUTE_DIRECTORY) == 0,
        "optional Marten.exe path must name an existing file");

  // The user's running Marten instance must already own this mutex. Holding an
  // open handle also prevents the child from starting a second application if
  // it fails to find the private-desktop placeholder window.
  HANDLE running_instance_mutex = ::OpenMutexW(
      SYNCHRONIZE, FALSE, L"Global\\MartenMutex");
  Check(running_instance_mutex != nullptr,
        "optional shortcut check requires an existing Global\\MartenMutex");

  RegisterWindowClass(kMartenRunnerWindowClassName);
  HWND placeholder =
      CreateHiddenWindow(kMartenRunnerWindowClassName, kMartenWindowTitle);
  Check(!::IsWindowVisible(placeholder),
        "Marten shortcut placeholder must start hidden");
  Check(::FindWindowW(kMartenRunnerWindowClassName, kMartenWindowTitle) ==
            placeholder,
        "private desktop must resolve the owned Marten placeholder window");

  std::wstring child_desktop = GetWindowStationName() + L"\\" +
                               g_test_desktop_name;
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  startup.lpDesktop = child_desktop.data();

  const std::filesystem::path working_directory = executable.parent_path();
  std::wstring child_command_line = L"\"" + executable.native() + L"\"";
  PROCESS_INFORMATION child{};
  const BOOL created = ::CreateProcessW(
      executable.c_str(), child_command_line.data(), nullptr, nullptr, FALSE,
      CREATE_UNICODE_ENVIRONMENT, nullptr, working_directory.c_str(), &startup,
      &child);
  if (!created) {
    ::DestroyWindow(placeholder);
    ::UnregisterClassW(kMartenRunnerWindowClassName, g_instance);
    ::CloseHandle(running_instance_mutex);
    Fail("CreateProcessW failed for the optional Marten shortcut check");
  }

  const DWORD child_wait = WaitForShortcutProcessWithMessagePump(child.hProcess);
  if (child_wait == WAIT_TIMEOUT) {
    ::TerminateProcess(child.hProcess, ERROR_TIMEOUT);
    ::WaitForSingleObject(child.hProcess, kThreadShutdownWaitMilliseconds);
    ::CloseHandle(child.hThread);
    ::CloseHandle(child.hProcess);
    ::DestroyWindow(placeholder);
    ::UnregisterClassW(kMartenRunnerWindowClassName, g_instance);
    ::CloseHandle(running_instance_mutex);
    Fail("optional Marten shortcut process timed out and was terminated");
  }
  Check(child_wait == WAIT_OBJECT_0,
        "waiting for the optional Marten shortcut process failed");

  DWORD child_exit_code = EXIT_FAILURE;
  Check(::GetExitCodeProcess(child.hProcess, &child_exit_code) != FALSE,
        "could not read the optional Marten shortcut process exit code");
  ::CloseHandle(child.hThread);
  ::CloseHandle(child.hProcess);
  ::CloseHandle(running_instance_mutex);
  Check(child_exit_code == EXIT_SUCCESS,
        "Marten shortcut process did not exit successfully");

  Check(PumpUntil(
            [&] { return ::IsWindowVisible(placeholder) != FALSE; }, 2000),
        "Marten shortcut did not reveal its private-desktop placeholder");
  CheckOnlyPlaceholderMartenWindowIsVisible(placeholder);

  DestroyTestWindow(placeholder);
  Check(::UnregisterClassW(kMartenRunnerWindowClassName, g_instance) != FALSE,
        "could not unregister the private Marten placeholder class");
}

}  // namespace

int main() {
  const std::wstring optional_marten_executable =
      GetOptionalMartenExecutablePath();
  g_original_desktop = ::GetThreadDesktop(::GetCurrentThreadId());
  Check(g_original_desktop != nullptr,
        "GetThreadDesktop failed before isolated desktop setup");
  g_test_desktop = CreateIsolatedTestDesktop();
  g_instance = ::GetModuleHandleW(nullptr);
  RegisterTestWindowClass();

  TestInvalidWindowIsRejected();
  TestTrayMessagesAreFilteredAndActivateTheWindow();
  TestMaximizedPlacementSurvivesHideAndMinimize();
  TestShortcutRequestDoesNotWaitForTargetWindowThread();
  if (!optional_marten_executable.empty()) {
    TestShortcutActivationWithMartenExecutable(optional_marten_executable);
  }

  Check(::UnregisterClassW(kWindowClassName, g_instance) != FALSE,
        "UnregisterClassW failed on the isolated test desktop");
  Check(::SetThreadDesktop(g_original_desktop) != FALSE,
        "could not leave the isolated test desktop");
  ::CloseDesktop(g_test_desktop);
  std::cout << (optional_marten_executable.empty()
                    ? "Windows window activation regression tests passed\n"
                    : "Windows window activation and shortcut regression tests passed\n");
  return EXIT_SUCCESS;
}
