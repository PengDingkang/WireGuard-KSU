#!/usr/bin/env python3
"""Evaluate installed fixture rules against a matrix of DNS packets."""
import ipaddress
from pathlib import Path
import sys

state, mode = Path(sys.argv[1]), sys.argv[2]


def run(family, table, chain, packet):
    path = state / f"ipt{family}.{table}"
    for line in path.read_text().splitlines() if path.exists() else []:
        c, *words = line.split()
        if c != chain:
            continue
        opt = dict(zip(words[::2], words[1::2]))
        if "-i" in opt and opt["-i"] != packet.get("iif"):
            continue
        if "-o" in opt:
            name = opt["-o"]
            # iptables: a trailing + matches every interface with that prefix.
            if not (packet["oif"].startswith(name[:-1]) if name.endswith("+") else packet["oif"] == name):
                continue
        if "-s" in opt and ipaddress.ip_address(packet["src"]) not in ipaddress.ip_network(opt["-s"], strict=False):
            continue
        if "-d" in opt and ipaddress.ip_address(packet["dest"]) not in ipaddress.ip_network(opt["-d"], strict=False):
            continue
        if "-p" in opt and opt["-p"] != packet["proto"]:
            continue
        if "--dport" in opt and int(opt["--dport"]) != packet["port"]:
            continue
        if "--ctstate" in opt and packet.get("conntrack", "NEW") not in opt["--ctstate"].split(","):
            continue
        target = opt["-j"]
        if target == "DNAT":
            packet["dest"] = opt["--to-destination"]
            # The configured resolver has a host route through the tunnel.
            packet["oif"] = "wg0"
            return target
        if target in {"RETURN", "REJECT", "DROP", "ACCEPT", "MASQUERADE", "SNAT"}:
            return target
        verdict = run(family, table, target, packet)
        if verdict != "RETURN":
            return verdict
    return "RETURN"


if mode == "tether-block6":
    peer = "2001:db8:aaaa::5"
    for iface in ("wlan1", "rndis0"):
        for client in ("240e:1::10", "fd00:1::20", "2001:db8:99::30"):
            for uplink in ("wg0", "wlan0", "rmnet1"):
                for proto, port in (("tcp", 443), ("udp", 53), ("ipv6-icmp", 0), ("47", 0)):
                    outgoing = dict(src=client, dest=peer, iif=iface, oif=uplink,
                                    proto=proto, port=port)
                    incoming = dict(outgoing, src=peer, dest=client, iif=uplink, oif=iface)
                    for packet in (outgoing, incoming):
                        for ct in ("NEW", "ESTABLISHED", "RELATED"):
                            assert run(6, "filter", "FORWARD", dict(packet, conntrack=ct)) in {
                                "REJECT", "DROP"}, packet
        for chain in ("INPUT", "OUTPUT"):
            # Only the DNS rules may affect the handset. No global block.
            p = dict(src="fd42::2", dest=peer, iif=iface, oif=iface, proto="tcp", port=443)
            assert run(6, "filter", chain, p) in {"ACCEPT", "RETURN"}, (chain, p)
    p = dict(src=peer, dest="2001:db8::5", iif="wlan2", oif="wlan0", proto="47", port=0)
    assert run(6, "filter", "WGKSU_TETHER_FWD", p) == "RETURN", p
    print("Scoped tether IPv6 block matrix passed")
    sys.exit(0)

if mode == "tether":
    # Real DHCP clients often send DNS to the shared *phone* address, not
    # directly to an internet resolver. PREROUTING (not OUTPUT) must catch it.
    for iface, subnet in (("wlan1", 43), ("rndis0", 42)):
        src, gateway, server = f"192.168.{subnet}.5", f"192.168.{subnet}.1", "10.10.10.1"
        for proto in ("tcp", "udp"):
            p = dict(src=src, dest=gateway, proto=proto, port=53, iif=iface, oif="")
            assert run(4, "nat", "PREROUTING", p) == "DNAT" and p["dest"] == server, p
            assert run(4, "filter", "FORWARD", p) == "ACCEPT", p
        p.update(proto="tcp", port=443)
        assert run(4, "filter", "FORWARD", p) == "ACCEPT", p
        assert run(4, "nat", "POSTROUTING", p) in {"MASQUERADE", "SNAT"}, p
        # A phone interface can own several addresses in the same prefix.
        # Only downstream clients may be masqueraded, not local addresses
        # or a forwarded source from an unrelated subnet.
        unrelated = "192.0.2.15"
        other_phone = "192.168.43.17"
        for exempt in (gateway, str(ipaddress.ip_address(gateway) + 1), other_phone, unrelated):
            packet = dict(p, src=exempt)
            assert run(4, "nat", "POSTROUTING", packet) == "RETURN", packet
        p.update(oif="wlan0")
        assert run(4, "nat", "POSTROUTING", p) == "RETURN", p
        assert run(4, "filter", "FORWARD", p) in {"REJECT", "DROP"}, p
        p.update(iif="wg0", oif=iface, conntrack="ESTABLISHED")
        assert run(4, "filter", "FORWARD", p) == "ACCEPT", p
        p["conntrack"] = "NEW"
        assert run(4, "filter", "FORWARD", p) == "DROP", p
        for other in ("wlan2", "usb0", "wlan0"):
            p.update(iif=other, oif="wg0", port=53, dest=gateway)
            assert run(4, "nat", "PREROUTING", p) == "RETURN", p
            assert run(4, "filter", "FORWARD", p) == "DROP", p
    print("Wi-Fi/USB tether packet matrix passed")
    sys.exit(0)

for family, configured, second, foreign, local in (
    (4, "10.10.10.1", "10.10.10.2", "8.8.8.8", "127.0.0.1"),
    (6, "fd42::1", "fd42::3", "2001:4860:4860::8888", "fe80::1"),
):
    for proto in ("udp", "tcp"):
        for dest in (configured, second, foreign, local):
            for original_oif in ("wg0", "wlan0"):
                p = dict(dest=dest, port=53, proto=proto, oif=original_oif)
                if mode == "nat":
                    run(family, "nat", "OUTPUT", p)
                result = run(family, "filter", "OUTPUT", p)
                expected = "RETURN" if p["dest"] in (configured, second) and p["oif"] == "wg0" else "REJECT"
                assert result == expected, (mode, family, p, result, expected)
        multicast = "224.0.0.251" if family == 4 else "ff02::fb"
        for port, dest, oif, expected in (
            (853, foreign, "wlan0", "REJECT"),
            (853, configured, "wg0", "REJECT"),
            # Name discovery on the LAN is not DNS to a resolver.
            (5353, foreign, "wlan0", "RETURN"),
            (5355, foreign, "wlan0", "RETURN"),
            (53, multicast, "wlan0", "RETURN"),
            # Local DNS proxies and other VPN apps keep working.
            (53, local, "lo", "RETURN"),
            (53, foreign, "tun0", "RETURN"),
            (853, foreign, "tun0", "RETURN"),
        ):
            p = dict(dest=dest, port=port, proto=proto, oif=oif)
            result = run(family, "filter", "OUTPUT", p)
            assert result == expected, (mode, family, p, result, expected)
print(f"DNS packet matrix ({mode}) passed")
