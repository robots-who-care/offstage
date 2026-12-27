# Source this at the top of any script that bundles, registers, starts or kills the app (ofs-7p8).
#
# All of them share build/Offstage.app and one launchd label, so two runs at once kill each
# other's instance. `hold_app_lock` makes the script take the lock itself:
#
#   source ${0:A:h}/lib/app-lock.zsh      # harness/ scripts: ${0:A:h:h}/scripts/lib/app-lock.zsh
#   hold_app_lock ${0:A} "$@"
#
# The first call runs the whole script again under `lockf`, waiting for any other holder (and saying
# so), then exits with its status. The rerun sees OFFSTAGE_APP_LOCK_HELD and carries on. A caller
# that already holds the same lock (`lockf -t 1800 build/offstage-app.lock <script>`, the older
# convention) is recognized by its `lockf` process among the script's ancestors, so the two ways of
# locking never deadlock each other.
#
# Environment:
#   OFFSTAGE_APP_LOCK_TIMEOUT  seconds to wait for the lock (default 1800); then exit 75
#   OFFSTAGE_APP_LOCK_FILE     the lock file (default build/offstage-app.lock)

_app_lock_default_file=${${(%):-%x}:A:h:h:h}/build/offstage-app.lock

_app_lock_file() {
  print -- ${OFFSTAGE_APP_LOCK_FILE:-$_app_lock_default_file}
}

# True when an ancestor process is a `lockf` holding `$1`. An ancestor may name the lock by a
# relative path (`lockf -t 1800 build/offstage-app.lock ...`), which never matches the absolute
# one; taking the lock again under it waits on itself until the timeout. So a `lockf` naming a
# file of the same name counts too, but only while the lock is actually held.
_app_lock_held_by_ancestor() {
  local lock_file=$1 pid=$$ line parent arguments
  while (( pid > 1 )); do
    line=$(ps -o ppid=,command= -p $pid 2>/dev/null) || return 1
    read -r parent arguments <<< $line
    [[ $arguments == *lockf*$lock_file* ]] && return 0
    if [[ $arguments == *lockf*${lock_file:t}* ]] && ! lockf -t 0 $lock_file true 2>/dev/null; then
      return 0
    fi
    [[ $parent == <-> ]] || return 1
    pid=$parent
  done
  return 1
}

# Runs the calling script under the app lock unless it is already held. Never returns when it had to
# take the lock: it exits with the script's status.
hold_app_lock() {
  local script=$1; shift
  [[ -n ${OFFSTAGE_APP_LOCK_HELD:-} ]] && return 0
  local lock_file=$(_app_lock_file) timeout=${OFFSTAGE_APP_LOCK_TIMEOUT:-1800}
  mkdir -p ${lock_file:h}
  if _app_lock_held_by_ancestor $lock_file; then
    export OFFSTAGE_APP_LOCK_HELD=1
    return 0
  fi
  if ! lockf -t 0 $lock_file true 2>/dev/null; then
    print -u2 "${script:t}: another run holds the app lock ($lock_file); waiting up to ${timeout}s"
  fi
  OFFSTAGE_APP_LOCK_HELD=1 lockf -t $timeout $lock_file $script "$@"
  local status_code=$?
  if (( status_code == 75 )) && ! lockf -t 0 $lock_file true 2>/dev/null; then
    print -u2 "${script:t}: gave up waiting ${timeout}s for the app lock ($lock_file)"
  fi
  exit $status_code
}
