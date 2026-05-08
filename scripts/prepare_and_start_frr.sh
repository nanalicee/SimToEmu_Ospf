#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONF_DIR=$ROOT/conf/fattree2-ospf
CFG_DIR=$CONF_DIR/configs
IMAGE=${FRR_IMAGE:-frrouting/frr:latest}
mkdir -p "$CFG_DIR"

# topology.json
cat > "$CONF_DIR/topology.json" <<'JSON'
{
  "routers": [
    {"idx":1,"area":0,"neighbors":[{"peeridx":2,"self_ip":"10.0.1.1","selfip_prefixlen":24,"neighbor_ip":"10.0.1.2","peerip_prefixlen":24,"ifname":"eth1to2","peerifname":"eth2to1"},{"peeridx":3,"self_ip":"10.0.3.1","selfip_prefixlen":24,"neighbor_ip":"10.0.3.3","peerip_prefixlen":24,"ifname":"eth1to3","peerifname":"eth3to1"}]},
    {"idx":2,"area":0,"neighbors":[{"peeridx":1,"self_ip":"10.0.1.2","selfip_prefixlen":24,"neighbor_ip":"10.0.1.1","peerip_prefixlen":24,"ifname":"eth2to1","peerifname":"eth1to2"},{"peeridx":3,"self_ip":"10.0.2.2","selfip_prefixlen":24,"neighbor_ip":"10.0.2.3","peerip_prefixlen":24,"ifname":"eth2to3","peerifname":"eth3to2"}]},
    {"idx":3,"area":0,"neighbors":[{"peeridx":1,"self_ip":"10.0.3.3","selfip_prefixlen":24,"neighbor_ip":"10.0.3.1","peerip_prefixlen":24,"ifname":"eth3to1","peerifname":"eth1to3"},{"peeridx":2,"self_ip":"10.0.2.3","selfip_prefixlen":24,"neighbor_ip":"10.0.2.2","peerip_prefixlen":24,"ifname":"eth3to2","peerifname":"eth2to3"}]},
    {"idx":4,"area":1,"networks":["10.1.1.0"]},
    {"idx":5,"area":1,"networks":["10.1.2.0"]},
    {"idx":6,"area":1,"networks":["10.1.3.0"]}
  ]
}
JSON

# FRR configs for r1..r3
cat > "$CFG_DIR/node_1.conf" <<'R1'
!
hostname r1
service integrated-vtysh-config
!
interface eth1to2
 ip address 10.0.1.1/24
 ip ospf network point-to-point
!
interface eth1to3
 ip address 10.0.3.1/24
 ip ospf network point-to-point
!
router ospf
 ospf router-id 1.1.1.1
 network 10.0.1.0/24 area 0
 network 10.0.3.0/24 area 0
!
R1

cat > "$CFG_DIR/node_2.conf" <<'R2'
!
hostname r2
service integrated-vtysh-config
!
interface eth2to1
 ip address 10.0.1.2/24
 ip ospf network point-to-point
!
interface eth2to3
 ip address 10.0.2.2/24
 ip ospf network point-to-point
!
router ospf
 ospf router-id 2.2.2.2
 network 10.0.1.0/24 area 0
 network 10.0.2.0/24 area 0
!
R2

cat > "$CFG_DIR/node_3.conf" <<'R3'
!
hostname r3
service integrated-vtysh-config
!
interface eth3to2
 ip address 10.0.2.3/24
 ip ospf network point-to-point
!
interface eth3to1
 ip address 10.0.3.3/24
 ip ospf network point-to-point
!
router ospf
 ospf router-id 3.3.3.3
 network 10.0.2.0/24 area 0
 network 10.0.3.0/24 area 0
!
R3

# daemons
cat > "$CFG_DIR/daemons" <<'D'
zebra=yes
ospfd=yes
bgpd=no
ospf6d=no
ripd=no
vtysh_enable=yes
D

# Optional: create Cisco-style cfgs for node4-6 (batfish side)
cat > "$CFG_DIR/cisco_node_4.cfg" <<'C4'
hostname node4
interface Loopback0
 ip address 10.1.1.1 255.255.255.0
router ospf 1
 network 10.1.1.0 0.0.0.255 area 1
C4
cat > "$CFG_DIR/cisco_node_5.cfg" <<'C5'
hostname node5
interface Loopback0
 ip address 10.1.2.1 255.255.255.0
router ospf 1
 network 10.1.2.0 0.0.0.255 area 1
C5
cat > "$CFG_DIR/cisco_node_6.cfg" <<'C6'
hostname node6
interface Loopback0
 ip address 10.1.3.1 255.255.255.0
router ospf 1
 network 10.1.3.0 0.0.0.255 area 1
C6

echo "Created files under $CONF_DIR"

# Start containers r1..r3
docker rm -f r1 r2 r3 2>/dev/null || true

docker run -d --name r1 --privileged --network none \
  -v "$CFG_DIR/node_1.conf":/etc/frr/frr.conf:ro \
  -v "$CFG_DIR/daemons":/etc/frr/daemons:ro \
  "$IMAGE" /bin/bash -c "/usr/lib/frr/frrinit.sh start || true; tail -f /dev/null"

docker run -d --name r2 --privileged --network none \
  -v "$CFG_DIR/node_2.conf":/etc/frr/frr.conf:ro \
  -v "$CFG_DIR/daemons":/etc/frr/daemons:ro \
  "$IMAGE" /bin/bash -c "/usr/lib/frr/frrinit.sh start || true; tail -f /dev/null"

docker run -d --name r3 --privileged --network none \
  -v "$CFG_DIR/node_3.conf":/etc/frr/frr.conf:ro \
  -v "$CFG_DIR/daemons":/etc/frr/daemons:ro \
  "$IMAGE" /bin/bash -c "/usr/lib/frr/frrinit.sh start || true; tail -f /dev/null"

sleep 2

PID1=$(docker inspect -f '{{.State.Pid}}' r1)
PID2=$(docker inspect -f '{{.State.Pid}}' r2)
PID3=$(docker inspect -f '{{.State.Pid}}' r3)

# cleanup any leftover names
ip link delete veth1-2 2>/dev/null || true
ip link delete veth2-1 2>/dev/null || true
ip link delete veth2-3 2>/dev/null || true
ip link delete veth3-2 2>/dev/null || true
ip link delete veth1-3 2>/dev/null || true
ip link delete veth3-1 2>/dev/null || true

ip link add veth1-2 type veth peer name veth2-1
ip link add veth2-3 type veth peer name veth3-2
ip link add veth1-3 type veth peer name veth3-1

ip link set veth1-2 netns $PID1
ip link set veth2-1 netns $PID2

ip link set veth2-3 netns $PID2
ip link set veth3-2 netns $PID3

ip link set veth1-3 netns $PID1
ip link set veth3-1 netns $PID3

# rename and configure inside containers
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

# start FRR inside containers
docker exec r1 /usr/lib/frr/frrinit.sh start || true
docker exec r2 /usr/lib/frr/frrinit.sh start || true
docker exec r3 /usr/lib/frr/frrinit.sh start || true

sleep 3

echo '--- OSPF neighbors r1 ---'
docker exec r1 vtysh -c 'show ip ospf neighbor' || true
echo '--- OSPF neighbors r2 ---'
docker exec r2 vtysh -c 'show ip ospf neighbor' || true
echo '--- OSPF neighbors r3 ---'
docker exec r3 vtysh -c 'show ip ospf neighbor' || true

echo '--- Ping tests ---'
docker exec r1 ping -c 3 10.0.1.2 || true
docker exec r1 ping -c 3 10.0.2.2 || true
docker exec r2 ping -c 3 10.0.3.3 || true

echo 'Done.'
