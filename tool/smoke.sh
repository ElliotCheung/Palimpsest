#!/usr/bin/env bash
# Starts the built app with a sample PDF, then asks its assistant helper
# which Palimpsest windows are open and expects that file among them: the
# window came up, the engine loaded, and the assistant connection works.
# Linux and macOS; run tool/build.sh first. On Linux without a display it
# starts a virtual one (xvfb-run).
#   tool/smoke.sh [path/to/palimpsest or Palimpsest.app]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
case "$(uname -s)" in
  Linux)
    case "$(uname -m)" in x86_64 | amd64) arch=x64 ;; *) arch=arm64 ;; esac
    program="${1:-$root/app/build/linux/$arch/release/bundle/palimpsest}"
    helper="$(dirname "$program")/palimpsest-mcp"
    if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] && [ -z "${PALIMPSEST_SMOKE_INNER:-}" ]; then
      PALIMPSEST_SMOKE_INNER=1 exec xvfb-run -a "$0" "$program"
    fi
    ;;
  Darwin)
    app="${1:-$root/app/build/macos/Build/Products/Release/Palimpsest.app}"
    program="$app/Contents/MacOS/Palimpsest"
    helper="$app/Contents/MacOS/Palimpsest-mcp"
    ;;
  *) echo 'tool/smoke.sh is for Linux and macOS.' >&2; exit 1 ;;
esac
[ -x "$program" ] || { echo "Not built: $program" >&2; exit 1; }
[ -x "$helper" ] || { echo "Not built: $helper" >&2; exit 1; }

work="$(mktemp -d)"
export PALIMPSEST_SETTINGS="$work/settings.json"
unset PALIMPSEST_NATIVE
"$program" "$root/testdata/latex.pdf" >"$work/app.log" 2>&1 &
window=$!
stop() { kill "$window" 2>/dev/null || true; }
trap stop EXIT

ask() {
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}'
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"palimpsest_windows","arguments":{}}}'
    sleep 3
  } | "$helper" 2>>"$work/helper.log" || true
}

for _ in $(seq 1 20); do
  if ! kill -0 "$window" 2>/dev/null; then
    echo 'The app closed by itself:' >&2
    cat "$work/app.log" >&2
    exit 1
  fi
  if ask | grep -q '\\"document\\":\\"latex.pdf\\"'; then
    echo 'The app started, opened latex.pdf, and its assistant helper found the window.'
    exit 0
  fi
  sleep 2
done
echo 'The assistant helper never saw a window with latex.pdf.' >&2
cat "$work/app.log" "$work/helper.log" >&2 2>/dev/null || true
exit 1
