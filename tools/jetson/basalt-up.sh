#!/usr/bin/env bash
# basalt-up.sh - start the Basalt server, bring up one model, put every other model away.
#
#   ./basalt-up.sh                      # start (or reuse) the server, load muse, unload the rest
#   ./basalt-up.sh --model qwen4        # same, for another alias in the config
#   ./basalt-up.sh --others sleep       # park the others instead: frees VRAM, keeps the RAM copy, wakes faster
#   ./basalt-up.sh --restart --smoke    # fresh server, then a one-token request to prove it works
#   ./basalt-up.sh --status             # just show what is loaded
#
# Exit status: 0 ok · 2 server not answering · 3 model not loaded · 4 others still resident
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)          # this script's directory, anywhere in the filesystem
REPO=${REPO:-$(cd "$HERE/../.." && pwd)}                   # the checkout: bin/basalt and the config live there
CONFIG=${CONFIG:-${BASALT_CONFIG:-$REPO/basalt_jetson.json}}   # copy tools/jetson/basalt_jetson.example.json over it
RUN_DIR=${RUN_DIR:-$REPO/run}
LOG_DIR=${LOG_DIR:-$REPO/logs}
MODEL=muse OTHERS=unload RESTART=0 SMOKE=0 STATUS_ONLY=0 WAIT=420 LOAD_WAIT=420

while [[ $# -gt 0 ]]; do
  case $1 in
    -m|--model)    MODEL=$2; shift 2 ;;
    -c|--config)   CONFIG=$2; shift 2 ;;
    --others)      OTHERS=$2; shift 2 ;;          # unload | sleep | keep
    --restart)     RESTART=1; shift ;;
    --smoke)       SMOKE=1; shift ;;
    --status)      STATUS_ONLY=1; shift ;;
    --wait)        WAIT=$2; LOAD_WAIT=$2; shift 2 ;;
    -h|--help)     sed -n '2,12p' "$0"; exit 0 ;;
    *)             echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

BIN=$REPO/bin/basalt
log()  { printf '\033[2m%s\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit "${2:-2}"; }
[[ -x $BIN ]]        || die "$BIN not built - see ORIN-PORT.md" 2
[[ -f $CONFIG ]]     || die "no config at $CONFIG" 2
command -v curl   >/dev/null || die "curl is required" 2
command -v python3 >/dev/null || die "python3 is required" 2

# host, port and the alias list come from the config itself, so the script cannot drift from it
read -r HOST PORT ALIASES < <(python3 - "$CONFIG" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
s = c.get("server", {})
print(s.get("host", "127.0.0.1"), s.get("port", 8080),
        " ".join(m.get("alias") or m["model"].rsplit("/", 1)[-1] for m in c.get("models", [])))
PY
) || die "cannot read $CONFIG" 2
BASE=http://$HOST:$PORT
PIDFILE=$RUN_DIR/basalt.pid
AUTH=(); [[ -n ${BASALT_API_KEY:-} ]] && AUTH=(-H "Authorization: Bearer $BASALT_API_KEY")

state() {   # status of one alias: loaded | loading | unloaded | sleeping | failed | missing
  curl -sf -m 10 "$BASE/v1/models" 2>/dev/null | python3 -c '
import json, sys
want = sys.argv[1]
try: rows = json.load(sys.stdin)["data"]
except Exception: raise SystemExit(1)
for m in rows:
    if m.get("id") == want:
        s = m.get("status"); print(s.get("value") if isinstance(s, dict) else s); break
else: print("missing")' "$1"
}

router_idle() {   # nothing loading and nothing queued
  curl -sf -m 10 "$BASE/v1/status" 2>/dev/null | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(1)
c = d.get("concurrency") or {}
sys.exit(0 if not (d.get("loading") or c.get("queued")) else 1)'
}

settle() {   # wait out the server's own startup loads and any swap in flight
  local budget=${1:-180} waited=0 n
  while (( waited < budget )); do
    n=$(curl -sf -m 10 "$BASE/v1/models" 2>/dev/null | python3 -c '
import json, sys
try: rows = json.load(sys.stdin)["data"]
except Exception: print("?"); raise SystemExit
busy = ("starting", "loading", "checking")
print(sum(1 for m in rows if (m["status"].get("value") if isinstance(m.get("status"), dict) else m.get("status")) in busy))')
    if [[ ${n:-?} == 0 ]] && router_idle; then return 0; fi
    sleep 3; waited=$((waited + 3))
  done
  return 1
}

show() {
  curl -sf -m 10 "$BASE/v1/models" | python3 -c '
import json, sys
for m in json.load(sys.stdin)["data"]:
    s = m.get("status"); s = s.get("value") if isinstance(s, dict) else s
    eff = ", ".join((m.get("reasoning") or {}).get("supported_efforts") or [])
    print("  %-10s %-9s ctx %-7s %s%s" % (m["id"], s, m.get("context_length") or "?",
          ",".join((m.get("architecture") or {}).get("input_modalities") or []),
          ("  thinking: " + eff) if eff else ""))'
}

api() {     # api POST|GET path [json] -> sets CODE and BODY
  local method=$1 path=$2 body=${3:-}
  if [[ $method == GET ]]; then
    BODY=$(curl -sf -m "$WAIT" "${AUTH[@]}" "$BASE$path" 2>/dev/null); CODE=$?; CODE=$([[ $CODE -eq 0 ]] && echo 200 || echo 000); return
  fi
  CODE=$(curl -s -m "$WAIT" -o /tmp/basalt-up.body -w '%{http_code}' -X POST "${AUTH[@]}" \
         -H 'Content-Type: application/json' -d "${body:-{\}}" "$BASE$path")
  BODY=$(cat /tmp/basalt-up.body 2>/dev/null)
}

port_free() { ! curl -s -m 2 -o /dev/null "$BASE/v1/models" 2>/dev/null; }

started_since() {   # only trust a /v1/status that belongs to the server we just launched
  curl -sf -m 5 "$BASE/v1/status" 2>/dev/null | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(1)
sys.exit(0 if int(d.get("started") or 0) >= int(sys.argv[1]) else 1)' "$1"
}

# bin/basalt serve runs a python supervisor (`python -m serve.server --config ...`) which listens on the port
# and spawns one engine process (`bin/basalt --serve --model ...`) per loaded model, in its own process group.
# The supervisor is what gets signalled; stray engines are swept afterwards because they are not in its group.
sup_pid() {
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

running_pid() { sup_pid; }

stop_server() {
  local p e
  p=$(sup_pid)
  if [[ -n $p ]]; then
    log "stopping the server (pid $p); its engine children follow"
    kill -TERM "$p" 2>/dev/null
    for _ in $(seq 1 90); do kill -0 "$p" 2>/dev/null || break; sleep 1; done
    if kill -0 "$p" 2>/dev/null; then log "still up after 90s, SIGKILL"; kill -KILL "$p"; sleep 3; fi
    rm -f "$PIDFILE"
  fi
  for e in $(engine_pids); do
    log "  engine pid $e still holds the model, SIGTERM"
    kill -TERM "$e" 2>/dev/null
  done
  for _ in $(seq 1 60); do [[ -z $(engine_pids) ]] && port_free && break; sleep 1; done
  if port_free; then log "stopped, $BASE closed"; else log "warning: $BASE still answers"; fi
}

start_server() {
  mkdir -p "$RUN_DIR" "$LOG_DIR"
  local log_file=$LOG_DIR/basalt-$(date +%Y%m%d-%H%M%S).log t0 pid=""
  t0=$(date +%s)
  for _ in $(seq 1 60); do port_free && break; sleep 1; done
  port_free || die "something is still answering on $BASE; stop it or use --restart" 2
  log "starting: $(basename "$BIN") serve --config $(basename "$CONFIG")   log $log_file"
  ( cd "$REPO" && setsid nohup "$BIN" serve --config "$CONFIG" >>"$log_file" 2>&1 & )
  LOG_FILE=$log_file
  for _ in $(seq 1 "$WAIT"); do
    pid=$(sup_pid)
    [[ -n $pid ]] && { echo "$pid" > "$PIDFILE"; break; }
    sleep 1
  done
  [[ -n $pid ]] || { tail -20 "$log_file"; die "the server never came up, see $log_file" 2; }
  for _ in $(seq 1 "$WAIT"); do
    if api GET /v1/models && [[ -n $BODY ]] && started_since "$t0"; then
      log "API up on $BASE (pid $pid)"; return 0
    fi
    kill -0 "$pid" 2>/dev/null || { tail -20 "$log_file"; die "server exited during startup, see $log_file" 2; }
    sleep 1
  done
  tail -20 "$log_file"; die "no /v1/models of our own on $BASE after ${WAIT}s, see $log_file" 2
}

# --- control loop: get $MODEL resident and keep it there, everything else not ---
send_load() {
  api POST /v1/load "{\"model\": \"$MODEL\"}"
  case $CODE in
    200|202|204) return 0 ;;
    404) die "$MODEL is not an alias in $(basename "$CONFIG") (aliases: $ALIASES)" 3 ;;
    *)   return 1 ;;
  esac
}

wait_loaded() {   # poll until $MODEL is resident; the server queues behind a swap rather than refusing
  local waited=0 last="" s
  while (( waited < LOAD_WAIT )); do
    s=$(state "$MODEL"); [[ -z $s ]] && s="?"
    [[ $s == loaded ]] && { log "  $MODEL resident after ${waited}s"; return 0; }
    [[ $s == failed ]] && { tail -25 "${LOG_FILE:-/dev/null}"; die "$MODEL failed to load, see ${LOG_FILE:-no log}" 3; }
    [[ $s != "$last" ]] && { log "  $s"; last=$s; }
    sleep 3; waited=$((waited + 3))
  done
  return 1
}

load_model() {
  local s; s=$(state "$MODEL") || die "server is not answering on $BASE" 2
  [[ $s == loaded ]] && { log "$MODEL already loaded"; return 0; }
  log "loading $MODEL (now: $s)"
  settle "$WAIT" || log "  router still busy after ${WAIT}s, sending the load anyway"
  for _ in $(seq 1 8); do
    send_load && break
    log "  load refused (HTTP $CODE $BODY), waiting for the router"; settle 120; sleep 3
  done
  wait_loaded && return 0
  die "$MODEL still not loaded after ${LOAD_WAIT}s (check free -h, see ${LOG_FILE:-log})" 3
}

verify_loaded() {   # the server's own autoload can name another model and evict ours: re-assert it
  local try
  for try in 1 2 3; do
    settle 90 || true
    [[ $(state "$MODEL") == loaded ]] && return 0
    log "$MODEL was evicted, loading it again (attempt $try)"
    send_load || sleep 5
    wait_loaded || return 1
  done
  return 1
}

clear_others() {
  [[ $OTHERS == keep ]] && { log "leaving the other models as they are"; return 0; }
  local verb=$OTHERS path; [[ $verb == sleep ]] && path=/sleep || path=/v1/unload
  local others s rc=0
  others=$(curl -sf -m 10 "$BASE/v1/models" | python3 -c '
import json, sys
for m in json.load(sys.stdin)["data"]:
    s = m.get("status"); s = s.get("value") if isinstance(s, dict) else s
    if m["id"] != sys.argv[1] and s in ("loaded", "sleeping", "loading"): print(m["id"])' "$MODEL")
  for s in $others; do
    log "$verb $s"
    for _ in $(seq 1 8); do
      settle 90 || true                                                     # a swap owns the router; ask when it is free
      api POST "$path" "{\"model\": \"$s\"}"
      [[ $CODE == 200 || $CODE == 202 || $CODE == 204 || $CODE == 404 ]] && break
      [[ $CODE == 409 ]] || break
      log "  $s is mid-swap or mid-request, asking again shortly"
    done
    for _ in $(seq 1 30); do
      case $(state "$s") in unloaded|missing|sleeping) break ;; esac
      sleep 2
    done
    local fin; fin=$(state "$s")
    if [[ $fin == unloaded || $fin == missing || ( $verb == sleep && $fin == sleeping ) ]]; then
      log "  $s -> $fin"
    else
      log "  $s -> $fin (still resident)"; rc=4
    fi
  done
  return $rc
}

smoke() {
  log "smoke test against $MODEL"
  local out
  out=$(curl -s -m 120 "${AUTH[@]}" "$BASE/v1/chat/completions" -H 'Content-Type: application/json' -d "{
    \"model\": \"$MODEL\", \"messages\": [{\"role\": \"user\", \"content\": \"Reply with exactly: up\"}],
    \"max_tokens\": 32, \"reasoning_effort\": \"none\"}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception as e:
    print("no json:", e); raise SystemExit(1)
if "error" in d: print("error:", d["error"]); raise SystemExit(1)
t = d.get("timings") or {}
u = d.get("usage") or {}
print("reply %r  %d tok in %.1fs%s" % (((d["choices"][0]["message"] or {}).get("content") or "")[:24],
      u.get("completion_tokens", 0), (t.get("predicted_ms") or 0) / 1000,
      ("  %.1f t/s" % t["predicted_per_second"]) if t.get("predicted_per_second") else ""))')
  echo "  $out"; [[ $out == error* || $out == no* ]] && return 3; return 0
}

# --- main ---
P=$(running_pid)
if [[ $STATUS_ONLY == 1 ]]; then
  [[ -z $P ]] && die "no basalt server is running" 2
  log "pid $P on $BASE"; show; exit 0
fi
if [[ $RESTART == 1 && -n $P ]]; then stop_server; P=""; fi
if [[ -z $P ]]; then start_server; else log "reusing the server already on $BASE (pid $P)"; fi
[[ -z ${LOG_FILE:-} ]] && LOG_FILE=$(ls -t "$LOG_DIR"/basalt-*.log 2>/dev/null | head -1)

load_model; RC=$?
clear_others || RC=$?
verify_loaded || { log "could not leave $MODEL resident"; RC=3; }
echo; show
echo "  $(free -h | awk 'NR==2{print "RAM used "$3" of "$2", "$7" free"}')"
[[ $SMOKE == 1 ]] && { smoke || RC=$?; }
log "pid $(running_pid) · log ${LOG_FILE:-?} · api $BASE/v1"
exit $RC
