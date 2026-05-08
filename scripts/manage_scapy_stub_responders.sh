#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MAP_FILE="${1:-$ROOT/results/bf_injected_mapping.tsv}"
PID_DIR=/tmp/scapy_stub_responders
RESPONDER=$ROOT/scripts/scapy_icmp_responder.py

start_all() {
  mkdir -p "$PID_DIR"
  if [[ ! -f "$MAP_FILE" ]]; then
    echo "mapping file not found: $MAP_FILE" >&2
    exit 1
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 not found" >&2
    exit 1
  fi

  # header: prefix r1_if r1_ip ns_name ns_if ns_ip
  tail -n +2 "$MAP_FILE" | while IFS=$'\t' read -r prefix r1_if r1_ip ns_name ns_if ns_ip; do
    [[ -n "${ns_name:-}" && -n "${ns_if:-}" ]] || continue
    pid_file="$PID_DIR/${ns_name}.pid"
    if [[ -f "$pid_file" ]] && kill -0 "$(cat "$pid_file")" 2>/dev/null; then
      echo "already running: $ns_name"
      continue
    fi

    echo "start responder ns=$ns_name if=$ns_if (mirror-dst mode)"
    ip netns exec "$ns_name" \
      python3 "$RESPONDER" --iface "$ns_if" --src-mode mirror-dst --verbose \
      >"$PID_DIR/${ns_name}.log" 2>&1 &
    echo $! > "$pid_file"
  done
}

stop_all() {
  mkdir -p "$PID_DIR"
  shopt -s nullglob
  for pid_file in "$PID_DIR"/*.pid; do
    pid=$(cat "$pid_file" 2>/dev/null || true)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      echo "stopped pid=$pid"
    fi
    rm -f "$pid_file"
  done
}

status_all() {
  mkdir -p "$PID_DIR"
  shopt -s nullglob
  found=0
  for pid_file in "$PID_DIR"/*.pid; do
    found=1
    name=$(basename "$pid_file" .pid)
    pid=$(cat "$pid_file" 2>/dev/null || true)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      echo "$name: running (pid=$pid, log=$PID_DIR/${name}.log)"
    else
      echo "$name: stale"
    fi
  done
  if [[ $found -eq 0 ]]; then
    echo "no responders"
  fi
}

cmd="${2:-start}"
case "$cmd" in
  start) start_all ;;
  stop) stop_all ;;
  status) status_all ;;
  *)
    echo "usage: $0 [mapping.tsv] {start|stop|status}" >&2
    exit 1
    ;;
esac
