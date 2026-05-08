#!/usr/bin/env python3
import argparse
import os
import signal
import sys

from scapy.all import IP, ICMP, Raw, conf, send, sniff  # type: ignore


def parse_args():
    p = argparse.ArgumentParser(description="Sniff ICMP echo requests and forge replies")
    p.add_argument("--iface", required=True, help="Interface to sniff/send on")
    p.add_argument(
        "--src-mode",
        choices=["mirror-dst", "fixed"],
        default="mirror-dst",
        help="Reply source IP: mirror request destination or fixed value",
    )
    p.add_argument("--fixed-src-ip", help="Required when --src-mode fixed")
    p.add_argument(
        "--bpf",
        default="icmp and icmp[icmptype]=8",
        help="BPF filter for sniffing",
    )
    p.add_argument("--count", type=int, default=0, help="Stop after N packets (0 = infinite)")
    p.add_argument("--verbose", action="store_true", help="Print per-packet logs")
    return p.parse_args()


def main():
    args = parse_args()

    if args.src_mode == "fixed" and not args.fixed_src_ip:
        print("--fixed-src-ip is required when --src-mode fixed", file=sys.stderr)
        return 2

    conf.verb = 0
    stop_flag = {"value": False}

    def _stop(_sig, _frame):
        stop_flag["value"] = True

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)

    def handler(pkt):
        if IP not in pkt or ICMP not in pkt:
            return
        ip = pkt[IP]
        icmp = pkt[ICMP]
        if icmp.type != 8:
            return

        reply_src = ip.dst if args.src_mode == "mirror-dst" else args.fixed_src_ip
        reply_dst = ip.src
        payload = bytes(pkt[Raw].load) if Raw in pkt else b""

        rep = IP(src=reply_src, dst=reply_dst) / ICMP(type=0, code=0, id=icmp.id, seq=icmp.seq)
        if payload:
            rep = rep / Raw(payload)

        send(rep, iface=args.iface, verbose=False)

        if args.verbose:
            print(
                f"reply sent iface={args.iface} src={reply_src} dst={reply_dst} id={icmp.id} seq={icmp.seq}",
                flush=True,
            )

    if args.verbose:
        print(f"scapy responder start iface={args.iface} bpf={args.bpf} pid={os.getpid()}", flush=True)

    sniff(iface=args.iface, filter=args.bpf, prn=handler, count=args.count if args.count > 0 else 0,
          stop_filter=lambda _p: stop_flag["value"])

    if args.verbose:
        print("scapy responder stopped", flush=True)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
