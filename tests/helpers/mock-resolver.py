#!/usr/bin/env python3
"""Decode the actual Binder argument bytes, independent of shell size math."""
import ipaddress
import json
import os
from pathlib import Path
import struct
import sys

a = sys.argv[1:]
state = Path(os.environ["WGKSU_TEST_STATE"])
with (state / "service.log").open("a") as f:
    print("service", " ".join(a), file=f)
version = int(os.environ.get("WGKSU_TEST_RESOLVER_VERSION", "14"))
if a[:3] == ["call", "dnsresolver", "16777215"]:
    print(f"Result: Parcel(00000000 {version:08x}   '........')")
    sys.exit(0)
if a[:3] != ["call", "dnsresolver", "3"]:
    print("Result: Parcel(00000000 )")
    sys.exit(0)
if os.environ.get("WGKSU_TEST_SETCFG_FAIL") == "1":
    print("Result: Parcel(fffffffc ffffffff 00000000)")
    sys.exit(0)

parcel = bytearray()
assert len(a[3:]) % 2 == 0
for typ, value in zip(a[3::2], a[4::2]):
    if typ == "i32":
        parcel += struct.pack("<i", int(value))
    else:
        assert typ == "s16"
        data = value.encode("utf-16le")
        parcel += struct.pack("<i", len(data) // 2) + data + b"\0\0"
        parcel += b"\0" * (-len(parcel) % 4)
pos = 0


def integer():
    global pos
    val = struct.unpack_from("<i", parcel, pos)[0]
    pos += 4
    return val


def string():
    global pos
    size = integer()
    assert size >= 0
    val = parcel[pos:pos + size * 2].decode("utf-16le")
    pos = (pos + size * 2 + 2 + 3) & ~3
    return val


def strings():
    size = integer()
    assert 0 <= size <= 64
    return [string() for _ in range(size)]


assert integer() == 1
assert integer() == len(parcel) - 4
netid = integer()
params = [integer() for _ in range(6)]
servers, domains, tls_name, tls_servers = strings(), strings(), string(), strings()
fingerprints, ca, tls_timeout = strings(), string(), integer()
assert not fingerprints and not ca and tls_timeout == 0
transports, metered, interfaces = [], False, []
if version > 8:
    assert integer() == 0  # null resolverOptions
    transports = [integer() for _ in range(integer())]
    metered = bool(integer())
    assert integer() == 0  # null dohParams
    interfaces = strings()
# Versions up to 8 reject a null resolverOptions: the parcel must end here.
assert pos == len(parcel)
assert not tls_name and not tls_servers
for server in servers:
    ipaddress.ip_address(server)
reject = state / "reject-resolver"
if reject.exists() and reject.read_text().strip() == str(netid):
    print("Result: Parcel(fffffffc ffffffff 00000000)")
    sys.exit(0)
# Like an OEM resolver that keeps only part of the list, without an error.
servers = servers[:int(os.environ.get("WGKSU_TEST_RESOLVER_KEEPS", "64"))]
(state / f"resolver-applied.{netid}.json").write_text(json.dumps({
    "servers": servers, "domains": domains, "tls_name": tls_name, "tls_servers": tls_servers,
    "interfaces": interfaces, "params": params, "transports": transports, "metered": metered,
}))
print("Result: Parcel(00000000 )")
