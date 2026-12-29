#!/bin/zsh
# Acceptance check for the host app shell (ofs-faf.5): status item without a Dock icon, private
# state folder, and the invisibility counters.
#
# Usage: scripts/test-host-shell.zsh [path/to/Offstage.app]    (default build/Offstage.app)
#
# It runs `Offstage --shell-report` (the real launch sequence plus a short wait) twice, once with
# `--force-activation`, then launches the app the way a user would (`open -g`), asks the window
# server for its windows, quits it with an Apple event, and reads the counters it saved. The
# status item appears in the menubar for a few seconds, which is expected. The `open -g` launch
# sets OFFSTAGE_SKIP_FIRST_RUN: a launch through LaunchServices looks like a person's, and the
# first-run window must not appear during a check (ofs-ml8.18); the person's own first run is kept.
#
# `--force-activation` posts the did-become-active notification instead of activating the app: macOS
# does not activate a background app on a locked screen, and a real activation would take the user's
# focus. The check writes test files into the real state folder (~/Library/Application Support/
# Offstage, names starting `acceptance-`) and removes them. Exits 1 when any check fails.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
app=${1:-$root/build/Offstage.app}
binary=$app/Contents/MacOS/Offstage
state=$HOME/Library/Application\ Support/Offstage
failures=0

check() {
  # check <description> <command...>: runs the command, records PASS or FAIL.
  local description=$1; shift
  if "$@"; then print "PASS $description"; else print "FAIL $description"; failures=$((failures + 1)); fi
}

[[ -x $binary ]] || { print -u2 "missing $binary; run scripts/bundle.zsh"; exit 2 }
bundle_id=$(plutil -extract CFBundleIdentifier raw $app/Contents/Info.plist)
agent_label=$($app/Contents/MacOS/offstage-mcp --identifiers | jq -r .launchAgentLabel)

mode_of() { stat -f %Lp $1 }
field() { jq -r "$1" <<< $report }
is_equal() { [[ $1 == $2 ]] }

# The layers of a process's windows that the window server lists as on screen, from JXA.
onscreen_window_layers_of_pid() {
  osascript -l JavaScript -e '
    ObjC.import("CoreGraphics");
    const pid = '$1';
    const list = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1, 0)));
    list.filter(w => w.kCGWindowOwnerPID === pid).map(w => w.kCGWindowLayer).join(" ")'
}

# An instance left over from an earlier build would answer the Apple event below instead of ours.
# launchctl kill leaves the registration alone, so the next client connection starts the app again.
stop_running_instances() {
  launchctl kill SIGTERM gui/$(id -u)/$agent_label 2>/dev/null
  for _ in {1..50}; do pgrep -x Offstage >/dev/null || return 0; sleep 0.1; done
  return 1
}
stop_running_instances || { print -u2 "an Offstage process would not stop"; exit 2 }

print "app: $app"

print -- "--- normal launch, 3 s"
report=$($binary --shell-report --seconds 3)
print -r -- "$report" | jq -c '{activation_policy, counters, status_item, settings: (.settings | del(.capability_titles))}'
check "activation policy is accessory (no Dock icon)" is_equal "$(field .activation_policy)" accessory
check "status item is visible with the spotlight template glyph" is_equal "$(field '[.status_item.isVisible, .status_item.glyph, .status_item.glyphIsTemplate] | join(" ")')" "true spotlight true"
check "its window is visible on a screen at the status bar level" is_equal "$(field .status_item.isInMenubar)" true
check "nothing says the icon is hidden, so a reopen opens the menu (ofs-ml8.18)" is_equal "$(field .status_item.presence.isShown)" true
check "menu ends with Settings… and Quit, and has no Capabilities submenu (ofs-ml8.19)" is_equal "$(field '.status_item.menuTitles[-2:] + (.status_item.menuTitles | map(select(. == "Capabilities"))) | join(",")')" "Settings…,Quit Offstage"
check "Settings' Advanced pane is filled from the launch report" test "$(field '.settings.capability_titles | length')" -gt 10
check "every counter is 0 on a normal launch" is_equal "$(field '.counters | del(.alert_beeps_suppressed) | [.[]] | add')" 0
check "the beep-suppression counter exists" is_equal "$(field '.counters | has("alert_beeps_suppressed")')" true

print -- "--- forced activation, 3 s"
report=$($binary --shell-report --seconds 3 --force-activation)
print -r -- "$report" | jq -c '.counters'
check "a forced activation increments activations" test "$(field .counters.activations)" -ge 1

print -- "--- state folder permissions"
check "state folder is 0700" is_equal "$(mode_of $state)" 700
mkdir -p $state/acceptance-dir
print x > $state/acceptance-dir/inner.txt; chmod 666 $state/acceptance-dir/inner.txt
print x > $state/acceptance-loose.txt;     chmod 644 $state/acceptance-loose.txt
chmod 755 $state/acceptance-dir
print "forced: loose 0644, dir 0755, inner 0666"
report=$($binary --shell-report --seconds 0.5)
print -r -- "$report" | jq -c '.state_directory.repaired | map({path: (.path | split("/") | last), was, now})'
check "forced 0644 file is repaired to 0600" is_equal "$(mode_of $state/acceptance-loose.txt)" 600
check "forced 0755 folder is repaired to 0700" is_equal "$(mode_of $state/acceptance-dir)" 700
check "forced 0666 file in it is repaired to 0600" is_equal "$(mode_of $state/acceptance-dir/inner.txt)" 600
check "the report lists the three repairs" is_equal "$(field '.state_directory.repaired | length')" 3
rm -rf $state/acceptance-dir $state/acceptance-loose.txt

print -- "--- plain launch (open -g), then quit"
rm -f $state/last-run-counters.json
open -g --env OFFSTAGE_SKIP_FIRST_RUN=1 $app
for _ in {1..50}; do pgrep -x Offstage >/dev/null && break; sleep 0.1; done
sleep 3
pid=$(pgrep -x Offstage | head -1)
check "the app is running" test -n "$pid"
layers=$(onscreen_window_layers_of_pid ${pid:-0})
print "on-screen window layers owned by pid ${pid:-none}: ${layers:-none}"
check "the window server lists no window of the app on screen" is_equal "$layers" ""
app_type=$(lsappinfo list | rg -o "pid = ${pid:-0} .*type=\"(\w+)\"" -r '$1')
check "no Dock icon: LaunchServices lists the app as a UIElement" is_equal "$app_type" UIElement
osascript -e "tell application id \"$bundle_id\" to quit"
for _ in {1..50}; do pgrep -x Offstage >/dev/null || break; sleep 0.1; done
check "the app quit" is_equal "$(pgrep -x Offstage | wc -l | tr -d ' ')" 0
check "last-run-counters.json is 0600" is_equal "$(mode_of $state/last-run-counters.json)" 600
print -r -- "$(cat $state/last-run-counters.json)" | jq -c .
check "a normal launch left every counter at 0" is_equal "$(jq '[.[]] | add' $state/last-run-counters.json)" 0

print
(( failures == 0 )) && print "all checks passed" || print "$failures check(s) failed"
exit $(( failures > 0 ))
