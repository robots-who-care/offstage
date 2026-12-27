#!/bin/zsh
# Compares footprint(1) with the kernel's per-process ledger for each pid (ofs-faf.19, the "within 5%
# of footprint(1)" criterion), with a hard timeout per pid because footprint(1) can hang.
#
# Usage: scripts/check-footprint.zsh [--tolerance PERCENT] <pid>...
#   Pass the pids from `offstage-mcp status --json` (sessions[].browser.processes[].pid, and
#   app.footprint.responsible_processes[].pid); the numbers in that report come from the same
#   ledger (`ri_phys_footprint` through `proc_pid_rusage`, and WebKit's `physicalFootprint`).
#
# Environment: FOOTPRINT_TIMEOUT seconds per pid (default 8).
#
# Exit 0 when every pid agrees within the tolerance (default 5), 1 when one differs, 3 when
# footprint(1) did not answer for any pid (hung, killed at the timeout), which is not a pass.
set -uo pipefail

root=${0:A:h:h}
tolerance=5
if [[ ${1:-} == --tolerance ]]; then tolerance=$2; shift 2; fi
(( $# > 0 )) || { print -u2 "usage: check-footprint.zsh [--tolerance PERCENT] <pid>..."; exit 2 }
timeout_seconds=${FOOTPRINT_TIMEOUT:-8}
workdir=$(mktemp -d)
trap 'rm -rf $workdir' EXIT

# Prints the footprint(1) total for one pid in MiB, or nothing when it hangs or fails.
footprint_tool_mb() {
  local pid=$1 output=$workdir/$1.json
  /usr/bin/footprint -f bytes -j $output -p $pid < /dev/null > /dev/null 2>&1 &
  local tool=$!
  local waited=0
  while kill -0 $tool 2>/dev/null; do
    (( waited >= timeout_seconds * 10 )) && { kill -9 $tool 2>/dev/null; wait $tool 2>/dev/null; return 1 }
    sleep 0.1
    waited=$((waited + 1))
  done
  wait $tool 2>/dev/null
  jq -e '."total footprint" / 1048576' $output 2>/dev/null
}

kernel_mb() {
  python3 -B -I $root/harness/lib/rusage_footprint.py $1
}

answered=0
failed=0
for pid in $@; do
  kernel=$(kernel_mb $pid) || { print "pid $pid: not readable (exited?)"; continue }
  if tool=$(footprint_tool_mb $pid); then
    answered=$((answered + 1))
    difference=$(print "scale=2; d = ($kernel - $tool) * 100 / $tool; if (d < 0) -d else d" | bc)
    verdict=ok
    (( $(print "$difference > $tolerance" | bc) )) && { verdict=DIFFERS; failed=1 }
    print "pid $pid: kernel ${kernel} MB, footprint(1) ${tool} MB, difference ${difference}% $verdict"
  else
    print "pid $pid: kernel ${kernel} MB, footprint(1) gave no answer within ${timeout_seconds}s"
  fi
done

(( failed )) && exit 1
(( answered == 0 )) && { print -u2 "check-footprint.zsh: footprint(1) answered for no pid; nothing was compared"; exit 3 }
exit 0
