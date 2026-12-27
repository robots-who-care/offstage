#!/bin/zsh
# End-to-end acceptance for the SessionStart hook (ofs-faf.25): a fake Claude parent starts the
# real helper, then runs `offstage-mcp session-event` with a source=clear payload, and the real
# app shows two sessions with the old one detached. Takes about 20 s.
#
# Usage: scripts/test-session-event.zsh [no-hook|clear]
# Needs a bundled, registered app (scripts/bundle.zsh dev, then `Offstage --register`), and, because
# it shares the app and its launchd label, must run under the lock:
#   lockf -t 1800 build/offstage-app.lock scripts/test-session-event.zsh
# Nothing appears on screen. It starts no browser session and touches no Claude configuration.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}
[[ -x $OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp ]] || { print -u2 "missing $OFFSTAGE_BUNDLE; run scripts/bundle.zsh dev"; exit 2 }

exec python3 -I $root/scripts/e2e/session_event_scenarios.py "$@"
