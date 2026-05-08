#!/usr/bin/env bash
set -euo pipefail
umask 077

# Auto-elevate because this script needs docker, nsenter and ip netns privileges.
if [ "${EUID}" -ne 0 ]; then
  exec sudo -E bash "$0" "$@"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONF_DIR="$ROOT/conf/fattree2-ospf"
BF_SNAPSHOT_DIR="${BF_SNAPSHOT_DIR:-$ROOT/conf/fattree2-ospf-bfstrict}"
CFG_DIR="$CONF_DIR/configs"
OUT_DIR="$ROOT/results"
SCRIPT_LOG="$ROOT/scripts/batfish_inject_and_export.log"
BF_HOST="${BF_HOST:-127.0.0.1}"
BF_PORT="${BF_PORT:-9996}"
BF_NETWORK_NAME="${BF_NETWORK_NAME:-ospf-test}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-ospf-snapshot}"
FRR_EXPORT_MODE="${FRR_EXPORT_MODE:-area0-to-batfish}"

FRR_ROUTE_BASELINE="$OUT_DIR/frr_route_baseline.txt"
FRR_ROUTE_EXP="$OUT_DIR/frr_route_exp.txt"
AREA1_BASELINE_CSV="$OUT_DIR/area1_networks_baseline.csv"
AREA1_EXP_CSV="$OUT_DIR/area1_networks_exp.csv"

OWNER_USER="${SUDO_USER:-}"
if [ -n "$OWNER_USER" ]; then
  OWNER_GROUP="$(id -gn "$OWNER_USER")"
else
  OWNER_GROUP=""
fi

restore_owner() {
  if [ -z "$OWNER_USER" ] || [ -z "$OWNER_GROUP" ]; then
    return 0
  fi

  chown "$OWNER_USER:$OWNER_GROUP" \
    "$SCRIPT_LOG" \
    "$AREA1_BASELINE_CSV" \
    "$AREA1_EXP_CSV" \
    "$FRR_ROUTE_BASELINE" \
    "$FRR_ROUTE_EXP" \
    "$AREA1_NETS_FILE" \
    "$NODE4_ROUTES_CSV" \
    "$NODE4_ROUTES_TXT" \
    "$INJECTED_NETS_FILE" \
    "$INJECTED_MAP_FILE" \
    "$PREV_INJECTED_NETS_FILE" \
    "$BF_REINJECT_JSONL" \
    "$OUT_DIR/frr_inter_area_prefixes.txt" 2>/dev/null || true
}

mkdir -p "$OUT_DIR" 2>/dev/null || true
if ! ( : > "$OUT_DIR/.write_test" ) 2>/dev/null; then
  OUT_DIR="/tmp/bf_results_${USER:-user}"
  mkdir -p "$OUT_DIR"
else
  rm -f "$OUT_DIR/.write_test"
fi

FRR_ROUTE_BASELINE="$OUT_DIR/frr_route_baseline.txt"
FRR_ROUTE_EXP="$OUT_DIR/frr_route_exp.txt"
AREA1_BASELINE_CSV="$OUT_DIR/area1_networks_baseline.csv"
AREA1_EXP_CSV="$OUT_DIR/area1_networks_exp.csv"

for f in area1_networks.txt node4_routes_batfish.csv node4_routes_batfish.txt; do
  if [ -e "$OUT_DIR/$f" ] && ! ( : > "$OUT_DIR/$f" ) 2>/dev/null; then
    OUT_DIR="/tmp/bf_results_${USER:-user}"
    mkdir -p "$OUT_DIR"
    break
  fi
done

FRR_ROUTE_BASELINE="$OUT_DIR/frr_route_baseline.txt"
FRR_ROUTE_EXP="$OUT_DIR/frr_route_exp.txt"
AREA1_BASELINE_CSV="$OUT_DIR/area1_networks_baseline.csv"
AREA1_EXP_CSV="$OUT_DIR/area1_networks_exp.csv"

if ! ( : > "$SCRIPT_LOG" ) 2>/dev/null; then
  SCRIPT_LOG="$OUT_DIR/batfish_inject_and_export.log"
  : > "$SCRIPT_LOG"
fi

AREA1_NETS_FILE="$OUT_DIR/area1_networks.txt"
NODE4_ROUTES_CSV="$OUT_DIR/node4_routes_batfish.csv"
NODE4_ROUTES_TXT="$OUT_DIR/node4_routes_batfish.txt"
INJECTED_NETS_FILE="$OUT_DIR/bf_injected_networks.txt"
INJECTED_MAP_FILE="$OUT_DIR/bf_injected_mapping.tsv"
PREV_INJECTED_NETS_FILE="$OUT_DIR/.bf_injected_networks.prev"
BF_REINJECT_JSONL="$BF_SNAPSHOT_DIR/external_ospf_inter_area_routes.jsonl"

trap restore_owner EXIT

log() { echo "$1" | tee -a "$SCRIPT_LOG"; }

# --- 0) FRR Area 0 baseline: full routing tables (before any Area 1 injection in this run) ---
log "0) FRR baseline routes (r1–r3, before Area 1 injection) -> $FRR_ROUTE_BASELINE"
: > "$FRR_ROUTE_BASELINE"
for ctr in r1 r2 r3; do
  if docker inspect "$ctr" >/dev/null 2>&1; then
    {
      echo "========== ${ctr} =========="
      timeout 15 docker exec "$ctr" vtysh -c "show ip route" 2>&1 || echo "(vtysh failed)"
      echo ""
    } >> "$FRR_ROUTE_BASELINE"
  else
    echo "========== ${ctr} ==========" >> "$FRR_ROUTE_BASELINE"
    echo "(container not running)" >> "$FRR_ROUTE_BASELINE"
    echo "" >> "$FRR_ROUTE_BASELINE"
  fi
done

# --- 1) Batfish: compute with no OSPF IA reinjection, export Area 1 baseline + extraction lists ---
log "1) Batfish baseline (no external_ospf reinjection) -> $AREA1_BASELINE_CSV"
if [ -f "$BF_REINJECT_JSONL" ] && [ -s "$BF_REINJECT_JSONL" ]; then
  cp -f "$BF_REINJECT_JSONL" "${BF_REINJECT_JSONL}.bak" 2>/dev/null || true
fi
: > "$BF_REINJECT_JSONL"

export PROJECT_ROOT="$ROOT"
export OUT_DIR BF_SNAPSHOT_DIR BF_HOST BF_PORT BF_NETWORK_NAME SNAPSHOT_NAME AREA1_BASELINE_CSV
python3 - <<'PY' 2>&1 | tee -a "$SCRIPT_LOG"
from pybatfish.client.session import Session
import os
import re
import ipaddress
from pathlib import Path

root = os.environ["PROJECT_ROOT"]
conf_dir = os.environ.get("BF_SNAPSHOT_DIR", f"{root}/conf/fattree2-ospf-bfstrict")
out_dir = os.environ.get("OUT_DIR", f"{root}/results")
baseline_csv = os.environ.get("AREA1_BASELINE_CSV", f"{out_dir}/area1_networks_baseline.csv")
host = os.environ.get("BF_HOST", "127.0.0.1")
port = int(os.environ.get("BF_PORT", "9996"))
network_name = os.environ.get("BF_NETWORK_NAME", "ospf-test")
snapshot_name = os.environ.get("SNAPSHOT_NAME", "ospf-snapshot")

os.makedirs(out_dir, exist_ok=True)
area1_file = f"{out_dir}/area1_networks.txt"
node4_csv = f"{out_dir}/node4_routes_batfish.csv"
node4_txt = f"{out_dir}/node4_routes_batfish.txt"

s = Session(host=host, port=port)
s.set_network(network_name)
s.init_snapshot(conf_dir, name=snapshot_name, overwrite=True)

sess_df = s.q.ospfSessionCompatibility().answer(snapshot_name).frame()
if sess_df.empty:
  raise RuntimeError("No OSPF session compatibility rows. Check node4-6 topology.")

if "Remote_Interface" in sess_df.columns:
  valid = sess_df[sess_df["Remote_Interface"].notna()]
else:
  valid = sess_df
if valid.empty:
  raise RuntimeError("No valid OSPF adjacency candidates.")

routes_df = s.q.routes().answer(snapshot_name).frame()

node_col = None
for c in routes_df.columns:
  if c.lower() == "node":
    node_col = c
    break
if node_col is None:
  raise RuntimeError(f"No Node column: {list(routes_df.columns)}")

def node_id(name: str):
  text = str(name).strip().lower()
  m = re.search(r"(\d+)$", text)
  if not m:
    return None
  try:
    return int(m.group(1))
  except Exception:
    return None

routes_df = routes_df.copy()
routes_df["_node_id"] = routes_df[node_col].apply(node_id)
baseline_df = routes_df[routes_df["_node_id"].isin([4, 5, 6])].copy()
baseline_df.drop(columns=["_node_id"], errors="ignore").to_csv(baseline_csv, index=False)

area1_df = baseline_df.copy()
if "Network" not in area1_df.columns:
  raise RuntimeError(f"No Network column: {list(area1_df.columns)}")

def norm_prefix(v):
  return str(v).strip()

proto_col = None
for c in area1_df.columns:
  if c.lower() in ("protocol", "sourceprotocol"):
    proto_col = c
    break

if proto_col is not None:
  area1_ospf = area1_df[
    area1_df[proto_col].astype(str).str.fullmatch("ospf", case=False, na=False)
  ].copy()
else:
  area1_ospf = area1_df.copy()

node4_df = area1_ospf[area1_ospf["_node_id"] == 4].copy()

def parse_area1_networks(snapshot_dir: str):
  allowed = set()
  for cfg_path in Path(snapshot_dir, "configs").glob("node*.cfg"):
    for raw in cfg_path.read_text(encoding="utf-8").splitlines():
      line = raw.strip()
      if not line or line.startswith("!"):
        continue
      if not re.fullmatch(r"network\s+\S+\s+\S+\s+area\s+1", line):
        continue
      parts = line.split()
      wildcard = ipaddress.IPv4Address(parts[2])
      netmask = ipaddress.IPv4Address(int(ipaddress.IPv4Address("255.255.255.255")) ^ int(wildcard))
      allowed.add(str(ipaddress.ip_network(f"{parts[1]}/{netmask}", strict=False)))
  return allowed

allowed_area1_networks = parse_area1_networks(conf_dir)

nets = sorted(
  {
    norm_prefix(v)
    for v in area1_ospf["Network"].dropna().tolist()
    if (
      str(v).strip()
      and not str(v).strip().endswith("/32")
      and str(v).strip() in allowed_area1_networks
    )
  }
)
with open(area1_file, "w", encoding="utf-8") as f:
  for n in nets:
    f.write(n + "\n")

node4_df.to_csv(node4_csv, index=False)
with open(node4_txt, "w", encoding="utf-8") as f:
  f.write(node4_df.to_string(index=False))

print(f"Wrote baseline: {baseline_csv}")
print(f"Area1 OSPF networks for injection: {len(nets)} -> {area1_file}")
PY

NODE1_CONF="$CFG_DIR/node_1.conf"
if [ ! -f "$NODE1_CONF" ]; then
  log "ERROR: $NODE1_CONF not found. Aborting."
  exit 1
fi

log "2) Area1 networks for FRR injection"
mapfile -t NETWORKS < <(grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$AREA1_NETS_FILE" | sort -u || true)
if [ -f "$INJECTED_NETS_FILE" ]; then
  cp "$INJECTED_NETS_FILE" "$PREV_INJECTED_NETS_FILE"
else
  : > "$PREV_INJECTED_NETS_FILE"
fi
printf '%s\n' "${NETWORKS[@]}" | tee "$INJECTED_NETS_FILE" | tee -a "$SCRIPT_LOG" >/dev/null

if [ "${#NETWORKS[@]}" -eq 0 ]; then
  log "No networks found to inject. Exiting."
  exit 0
fi

log "3) Clean previous runtime injection on r1 (bfv*/bfns*)"
ctr=r1
PID1=$(docker inspect -f '{{.State.Pid}}' "$ctr")

for n in r1 r2 r3; do
  docker exec "$n" sh -lc 'mkdir -p /etc/frr; [ -f /etc/frr/vtysh.conf ] || printf "service integrated-vtysh-config\n" > /etc/frr/vtysh.conf' 2>/dev/null || true
done

for dev in $(nsenter -t "$PID1" -n ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep '^bfv' 2>/dev/null | sed 's/@.*$//' || true); do
  nsenter -t "$PID1" -n ip link del "$dev" 2>/dev/null || true
done

for dev in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep '^bfp' 2>/dev/null | sed 's/@.*$//' || true); do
  ip link del "$dev" 2>/dev/null || true
done

for ns in $(ip netns list 2>/dev/null | awk '/^bfns[0-9]+/ {print $1}' || true); do
  ip netns del "$ns" 2>/dev/null || true
done

declare -A CLEAN_NETS=()
if [ -f "$INJECTED_NETS_FILE" ]; then
  while IFS= read -r oldn; do
    [[ -n "$oldn" ]] && CLEAN_NETS["$oldn"]=1
  done < "$PREV_INJECTED_NETS_FILE"
fi
for n in "${NETWORKS[@]}"; do
  CLEAN_NETS["$n"]=1
done

mapfile -t OLD_NETS < <(docker exec "$ctr" vtysh -c "show running-config" 2>/dev/null | awk '/^ network [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+ area 1$/ {print $2}' | sort -u)
for old in "${OLD_NETS[@]}"; do
  [ -n "$old" ] || continue
  [ -n "${CLEAN_NETS[$old]:-}" ] || continue
  timeout 10 docker exec "$ctr" vtysh -c "conf t" -c "router ospf" -c "no network ${old} area 1" -c "end" 2>/dev/null || true
done

log "4) Create veth+netns on r1 and inject OSPF Area 1 networks"
: > "$INJECTED_MAP_FILE"
echo -e "prefix\tr1_if\tr1_ip\tns_name\tns_if\tns_ip" >> "$INJECTED_MAP_FILE"

nsenter -t "$PID1" -n sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

calc_ips() {
  python3 - "$1" <<'PY'
import ipaddress
import sys

prefix = sys.argv[1]
net = ipaddress.ip_network(prefix, strict=False)
if net.version != 4:
  print("ERR")
  raise SystemExit(0)
hosts = list(net.hosts())
if len(hosts) < 2:
  print("ERR")
  raise SystemExit(0)
print(f"{hosts[0]} {hosts[1]} {net.prefixlen}")
PY
}

i=0
for net in "${NETWORKS[@]}"; do
  i=$((i+1))
  prefix="$net"
  calc_out=$(calc_ips "$prefix")
  if [ "$calc_out" = "ERR" ] || [ -z "$calc_out" ]; then
    log "Skip $prefix: cannot derive two usable host IPs"
    continue
  fi
  read -r r1_ip ns_ip mask <<<"$calc_out"

  r1_if="bfv${i}"
  host_if="bfp${i}"
  ns_name="bfns${i}"
  ns_if="ns${i}"

  nsenter -t "$PID1" -n ip link del "$r1_if" 2>/dev/null || true
  ip link del "$host_if" 2>/dev/null || true
  ip netns add "$ns_name" 2>/dev/null || true
  ip link add "$host_if" type veth peer name "$r1_if" 2>/dev/null || true
  ip link set "$r1_if" netns "$PID1"
  ip link set "$host_if" netns "$ns_name"

  nsenter -t "$PID1" -n ip link set "$r1_if" up 2>/dev/null || true
  nsenter -t "$PID1" -n ip addr add "${r1_ip}/${mask}" dev "$r1_if" 2>/dev/null || true

  ip netns exec "$ns_name" ip link set lo up 2>/dev/null || true
  ip netns exec "$ns_name" ip link set "$host_if" name "$ns_if" 2>/dev/null || true
  ip netns exec "$ns_name" ip link set "$ns_if" up 2>/dev/null || true
  ip netns exec "$ns_name" ip addr add "${ns_ip}/${mask}" dev "$ns_if" 2>/dev/null || true
  ip netns exec "$ns_name" ip route replace default via "$r1_ip" dev "$ns_if" 2>/dev/null || true

  timeout 10 docker exec "$ctr" vtysh -c "conf t" -c "router ospf" -c "network ${prefix} area 1" -c "end" 2>/dev/null || true

  printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$prefix" "$r1_if" "$r1_ip" "$ns_name" "$ns_if" "$ns_ip" >> "$INJECTED_MAP_FILE"

  nsenter -t "$PID1" -n ping -c 1 -W 1 "$ns_ip" >/dev/null 2>&1 || true
done

# --- 5) FRR after injection ---
log "5) FRR routes after Area 1 injection -> $FRR_ROUTE_EXP"
: > "$FRR_ROUTE_EXP"
for ctr in r1 r2 r3; do
  if docker inspect "$ctr" >/dev/null 2>&1; then
    {
      echo "========== ${ctr} =========="
      timeout 15 docker exec "$ctr" vtysh -c "show ip route" 2>&1 || echo "(vtysh failed)"
      echo ""
    } >> "$FRR_ROUTE_EXP"
  else
    echo "========== ${ctr} ==========" >> "$FRR_ROUTE_EXP"
    echo "(container not running)" >> "$FRR_ROUTE_EXP"
    echo "" >> "$FRR_ROUTE_EXP"
  fi
done

log "6) Export FRR prefixes for Batfish reinjection"
tmp_ospf="$(mktemp)"
if [ "$FRR_EXPORT_MODE" = "area0-to-batfish" ]; then
  for n in r1 r2 r3; do
    timeout 10 docker exec "$n" vtysh -c "show ip ospf route" 2>&1 \
      | awk '/^N    / && /area: 0.0.0.0$/ {print $2}' \
      | sed 's/,//' >> "$tmp_ospf" || true
  done
  if command -v rg >/dev/null 2>&1; then
    sort -u "$tmp_ospf" | rg '^10\.0\.' > "$OUT_DIR/frr_inter_area_prefixes.txt" || true
  else
    sort -u "$tmp_ospf" | grep -E '^10\.0\.' > "$OUT_DIR/frr_inter_area_prefixes.txt" || true
  fi
else
  for n in r2 r3; do
    timeout 10 docker exec "$n" vtysh -c "show ip ospf route" 2>&1 \
      | awk '/^N IA /{print $3}' \
      | sed 's/,//' >> "$tmp_ospf" || true
  done
  sort -u "$tmp_ospf" > "${tmp_ospf}.uniq" || true
  if [ -s "$INJECTED_NETS_FILE" ]; then
    grep -Fxf "$INJECTED_NETS_FILE" "${tmp_ospf}.uniq" | sort -u > "$OUT_DIR/frr_inter_area_prefixes.txt" || true
  else
    : > "$OUT_DIR/frr_inter_area_prefixes.txt"
  fi
fi
rm -f "$tmp_ospf" "${tmp_ospf}.uniq"
log "Wrote: $OUT_DIR/frr_inter_area_prefixes.txt"

log "7) Build external_ospf_inter_area_routes.jsonl and Batfish post-reinjection routes -> $AREA1_EXP_CSV"
BF_REINJECT_SOURCE_AREA=0 \
BF_REINJECT_HANDOFF_NETWORK=10.0.4.0/24 \
python3 "$ROOT/scripts/frr_export_to_batfish_jsonl.py" \
  "$OUT_DIR/frr_inter_area_prefixes.txt" \
  "$BF_SNAPSHOT_DIR/configs" \
  "$BF_REINJECT_JSONL" 2>&1 | tee -a "$SCRIPT_LOG"

export PROJECT_ROOT="$ROOT"
export OUT_DIR BF_SNAPSHOT_DIR BF_HOST BF_PORT BF_NETWORK_NAME SNAPSHOT_NAME AREA1_EXP_CSV
python3 - <<'PY' 2>&1 | tee -a "$SCRIPT_LOG"
from pybatfish.client.session import Session
import os

root = os.environ["PROJECT_ROOT"]
conf_dir = os.environ.get("BF_SNAPSHOT_DIR", f"{root}/conf/fattree2-ospf-bfstrict")
out_dir = os.environ.get("OUT_DIR", f"{root}/results")
exp_csv = os.environ.get("AREA1_EXP_CSV", f"{out_dir}/area1_networks_exp.csv")
host = os.environ.get("BF_HOST", "127.0.0.1")
port = int(os.environ.get("BF_PORT", "9996"))
network_name = os.environ.get("BF_NETWORK_NAME", "ospf-test")
snapshot_name = os.environ.get("SNAPSHOT_NAME", "ospf-snapshot")

s = Session(host=host, port=port)
s.set_network(network_name)
s.init_snapshot(conf_dir, name=snapshot_name, overwrite=True)
routes_df = s.q.routes().answer(snapshot_name).frame()

node_col = None
for c in routes_df.columns:
    if c.lower() == "node":
        node_col = c
        break
if node_col is None:
    raise RuntimeError(f"No Node column: {list(routes_df.columns)}")

def node_id(name: str):
  import re
  text = str(name).strip().lower()
  m = re.search(r"(\d+)$", text)
  return int(m.group(1)) if m else None

routes_df = routes_df.copy()
routes_df["_node_id"] = routes_df[node_col].apply(node_id)
exp_df = routes_df[routes_df["_node_id"].isin([4, 5, 6])].copy()
exp_df.drop(columns=["_node_id"], errors="ignore").to_csv(exp_csv, index=False)
print(f"Wrote reinjection snapshot routes: {exp_csv}")
PY

log "Done. Summary:"
log "  $FRR_ROUTE_BASELINE"
log "  $FRR_ROUTE_EXP"
log "  $AREA1_BASELINE_CSV"
log "  $AREA1_EXP_CSV"
log "Log: $SCRIPT_LOG"
