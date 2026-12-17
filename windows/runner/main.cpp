#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <shlobj.h>
#include <shlwapi.h>  // StrStrW

#include <fstream>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

// ── Phase 3d: single-instance + --send forwarding ─────────────────────────
//
// When Explorer's "Send to → Conduit" fires, it launches:
//   conduit.exe --send "path1" "path2" ...
//
// If another Conduit instance is already running we forward the paths to
// it via WM_COPYDATA and exit immediately (single window guarantee).
// If we ARE the first instance we start normally and let FlutterWindow.cpp
// pick up the --send args via the MethodChannel after Flutter initialises.
//
// WM_COPYDATA payload format: a UTF-16 string where paths are separated by
// the UNIT SEPARATOR character (U+001F, 0x1F). FlutterWindow.cpp and the
// Dart handler both expect this delimiter.

static constexpr wchar_t kWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
static constexpr wchar_t kWindowTitle[] = L"Conduit";

// Parse --send args from the raw command line into a list of file paths.
// Returns empty vector if --send is not present.
static std::vector<std::wstring> ParseSendArgs(int argc, wchar_t** argv) {
  std::vector<std::wstring> paths;
  bool inSend = false;
  for (int i = 1; i < argc; ++i) {
    if (std::wstring(argv[i]) == L"--send") {
      inSend = true;
    } else if (inSend) {
      paths.push_back(argv[i]);
    }
  }
  return paths;
}

// Return true when launched in tray-only background mode (e.g. Windows Startup).
static bool HasHiddenLaunchArg(int argc, wchar_t** argv) {
  for (int i = 1; i < argc; ++i) {
    if (_wcsicmp(argv[i], L"--background") == 0 ||
        _wcsicmp(argv[i], L"--minimized") == 0 ||
        _wcsicmp(argv[i], L"--tray") == 0) {
      return true;
    }
  }
  return false;
}

// Find the first top-level Conduit window.
// Returns NULL if none is found.
static HWND FindExistingInstance() {
  return FindWindowW(kWindowClass, kWindowTitle);
}

// Forward paths to an already-running instance via WM_COPYDATA.
//
// Payload format: "<senderPid>" U+001F "path1" U+001F "path2" ... The PID lets
// the receiver verify the sender is another Conduit process (see
// FlutterWindow::MessageHandler's WM_COPYDATA case). WM_COPYDATA cannot
// authenticate its poster, and UIPI only blocks lower-integrity processes —
// without this check any same-user process could post file paths and have
// them auto-sent to the paired peer.
//
// Deliberately does NOT ShowWindow/SetForegroundWindow here: a "Send to
// Conduit" delivery must never pop the full-size main window into view. The
// Dart share handler (AppState._onIncomingSharedFiles) keeps the window
// hidden and drives the native SendPopup (send_popup.cpp) for progress, so
// the user only ever sees the small transfer notification. The plain
// (non-send) second-launch path in wWinMain keeps the show/focus behavior.
static std::wstring ReadSessionIpcToken() {
  PWSTR local_appdata = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr,
                                  &local_appdata)) || !local_appdata) return {};
  std::wstring path(local_appdata);
  CoTaskMemFree(local_appdata);
  path += L"\\Conduit\\ipc.token";
  std::wifstream file(path);
  std::wstring token;
  std::getline(file, token);
  return token;
}

static void ForwardToExistingInstance(HWND existing,
                                      const std::vector<std::wstring>& paths) {
  std::wstring encoded = ReadSessionIpcToken();
  if (encoded.empty()) return;
  for (const auto& path : paths) {
    encoded += L'\x1F';
    encoded += path;
  }
  COPYDATASTRUCT cds{};
  cds.dwData = 1;  // magic: "these are --send paths"
  cds.cbData =
      static_cast<DWORD>((encoded.size() + 1) * sizeof(wchar_t));
  cds.lpData = const_cast<wchar_t*>(encoded.c_str());
  SendMessageW(existing, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds));
}

// ── wWinMain ─────────────────────────────────────────────────────────────
int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t* command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Phase 3d: parse --send and background-launch args before anything else.
  int argc = 0;
  wchar_t** argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  std::vector<std::wstring> sendPaths;
  bool startHidden = false;
  if (argv) {
    sendPaths = ParseSendArgs(argc, argv);
    startHidden = HasHiddenLaunchArg(argc, argv);
    LocalFree(argv);
  }

  // Single-instance gate. A normal second launch focuses the existing app; a
  // Send To launch forwards the selected paths; a --background launch exits
  // quietly without stealing focus.
  HWND existing = FindExistingInstance();
  if (existing != nullptr) {
    if (!sendPaths.empty()) {
      ForwardToExistingInstance(existing, sendPaths);
    } else if (!startHidden) {
      ShowWindow(existing, IsIconic(existing) ? SW_RESTORE : SW_SHOWNORMAL);
      SetForegroundWindow(existing);
    }
    ::CoUninitialize();
    return EXIT_SUCCESS;
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments = GetCommandLineArguments();
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  // Keep hidden in the system tray for auto-start (--background) and --send.
  window.SetStartHidden(startHidden);
  // Phase 3d: pass any --send paths so FlutterWindow can forward them to Dart
  // once the MethodChannel is ready.
  window.SetPendingSendPaths(sendPaths);

  // Phase 4: a cold-start "Send to Conduit" delivery is created at the normal
  // size but is deliberately never shown — show_on_first_frame_ (set by
  // SetPendingSendPaths) keeps the first-frame callback from calling Show(),
  // and the Dart share handler + native SendPopup (send_popup.cpp) report the
  // background transfer instead. The window stays hidden in the tray; the
  // tray's Show action surfaces it later if the user wants to pick a
  // destination.
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Conduit", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
