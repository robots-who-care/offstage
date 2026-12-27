#!/bin/zsh
# Serves the Offstage fixture pages on two local origins.
#
#   serve.zsh --list           print "<case-id> <url>" per case (no server needed)
#   serve.zsh --start          start in the background (pid file under build/)
#   serve.zsh --stop           stop the background server
#   serve.zsh [--foreground]   run in the foreground until interrupted
#
# Origins: http://127.0.0.1:$FIXTURE_PORT1 (default 18461) and
#          http://localhost:$FIXTURE_PORT2 (default 18462).
# Different host names make them cross-origin with separate cookie jars.
set -euo pipefail

fixtures_dir=${0:A:h}
root=${fixtures_dir:h:h}
state_dir=$root/build/harness/fixtures
pid_file=$state_dir/server.pid
port1=${FIXTURE_PORT1:-18461}
port2=${FIXTURE_PORT2:-18462}
origin1=http://127.0.0.1:$port1
origin2=http://localhost:$port2

list_cases() {
  python3 -I - $fixtures_dir/cases.json $origin1 $origin2 <<'PY'
import json, sys
path, o1, o2 = sys.argv[1:4]
for case in json.load(open(path))["cases"]:
    print(case["id"], case["url"].replace("{o1}", o1).replace("{o2}", o2))
PY
}

wait_until_ready() {
  zmodload zsh/datetime
  local deadline=$(( EPOCHREALTIME + 10 ))
  until curl -fs -o /dev/null $origin1/fixture-config.js && curl -fs -o /dev/null $origin2/fixture-config.js; do
    (( EPOCHREALTIME < deadline )) || { print -u2 "serve: server did not become ready"; return 1 }
    sleep 0.1
  done
}

start_server() {
  mkdir -p $state_dir
  if [[ -f $pid_file ]] && kill -0 "$(<$pid_file)" 2>/dev/null; then
    print "serve: already running (pid $(<$pid_file))"; return 0
  fi
  python3 -I $fixtures_dir/server.py $port1 $port2 >$state_dir/server.log 2>&1 &
  print -r -- $! >$pid_file
  disown
  wait_until_ready
  print "serve: $origin1 and $origin2 (pid $(<$pid_file))"
}

stop_server() {
  [[ -f $pid_file ]] || { print "serve: not running"; return 0 }
  kill "$(<$pid_file)" 2>/dev/null || true
  rm -f $pid_file
  print "serve: stopped"
}

case ${1:---foreground} in
  --list) list_cases ;;
  --start) start_server ;;
  --stop) stop_server ;;
  --foreground) print -u2 "serve: $origin1 and $origin2 (ctrl-c to stop)"; exec python3 -I $fixtures_dir/server.py $port1 $port2 ;;
  *) print -u2 "usage: serve.zsh [--list|--start|--stop|--foreground]"; exit 2 ;;
esac
