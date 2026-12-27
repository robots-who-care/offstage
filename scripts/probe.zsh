#!/bin/zsh
# Starts, stops and talks to the M2 spike probe (offstage-probe; docs/m2-sitting.md).
#
#   scripts/probe.zsh start [--probe NAME] [serve options...]   serve in the background, wait for ping
#   scripts/probe.zsh stop [--probe NAME]                        quit, then TERM if it lingers
#   scripts/probe.zsh status [--probe NAME]                      ping
#   scripts/probe.zsh <command> [args...]                        same as offstage-probe <command>
#
# Serve options: --out-dir DIR --config a|b|c --store NAME --no-session --allow-reveal --nsevent
# --full-urls (offstage-probe help). The log is build/probe/<NAME>.log. Build the probe first:
#   scripts/swiftpm.zsh build --product offstage-probe
set -euo pipefail
zmodload zsh/datetime
zmodload zsh/zselect

root=${0:A:h:h}
binary=$root/build/swiftpm/release/offstage-probe
probe_dir=$root/build/probe

[[ -x $binary ]] || { print -u2 "probe.zsh: missing $binary; run scripts/swiftpm.zsh build --product offstage-probe"; exit 2 }

# probe_name <args...>: the value of --probe, or "probe".
probe_name() {
  local -a args=("$@")
  local index=${args[(i)--probe]}
  (( index < ${#args} )) && print -r -- ${args[index+1]} || print probe
}

start_probe() {
  local name=$(probe_name "$@")
  mkdir -p -m 700 $probe_dir
  local log=$probe_dir/$name.log
  if $binary ping --probe $name >/dev/null 2>&1; then
    print -u2 "probe.zsh: probe '$name' is already running"; return 1
  fi
  nohup $binary serve "$@" >>$log 2>&1 &!
  local deadline=$(( EPOCHREALTIME + 30 ))
  until $binary ping --probe $name >/dev/null 2>&1; do
    if (( EPOCHREALTIME > deadline )); then
      print -u2 "probe.zsh: probe '$name' did not answer within 30 s; see $log"; tail -5 $log >&2; return 1
    fi
    zselect -t 20 || true  # zselect returns 1 when it times out
  done
  $binary sessions --probe $name
}

stop_probe() {
  local name=$(probe_name "$@")
  local pid
  pid=$($binary ping --probe $name 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"]["pid"])') || {
    print "probe.zsh: probe '$name' is not running"; return 0
  }
  $binary quit --probe $name >/dev/null || true
  local deadline=$(( EPOCHREALTIME + 10 ))
  while kill -0 $pid 2>/dev/null; do
    if (( EPOCHREALTIME > deadline )); then kill -TERM $pid 2>/dev/null || true; break; fi
    zselect -t 10 || true
  done
  print "probe.zsh: stopped '$name' (pid $pid)"
}

command=${1:-}
[[ -n $command ]] || { $binary help; exit 2 }
shift
case $command in
  start) start_probe "$@" ;;
  stop) stop_probe "$@" ;;
  status) exec $binary ping "$@" ;;
  *) exec $binary $command "$@" ;;
esac
