#!/usr/bin/env bash
# unbound-run.sh - start Basalt on the Qwen4-35B-A3B-Unbound NVFP4 pack and leave it running.
#
#   ./unbound-run.sh                  # start (or reuse) the server, keep qwen4 resident, put muse away
#   ./unbound-run.sh --restart        # fresh server: re-plans the weight allocation (do it after RAM frees up)
#   ./unbound-run.sh --status         # what is resident, plus RAM left and where the weights landed
#   ./unbound-run.sh --stop           # stop the server and sweep its engine children
#   ./unbound-run.sh --log            # follow the newest server log (Ctrl-C to leave)
#   ./unbound-run.sh --others sleep    # park the other model instead of unloading it
#   ./unbound-run.sh --model muse      # same launcher for the other alias in the config
#
# It is a thin front over basalt-up.sh, which owns the startup races (the config's background autoload and
# the dying server that keeps answering). Everything here adds is --stop, --log and a placement read-out.
#
# Exit status: 0 running · 2 the server never came up · 3 the model is not resident · 4 another model is still resident
set -uo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
UP=$DIR/basalt-up.sh
REPO=${REPO:-$(cd "$DIR/../.." && pwd)}               # the checkout: bin/basalt and the config live there
CONFIG=${CONFIG:-${BASALT_CONFIG:-$REPO/basalt_jetson.json}}
RUN_DIR=${RUN_DIR:-$REPO/run}
LOG_DIR=${LOG_DIR:-$REPO/logs}
PIDFILE=$RUN_DIR/basalt.pid

MODEL=qwen4 ACTION=start WAIT=420 PASS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    -m|--model)    MODEL=$2; shift 2 ;;
    -c|--config)   CONFIG=$2; PASS+=(--config "$2"); shift 2 ;;
    --others)      PASS+=(--others "$2"); shift 2 ;;          # unload | sleep | keep
    --restart)     ACTION=restart; PASS+=(--restart); shift ;;
    --status)      ACTION=status; PASS+=(--status); shift ;;
    --stop)        ACTION=stop; shift ;;
    --log)         ACTION=log; shift ;;
    --wait)        PASS+=(--wait "$2"); WAIT=$2; shift 2 ;;
    --smoke)       PASS+=(--smoke); shift ;;
    -h|--help)     sed -n '2,16p' "$0"; exit 0 ;;
    *)             printf '\033[31merror:\033[0m unknown option: %s\n' "$1" >&2; exit 2 ;;
  esac
done

log() { printf '\033[2m%s\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit "${2:-2}"; }
[[ -x $REPO/bin/basalt ]] || die "$REPO/bin/basalt not built - see ORIN-PORT.md" 2
[[ -f $UP ]]              || die "$UP not found" 2
[[ -f $CONFIG ]]          || die "no config at $CONFIG" 2

read -r HOST PORT < <(python3 - "$CONFIG" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])).get("server", {})
print(s.get("host", "127.0.0.1"), s.get("port", 8080))
PY
) || die "cannot read $CONFIG" 2
BASE=http://$HOST:$PORT

sup_pid() {   # the python supervisor that holds the port, not the engine processes it spawns
  local p
  if [[ -f $PIDFILE ]]; then
    p=$(cat "$PIDFILE" 2>/dev/null)
    if [[ -n $p ]] && kill -0 "$p" 2>/dev/null && ps -p "$p" -o args= 2>/dev/null | grep -q "serve\.server"; then
      echo "$p"; return
    fi
  fi
  pgrep -f "serve\.server.*$(basename "$CONFIG")" 2>/dev/null | head -1
}
engine_pids() { pgrep -f "bin/basalt --serve --model" 2>/dev/null; }
port_open() { curl -s -m 2 -o /dev/null "$BASE/v1/models" 2>/dev/null; }
newest_log() { ls -t "$LOG_DIR"/basalt-*.log 2>/dev/null | head -1; }

placement() {   # where the last load put the weights, from the newest server log
  local f; f=$(newest_log)
  [[ -n $f ]] || { echo "  no server log in $LOG_DIR yet"; return; }
  grep -E '^\[server\] (loaded|kv|placed|ram|weights|warning)' "$f" | tail -6 | sed 's/^\[server\] /  /'
}

ram() { free -h | awk 'NR==2{print "  RAM used "$3" of "$2", "$7" free"}'; }

case $ACTION in
  stop)
    p=$(sup_pid)
    [[ -z $p ]] && { log "no basalt server is running on $BASE"; exit 0; }
    log "stopping the server (pid $p); its engine children follow"
    kill -TERM "$p" 2>/dev/null
    for _ in $(seq 1 90); do kill -0 "$p" 2>/dev/null || break; sleep 1; done
    kill -0 "$p" 2>/dev/null && { log "still up after 90s, SIGKILL"; kill -KILL "$p"; sleep 3; }
    rm -f "$PIDFILE"
    for e in $(engine_pids); do log "  engine pid $e still holds a model, SIGTERM"; kill -TERM "$e" 2>/dev/null; done
    for _ in $(seq 1 60); do [[ -z $(engine_pids) ]] && ! port_open && break; sleep 1; done
    port_open && { log "warning: $BASE still answers"; exit 2; }
    log "stopped, $BASE closed"; ram; exit 0 ;;

  log)
    f=$(newest_log); [[ -n $f ]] || die "no log in $LOG_DIR" 2
    log "following $f"; exec tail -f "$f" ;;

  status)
    [[ -z $(sup_pid) ]] && die "no basalt server is running on $BASE" 2
    "$UP" --model "$MODEL" --status; placement; ram; exit 0 ;;

  start|restart)
    "$UP" --model "$MODEL" "${PASS[@]}"; RC=$?
    echo
    placement
    ram
    log "api $BASE/v1 · model '$MODEL' · pid $(sup_pid) · log $(newest_log)"
    exit $RC ;;
esac
