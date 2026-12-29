#!/usr/bin/env python3
"""Stateful ip(6)tables[-restore] fixture. Never runs a host firewall command."""
import os
from pathlib import Path
import sys

state = Path(os.environ["WGKSU_TEST_STATE"])
name = Path(sys.argv[0]).name
family = 6 if name.startswith("ip6") else 4
restore = name.endswith("-restore")
args = sys.argv[1:]
if args[:1] == ["-w"]:
    args = args[1:]
    if args and args[0].isdigit():
        args = args[1:]
table = "filter"
if restore:
    assert args == ["--noflush"]
    batch = sys.stdin.read().splitlines()
    table = batch.pop(0)[1:]
    assert batch.pop() == "COMMIT"
elif args[:1] == ["-t"]:
    table, args = args[1], args[2:]
if family == 6 and table == "nat" and os.environ.get("WGKSU_TEST_NO_IP6_NAT") == "1":
    print("ip6tables: Table does not exist", file=sys.stderr)
    sys.exit(1)
rp = state / f"ipt{family}.{table}"
cp = rp.with_suffix(rp.suffix + ".chains")
rules = rp.read_text().splitlines() if rp.exists() else []
chains = cp.read_text().splitlines() if cp.exists() else []
builtin = {"OUTPUT", "POSTROUTING", "INPUT", "PREROUTING", "FORWARD"}


def run(words):
    with (state / "ipt.log").open("a") as log:
        line = f"ipt{family} -t {table} {' '.join(words)}"
        print(line, file=log)
    # Android xtables may omit libxt_addrtype for both address families.
    if "addrtype" in words:
        print("Couldn't load match 'addrtype': No such file or directory", file=sys.stderr)
        sys.exit(2)
    reject = state / "reject-ipt"
    if reject.exists() and reject.read_text().strip() in line:
        sys.exit(1)
    if words[0].startswith(":"):
        chain = words[0][1:]
        if chain not in chains:
            chains.append(chain)
        return
    op, chain, *params = [*words, ""] if len(words) == 1 else words
    if op == "-S":
        if chain and chain not in chains and chain not in builtin:
            sys.exit(1)
        for c in chains:
            if not chain or c == chain:
                print("-N", c)
        for r in rules:
            if not chain or r.startswith(chain + " "):
                print("-A", r)
        return
    if op == "-N":
        if chain in chains:
            sys.exit(1)
        chains.append(chain)
        return
    if chain not in builtin and chain not in chains:
        sys.exit(1)
    position = int(params.pop(0)) if op == "-I" and params and params[0].isdigit() else 1
    rule = " ".join([chain, *params])
    if op == "-C":
        sys.exit(0 if rule in rules else 1)
    if op == "-X":
        if any(r.startswith(chain + " ") or r.endswith(" -j " + chain) for r in rules):
            sys.exit(1)
        chains.remove(chain)
    elif op == "-F":
        rules[:] = [r for r in rules if not r.startswith(chain + " ")]
    elif op == "-I":
        indexes = [i for i, row in enumerate(rules) if row.startswith(chain + " ")]
        if not 1 <= position <= len(indexes) + 1:
            sys.exit(1)
        index = indexes[position-1] if position <= len(indexes) else (indexes[-1] + 1 if indexes else 0)
        rules.insert(index, rule)
    elif op == "-A":
        rules.append(rule)
    elif op == "-D":
        if rule not in rules:
            sys.exit(1)
        rules.remove(rule)
    else:
        raise ValueError(op)


for command in batch if restore else [" ".join(args)]:
    run(command.split())
if restore or args[:1] != ["-S"]:
    for path, values in ((rp, rules), (cp, chains)):
        path.write_text("".join(v + "\n" for v in values))
