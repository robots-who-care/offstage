#!/bin/zsh
# Dogfood runner: one real task, measured, appended to docs/dogfood.jsonl (ofs-57v.11).
#
#   harness/dogfood.zsh [--log <file>] [--force-activation] [--list] <task-id | path/to/task.json>
#
# Reads `offstage-mcp status --json` before and after the task, runs the task's `run` command, runs
# its `success_check`, and appends one JSON row to the log (default docs/dogfood.jsonl). Task files
# and the row's fields are described in harness/dogfood/README.md.
#
#   --log <file>          append there instead of docs/dogfood.jsonl (tests must use this)
#   --force-activation    send `offstage-mcp --dev-force-activation` between the first snapshot and
#                         the run, so the activation counter moves without the app being activated
#                         (the e2e runner's OFFSTAGE_TEST_ACTIVATE hook; dev-signed apps only)
#   --list                print the task ids and exit
#
# Exit 0: the row was appended and the task succeeded. Exit 1: the row was appended and the task
# failed. Exit 2: usage, or no row could be written (app status unreadable, bad task file).
#
# Environment: OFFSTAGE_BUNDLE (default build/Offstage.app).
#
# The app is shared with other work on this Mac: the script takes build/offstage-app.lock itself,
# so a run never overlaps an e2e or gate run and its counter deltas are only its own.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}

[[ -x $OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp ]] || { print -u2 "dogfood.zsh: missing $OFFSTAGE_BUNDLE; run scripts/bundle.zsh dev"; exit 2 }

exec python3 -B -I $root/harness/dogfood/dogfood.py "$@"
