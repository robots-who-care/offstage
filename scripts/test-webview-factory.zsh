#!/bin/zsh
# Acceptance check for the per-tab web view factory (ofs-faf.12): Safari's user agent,
# navigator.webdriver false, hidden vs live visibilityState, five pages read in the default
# mode, and no window of the process on any display.
#
# Usage: scripts/test-webview-factory.zsh        (needs scripts/swiftpm.zsh build first)
#
# Starts its own fixture server on ports 18471/18472 (other agents may use 18461/18462) and
# stops it on exit. Prints the check's JSON; exit 0 when every assertion held.
setopt err_exit no_unset pipe_fail

root=${0:A:h:h}
checker=$root/build/swiftpm/release/offstage-webview-check
port1=${WEBVIEW_CHECK_PORT1:-18471}
port2=$((port1 + 1))

[[ -x $checker ]] || { print -u2 "build first: scripts/swiftpm.zsh build"; exit 2 }

FIXTURE_PORT1=$port1 FIXTURE_PORT2=$port2 $root/harness/fixtures/serve.zsh --foreground >/dev/null 2>&1 &
server_pid=$!
trap 'kill $server_pid 2>/dev/null' EXIT

for attempt in {1..20}; do
  curl -s -m 1 -o /dev/null http://127.0.0.1:$port1/frame.html && break
  sleep 0.5
done

$checker --base http://127.0.0.1:$port1
