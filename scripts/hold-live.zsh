#!/bin/zsh
# Holds one live-hosted Offstage session open so a person can look at it and offstage-capture-check
# can test it (M1 exit criterion 3): starts a helper session, switches it live with
# `offstage-mcp --dev-hosting live`, opens the marker page (harness/fixtures/pages/marker.html: one
# colour, no text) and checks that it loaded, live (exit 1 otherwise), prints "hold-live: page
# loaded: Fixture marker", the live host window ids, the session id, the marker colour and the app's
# window list, waits, then switches back to hidden and closes. Needs a dev-signed bundle
# (scripts/bundle.zsh dev).
#
#   scripts/hold-live.zsh [--seconds N]        (default 300)
#   python3 scripts/e2e/mcp_relay_scenarios.py hold-live --seconds N     (same thing)
#
# Takes build/offstage-app.lock for the whole hold, so no other app-touching script runs meanwhile.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}
export OFFSTAGE_APP_LOCK_HELD=1
exec python3 -B $root/scripts/e2e/mcp_relay_scenarios.py hold-live "$@"
