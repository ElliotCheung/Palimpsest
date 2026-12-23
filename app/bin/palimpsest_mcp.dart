// `palimpsest-mcp`: the assistant connection on Linux and macOS, as a small
// program of its own beside the app (tool/build.sh compiles it). An
// assistant host starts it and talks MCP over its stdin and stdout; it
// relays every call to an open Palimpsest window. On Windows the app does
// this itself, started as `palimpsest.exe --mcp`.
import 'dart:io';

import 'package:palimpsest/agent/stdio.dart';

Future<void> main(List<String> arguments) async {
  exit(await runAgentStdio(arguments));
}
