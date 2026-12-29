#!/usr/bin/env python3
"""Render resolver dumps, reflecting successful Binder writes until netd resets."""
import ipaddress
import json
import os
from pathlib import Path
import re
import sys
state = Path(os.environ["WGKSU_TEST_STATE"])
raw = state / "dumpsys.dnsresolver"
source = raw.read_text() if raw.exists() else "NetId: 100\n  No DNS servers defined\n  Interface names: [wlan0]\n"
for block in re.split(r"(?=^NetId:)", source, flags=re.M):
    match = re.match(r"NetId:\s*(\d+)", block)
    if not match:
        continue
    path = state / f"resolver-applied.{match[1]}.json"
    if not path.exists() or (raw.exists() and raw.stat().st_mtime_ns > path.stat().st_mtime_ns):
        print(block, end="")
        continue
    row = json.loads(path.read_text())
    print(f"NetId: {match[1]}")
    if row["servers"]:
        print("  DNS servers:")
        for s in row["servers"]:
            print(f"    {ipaddress.ip_address(s)} <no data>")
    else:
        print("  No DNS servers defined")
    known = re.search(r"Interface names: \[(.*?)\]", block)
    print("  Interface names: [" + (",".join(row["interfaces"]) or (known[1] if known else "")) + "]")
    if row["domains"]:
        print("  search domains: " + ", ".join(row["domains"]))
    p = row["params"]
    print(f"  DNS parameters: sample validity = {p[0]}s, success threshold = {p[1]}%, samples (min, max) = ({p[2]}, {p[3]}), base_timeout = {p[4]}msec, retry count = {p[5]}times")
