#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {
constexpr wchar_t kSingleInstanceMutex[] =
    L"Local\\InkLayerFlutterSingleInstance";
constexpr wchar_t kWindowTitle[] = L"Vessel PDF";
constexpr wchar_t kWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr ULONG_PTR kDeepLinkCopyDataId = 0x494C4B31;  // "ILK1"

std::string FindDeepLink(const std::vector<std::string>& arguments) {
  for (const auto& argument : arguments) {
    if (argument.rfind("vesselpdf://", 0) == 0 ||
        argument.rfind("inklayer://", 0) == 0) {
      return argument;
    }
  }
  return {};
}

bool DeliverToExistingInstance(const std::string& deep_link) {
  HWND existing = nullptr;
  // The first instance may still be creating its window when a protocol link
  // arrives during startup; wait briefly instead of opening a duplicate app.
  for (int attempt = 0; attempt < 30 && existing == nullptr; ++attempt) {
    existing = FindWindowW(kWindowClass, kWindowTitle);
    if (existing == nullptr) {
      Sleep(100);
    }
  }
  if (existing == nullptr) {
    return false;
  }
  if (!deep_link.empty()) {
    COPYDATASTRUCT data{};
    data.dwData = kDeepLinkCopyDataId;
    data.cbData = static_cast<DWORD>(deep_link.size());
    data.lpData = const_cast<char*>(deep_link.data());
    SendMessageW(existing, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&data));
  }
  if (IsIconic(existing)) {
    ShowWindow(existing, SW_RESTORE);
  } else {
    ShowWindow(existing, SW_SHOW);
  }
  SetForegroundWindow(existing);
  return true;
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  const std::string deep_link = FindDeepLink(command_line_arguments);

  HANDLE single_instance =
      CreateMutexW(nullptr, TRUE, kSingleInstanceMutex);
  const bool already_running =
      single_instance != nullptr && GetLastError() == ERROR_ALREADY_EXISTS;
  if (already_running && DeliverToExistingInstance(deep_link)) {
    CloseHandle(single_instance);
    ::CoUninitialize();
    return EXIT_SUCCESS;
  }

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Vessel PDF", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (single_instance != nullptr) {
    CloseHandle(single_instance);
  }
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
