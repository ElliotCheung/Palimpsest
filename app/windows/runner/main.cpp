#include <flutter/dart_project.h>
#include <flutter/flutter_engine.h>
#include <flutter/flutter_view_controller.h>
#include <stdio.h>
#include <windows.h>

#include <algorithm>

#include "flutter_window.h"
#include "utils.h"

namespace {

// `palimpsest.exe --mcp …`: an assistant host (Claude Code, Pi, …) talks MCP
// over this process's stdin/stdout, which the host passes as pipes. The Dart
// entry point serves it and exits when stdin closes. No window: the open
// Palimpsest window is reached through the local agent pipe.
int RunAssistantConnection(flutter::DartProject &project,
                           std::vector<std::string> arguments) {
  // Started by hand from a console (e.g. `--mcp --help`): no pipes were
  // passed, so use that console instead.
  const HANDLE out = ::GetStdHandle(STD_OUTPUT_HANDLE);
  if ((out == nullptr || out == INVALID_HANDLE_VALUE) &&
      ::AttachConsole(ATTACH_PARENT_PROCESS)) {
    FILE *unused;
    freopen_s(&unused, "CONOUT$", "w", stdout);
    freopen_s(&unused, "CONOUT$", "w", stderr);
    freopen_s(&unused, "CONIN$", "r", stdin);
    FlutterDesktopResyncOutputStreams();
  }
  project.set_dart_entrypoint_arguments(std::move(arguments));
  flutter::FlutterEngine engine(project);
  if (!engine.Run()) return EXIT_FAILURE;
  // Dart ends the process with its exit code when the host disconnects.
  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }
  return EXIT_SUCCESS;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  flutter::DartProject project(L"data");
  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  // Flutter 3.47 draws a Windows app with Impeller unless it is told not to,
  // and on Windows Impeller still starts and draws slower than Skia, the
  // renderer before it (flutter/flutter#191860, #191353). So the window is
  // drawn with Skia. Started with `--impeller` it is drawn with Impeller,
  // to compare the two on one build; Dart never sees that argument.
  const auto impeller_argument =
      std::find(command_line_arguments.begin(), command_line_arguments.end(),
                "--impeller");
  const bool impeller = impeller_argument != command_line_arguments.end();
  if (impeller) command_line_arguments.erase(impeller_argument);
  project.set_impeller_switch(impeller ? flutter::ImpellerSwitch::Enabled
                                       : flutter::ImpellerSwitch::Disabled);
  if (!command_line_arguments.empty() &&
      command_line_arguments.front() == "--mcp") {
    return RunAssistantConnection(project, std::move(command_line_arguments));
  }

  // Held for as long as a window of Palimpsest is open, so an installer can
  // ask for it to be closed before it replaces the files. The `--mcp`
  // copies above do not hold it.
  ::CreateMutexW(nullptr, FALSE,
                 L"PalimpsestRunning-6E0B6C0B-5B0E-4B55-9B6C-2D1F6B0C7A41");

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins, with OLE, which files dropped on the window come through.
  ::OleInitialize(nullptr);

  // Every launch is a window of its own, so two files can sit side by
  // side: a file named on the command line opens in this one.

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, show_command);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1440, 900);
  if (!window.Create(L"Palimpsest", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::OleUninitialize();
  return EXIT_SUCCESS;
}
