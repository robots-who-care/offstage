#!/bin/zsh
# Runs the corpus replay server (harness/corpus/serve.py).
#
#   serve.zsh --start [--port N]   start in the background; idempotent
#   serve.zsh --stop               stop it
#   serve.zsh --stats              print the request/miss counters as JSON
#   serve.zsh --urls               print "<id> <url>" per corpus page
#   serve.zsh --pages-file <path>  write the page URLs as a JSON array of strings
#   serve.zsh [--foreground]       run until interrupted
#
# Port: --port, else $OFFSTAGE_CORPUS_PORT, else 18770. Pages are served at
# http://<host>.localhost:<port>/..., for example http://www.bbc.com.localhost:18770/news
set -euo pipefail
path=(/usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin $path)
zmodload zsh/datetime

here=${0:A:h}
root=${here:h:h}
state_dir=$root/build/harness/corpus
pid_file=$state_dir/server.pid
port=${OFFSTAGE_CORPUS_PORT:-18770}
action=--foreground
pages_file=""

while (( $# )); do
  case $1 in
    --port) port=${2:?}; shift 2 ;;
    --start|--stop|--stats|--urls|--foreground) action=$1; shift ;;
    --pages-file) action=--pages-file; pages_file=${2:?}; shift 2 ;;
    *) print -u2 "serve.zsh: unknown option $1"; exit 2 ;;
  esac
done
control=http://127.0.0.1:$port/__corpus

is_running() { [[ -f $pid_file ]] && kill -0 "$(<$pid_file)" 2>/dev/null }

wait_until_ready() {
  local deadline=$(( EPOCHREALTIME + 10 ))
  until curl -fs -m 2 -o /dev/null $control/pages; do
    (( EPOCHREALTIME < deadline )) || { print -u2 "corpus: server did not become ready; see $state_dir/server.log"; return 1 }
    sleep 0.1
  done
}

start_server() {
  [[ -f $here/data/manifest.json ]] || { print -u2 "corpus: no recording; run $here/record.zsh"; return 1 }
  mkdir -p $state_dir
  if is_running; then
    print "corpus: already running (pid $(<$pid_file))"; return 0
  fi
  if curl -s -m 1 -o /dev/null http://127.0.0.1:$port/; then
    print -u2 "corpus: port $port is already in use by something else"; return 1
  fi
  python3 -I $here/serve.py --data $here/data --port $port >$state_dir/server.log 2>&1 &
  print -r -- $! >$pid_file
  disown
  wait_until_ready
  print "corpus: serving on port $port (pid $(<$pid_file))"
}

stop_server() {
  is_running && kill "$(<$pid_file)" 2>/dev/null || true
  rm -f $pid_file
}

case $action in
  --start) start_server ;;
  --stop) stop_server ;;
  --stats) curl -fs $control/stats ;;
  --urls) curl -fs $control/pages | python3 -I -c 'import json,sys; [print(p["id"], p["url"]) for p in json.load(sys.stdin)]' ;;
  --pages-file)
    curl -fs $control/pages | python3 -I -c 'import json,sys; json.dump([p["url"] for p in json.load(sys.stdin)], open(sys.argv[1], "w"), indent=1)' $pages_file ;;
  --foreground) exec python3 -I $here/serve.py --data $here/data --port $port ;;
esac
