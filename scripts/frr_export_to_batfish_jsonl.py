#!/usr/bin/env python3
import ipaddress
import json
import os
import sys
from pathlib import Path


def parse_cfg(path: Path):
    hostname = None
    interfaces = {}
    ospf_networks = []
    current_iface = None
    in_ospf = False

    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("!"):
            continue
        if line.startswith("hostname "):
            hostname = line.split(None, 1)[1]
            current_iface = None
            in_ospf = False
            continue
        if line.startswith("interface "):
            current_iface = line.split(None, 1)[1]
            interfaces.setdefault(current_iface, [])
            in_ospf = False
            continue
        if line.startswith("router ospf"):
            current_iface = None
            in_ospf = True
            continue
        if current_iface and line.startswith("ip address "):
            _, _, ip_str, mask_str = line.split()
            iface = ipaddress.ip_interface(f"{ip_str}/{mask_str}")
            interfaces[current_iface].append(iface)
            continue
        if in_ospf and line.startswith("network "):
            parts = line.split()
            if len(parts) >= 5 and parts[3] == "area":
                wildcard = ipaddress.IPv4Address(parts[2])
                netmask = ipaddress.IPv4Address(int(ipaddress.IPv4Address("255.255.255.255")) ^ int(wildcard))
                network = ipaddress.ip_network(f"{parts[1]}/{netmask}", strict=False)
                ospf_networks.append((network, int(parts[4])))

    return {"hostname": hostname, "interfaces": interfaces, "ospf_networks": ospf_networks}


def iface_areas(parsed):
    result = []
    for iface_name, addrs in parsed["interfaces"].items():
        for iface in addrs:
            area = None
            for ospf_net, ospf_area in parsed["ospf_networks"]:
                if iface.ip in ospf_net:
                    area = ospf_area
                    break
            result.append(
                {
                    "iface": iface_name,
                    "ip": iface.ip,
                    "network": iface.network,
                    "area": area,
                }
            )
    return result


def prefix_owners(parsed_nodes, prefix):
    owners = []
    for node in parsed_nodes:
        for iface in node["area_ifaces"]:
            if iface["network"] == prefix:
                owners.append(node)
                break
    return owners


def main():
    if len(sys.argv) != 4:
        raise SystemExit(
            "usage: frr_export_to_batfish_jsonl.py <prefixes.txt> <snapshot_config_dir> <output.jsonl>"
        )

    prefixes_file = Path(sys.argv[1])
    config_dir = Path(sys.argv[2])
    output_file = Path(sys.argv[3])

    if not prefixes_file.exists():
        raise SystemExit(f"prefix file not found: {prefixes_file}")
    if not config_dir.is_dir():
        raise SystemExit(f"config dir not found: {config_dir}")

    cfg_paths = sorted(config_dir.glob("node*.cfg"))
    if not cfg_paths:
        raise SystemExit(f"no node configs found under: {config_dir}")

    nodes = []
    for cfg_path in cfg_paths:
        parsed = parse_cfg(cfg_path)
        parsed["path"] = cfg_path
        parsed["area_ifaces"] = [iface for iface in iface_areas(parsed) if iface["area"] is not None]
        nodes.append(parsed)

    node4 = next((node for node in nodes if node["hostname"] == "node4"), None)
    if node4 is None:
        raise SystemExit("node4 config not found in snapshot config dir")

    source_area = int(os.environ.get("BF_REINJECT_SOURCE_AREA", "0"))
    target_node = os.environ.get("BF_REINJECT_TARGET_NODE", "node4")
    target_vrf = os.environ.get("BF_REINJECT_TARGET_VRF", "default")
    metric = int(os.environ.get("BF_REINJECT_METRIC", "30"))

    if node4["hostname"] != target_node:
        target = next((node for node in nodes if node["hostname"] == target_node), None)
        if target is None:
            raise SystemExit(f"target node not found in snapshot config dir: {target_node}")
        node4 = target

    target_area_ifaces = [iface for iface in node4["area_ifaces"] if iface["area"] == source_area]
    if not target_area_ifaces:
        raise SystemExit(f"{target_node} has no area {source_area} OSPF interfaces")

    direct_prefixes = {iface["network"] for iface in target_area_ifaces}
    preferred_handoff = None
    handoff_net_env = os.environ.get("BF_REINJECT_HANDOFF_NETWORK")
    if handoff_net_env:
        handoff_net = ipaddress.ip_network(handoff_net_env, strict=False)
        preferred_handoff = next((iface for iface in target_area_ifaces if iface["network"] == handoff_net), None)
        if preferred_handoff is None:
            raise SystemExit(
                f"{target_node} has no area {source_area} interface in handoff network {handoff_net_env}"
            )

    handoff_iface = preferred_handoff or sorted(
        target_area_ifaces, key=lambda iface: int(iface["network"].network_address)
    )[0]
    next_hop_ip = next(handoff_iface["network"].hosts())

    exported_prefixes = []
    for raw in prefixes_file.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        exported_prefixes.append(ipaddress.ip_network(line, strict=False))

    emitted = []
    skipped = []
    for prefix in exported_prefixes:
        if prefix in direct_prefixes:
            skipped.append((str(prefix), f"{target_node}-direct-area{source_area}"))
            continue

        emitted.append(
            {
                "prefix": str(prefix),
                "targetNode": target_node,
                "targetVrf": target_vrf,
                "area": source_area,
                "metric": metric,
                "nextHopIp": str(next_hop_ip),
                "tag": 0,
            }
        )

    output_file.write_text(
        "".join(json.dumps(entry, sort_keys=False) + "\n" for entry in emitted),
        encoding="utf-8",
    )

    sys.stderr.write(f"derived {len(emitted)} reinjection entries for node4\n")
    for prefix, reason in skipped:
        sys.stderr.write(f"skip {prefix}: {reason}\n")


if __name__ == "__main__":
    main()
