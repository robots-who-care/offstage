# Helpers for the running Offstage app process (ofs-ueh). Source this; nothing runs on source.
#
# Callers that stop or start the app hold build/offstage-app.lock first (scripts/lib/app-lock.zsh).

# Prints the pid of the agent job's running process, or nothing. Asks launchd, because `ps` shows
# only a relative executable name for the app and so cannot tell this bundle's process from another.
running_app_pid() {
  local label=$1 pid
  pid=$(launchctl print gui/$(id -u)/$label 2>/dev/null | awk '$1 == "pid" && $2 == "=" {print $3; exit}')
  [[ $pid == <-> ]] && print -- $pid
}

# Prints a process's start time as epoch seconds, or nothing when the pid is gone.
process_start_epoch() {
  local started=$(ps -o lstart= -p $1 2>/dev/null)
  read -r started <<< $started
  [[ -n $started ]] || return 1
  # ps prints local time such as "Fri Dec 18 03:04:05 2026".
  date -j -f '%a %b %e %T %Y' $started +%s
}

# Asks launchd to stop the agent job `$1` (SIGTERM) and waits for the old pid to go. launchd starts the
# next build on demand. Succeeds when nothing was running.
stop_agent_job() {
  local label=$1 pid=$(running_app_pid $1) waited=0
  [[ -n $pid ]] || return 0
  launchctl kill SIGTERM gui/$(id -u)/$label 2>/dev/null
  while kill -0 $pid 2>/dev/null; do
    (( waited++ >= 100 )) && { print -u2 "app-process.zsh: pid $pid still running 10 s after SIGTERM"; return 1 }
    sleep 0.1
  done
}

# Succeeds when the agent job `$1` is running a process that started before `$2` (the bundle's
# Offstage executable) was last written, so it answers with code older than the bundle. Prints both times.
running_app_is_stale() {
  local label=$1 executable=$2 pid=$(running_app_pid $1)
  [[ -n $pid ]] || return 1
  local started=$(process_start_epoch $pid) modified
  [[ $started == <-> ]] || return 1 # the process ended after launchd named it
  zmodload -F zsh/stat b:zstat
  modified=$(zstat +mtime $executable)
  (( started < modified )) || return 1
  print -- "pid $pid started $(date -r $started '+%F %T'), bundle binary written $(date -r $modified '+%F %T')"
}
