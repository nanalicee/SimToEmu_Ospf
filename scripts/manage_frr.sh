#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONF_DIR=$ROOT/conf/fattree2-ospf/configs

create_veths() {
  ip link delete veth1-2 2>/dev/null || true
  ip link delete veth2-1 2>/dev/null || true
  ip link delete veth2-3 2>/dev/null || true
  ip link delete veth3-2 2>/dev/null || true
  ip link delete veth1-3 2>/dev/null || true
  ip link delete veth3-1 2>/dev/null || true

  ip link add veth1-2 type veth peer name veth2-1
  ip link add veth2-3 type veth peer name veth3-2
  ip link add veth1-3 type veth peer name veth3-1

  PID1=$(docker inspect -f {{.State.Pid}} r1)
  PID2=$(docker inspect -f {{.State.Pid}} r2)
  PID3=$(docker inspect -f {{.State.Pid}} r3)

  ip link set veth1-2 netns $PID1
  ip link set veth2-1 netns $PID2

  ip link set veth2-3 netns $PID2
  ip link set veth3-2 netns $PID3

  ip link set veth1-3 netns $PID1
  ip link set veth3-1 netns $PID3

  docker exec r1 ip link set veth1-2 name eth1to2 || true
  docker exec r1 ip addr add 10.0.1.1/24 dev eth1to2 || true
  docker exec r1 ip link set eth1to2 up || true

  docker exec r2 ip link set veth2-1 name eth2to1 || true
  docker exec r2 ip addr add 10.0.1.2/24 dev eth2to1 || true
  docker exec r2 ip link set eth2to1 up || true

  docker exec r2 ip link set veth2-3 name eth2to3 || true
  docker exec r2 ip addr add 10.0.2.2/24 dev eth2to3 || true
  docker exec r2 ip link set eth2to3 up || true

  docker exec r3 ip link set veth3-2 name eth3to2 || true
  docker exec r3 ip addr add 10.0.2.3/24 dev eth3to2 || true
  docker exec r3 ip link set eth3to2 up || true

  docker exec r1 ip link set veth1-3 name eth1to3 || true
  docker exec r1 ip addr add 10.0.3.1/24 dev eth1to3 || true
  docker exec r1 ip link set eth1to3 up || true

  docker exec r3 ip link set veth3-1 name eth3to1 || true
  docker exec r3 ip addr add 10.0.3.3/24 dev eth3to1 || true
  docker exec r3 ip link set eth3to1 up || true
}
case "${1:-}" in
  create-veths) create_veths ;;
  teardown-veths) ip link delete veth1-2 2>/dev/null || true; ip link delete veth2-3 2>/dev/null || true; ip link delete veth1-3 2>/dev/null || true ;;
  *) echo "usage: $0 create-veths|teardown-veths"; exit 1 ;;
esac
