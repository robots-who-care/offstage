#!/bin/zsh
# End-to-end acceptance for the MCP relay, transport and per-connection servers (ofs-faf.7, .8, .9).
#
# Usage: scripts/test-mcp-relay.zsh [scenario ...]    (default: all)
#   scenarios: roundtrip exits reattach concurrent activity peer-check crash-recovery quit-standdown cookie-quit quit-reason
#              session-names read-only hard-unload profiles
#
# It runs the signed helper from build/Offstage.app against the real app, which launchd starts on
# demand through the registered launch agent (run scripts/bundle.zsh and `Offstage --register`
# first; the app must be the build under test, so stop an older instance with
# `launchctl kill SIGTERM gui/$(id -u)/<label>`). Nothing appears on screen. The crash-recovery
# scenario kills the app with SIGKILL twice and takes about 40 s; quit-standdown quits the app with --dev-quit and waits 30 s (needs a dev-signed bundle). Prints one JSON line per check
# and exits 1 if any failed. cookie-quit (ofs-1t4.22, dev-signed bundle) sets a persistent cookie on the fixture server
# (harness/fixtures/serve.zsh, started if needed), quits at once and checks the cookie after launchd restarts the app,
# in four variants: a hard unload that keeps the network process, one that ends it, no unload, and network-killed
# (ofs-9q7: no unload, and the app's networking process, the pid `status --json` lists, is SIGKILLed 0.15 s after the
# cookie is set, as loginwindow does at a logout before it quits the app) (OFFSTAGE_COOKIE_QUIT_VARIANTS=a,b picks
# some). Each quits the app twice and deletes its store; about 30 s each.
# A fourth variant, sigterm (ofs-285.10), runs only by name (OFFSTAGE_COOKIE_QUIT_VARIANTS=sigterm), never by default
# and never in quit-reason: no unload and a helper attached, and the quit is `launchctl kill SIGTERM` to the agent job
# with the cookie under 0.5 s old. The app must log the SIGTERM, write the store, exit within 1 s on one terminate
# request with no goodbye, and keep the cookie; the helper must see the link drop and reconnect. About 40 s.
# quit-reason (ofs-285.11, dev-signed bundle) plays the no-unload cookie-quit run with a helper attached, quitting
# through --dev-quit-reason (the app sends itself the quit Apple Event of a logout, restart or shutdown; nothing
# is sent to another process and nobody is logged out): the app must end on its first terminate request, keep the
# cookie and say goodbye. A no-reason event and --dev-quit must keep the menubar path (cancel, goodbye and flush,
# second request). OFFSTAGE_QUIT_REASONS=a,b picks variants; about 30 s each.
# session-names (ofs-ml8.16) names two sessions through navigate's session_name against the fixture server and
# reads the menu rows from `status --json` (app.menu_sessions; the menu is never opened): the name shows within
# 1 s, a rename replaces it, the other session asking for it in another case and spacing gets the page but not the
# name, then picks another; 0 activations and no window on screen. Ending the sessions afterward (and the
# freed-name check) needs a dev-signed bundle. About 10 s.
# read-only (ofs-5uz.32) turns a session read-only with navigate's read_only on harness/fixtures/pages/read-only.html:
# status --json and the menu row (app.menu_sessions, never opened) show it, a click on the page's POST button is refused
# and reported in the reply, a GET navigation loads, evaluate and read_only false are refused, and the fixture server's log
# shows no write. 0 activations and no window on screen. Ending the session afterward needs a dev-signed bundle. About 10 s.
# hard-unload (ofs-vhe.28, dev-signed bundle) ends a session with --dev-end-session (a hard unload, as close does) on a
# fresh --dev-store store and polls the WebContent pids `status --json` reported for it: they must be gone within 5 s,
# and within 0.5 s with the app's unload log line naming them (WebKit's termination, not the release's ~1 s reap).
# Variants: the session alone, its page holding a confirm, and beside a session that stays (on its own store or on the
# same one), whose process and page must survive. Each quits the app once and deletes its store; about 10 s each.
# OFFSTAGE_HARD_UNLOAD_VARIANTS=a,b picks some.
# profiles (ofs-5mq.1) starts helpers with --profile, with OFFSTAGE_PROFILE, with both, and with neither (temp project
# folders: one, a same-named one elsewhere, the first through a symlink and in another case) plus an invalid --profile,
# and checks each session's profile and profile_source in `status --json` before any browser call, the refused
# session's tool error and stderr warning, the menu row, `offstage-mcp profile`, and a reattach with another profile
# closing the old browser with a one-time notice. Its map step writes the real state folder's profiles.json (no
# override exists), after backing up any existing file, and restores it byte for byte (or removes it). Ending the
# sessions needs a dev-signed bundle. About 15 s.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}
# The SwiftPM release binary is linker-signed with no team: an unsigned same-user binary.
export OFFSTAGE_UNSIGNED=${OFFSTAGE_UNSIGNED:-$root/build/swiftpm/release/offstage-mcp}
export OFFSTAGE_CODESIGN_IDENTITY=${OFFSTAGE_CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)}

[[ -x $OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp ]] || { print -u2 "missing $OFFSTAGE_BUNDLE; run scripts/bundle.zsh"; exit 2 }

exec python3 -I $root/scripts/e2e/mcp_relay_scenarios.py "$@"
