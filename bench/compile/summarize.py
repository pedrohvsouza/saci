#!/usr/bin/env python3
"""Summarize Crystal --stats logs and nm function symbols for bench/compile."""
import argparse
import collections
import json
import re
import subprocess

STATS_ORDER = [
    "Parse",
    "Semantic (top level)",
    "Semantic (new)",
    "Semantic (type declarations)",
    "Semantic (abstract def check)",
    "Semantic (restrictions augmenter)",
    "Semantic (ivars initializers)",
    "Semantic (cvars initializers)",
    "Semantic (main)",
    "Semantic (cleanup)",
    "Semantic (recursive struct check)",
    "Codegen (crystal)",
    "Codegen (bc+obj)",
    "Codegen (llvm)",
    "Codegen (linking)",
]


def parse_stats(path):
    """Parse `crystal build --stats` lines into {phase: seconds}."""
    text = open(path, errors="replace").read()
    rows = {}
    for raw_line in re.split(r"[\r\n]+", text):
        line = raw_line.strip()
        if not line:
            continue
        # Progress lines repeat the phase name ("Parse: Parse: 00:00:..."):
        # keep the last occurrence before the timing.
        m = re.match(r"^(.+?)(?::\s+)(?:(\d+):)?(\d+):(\d+)\.(\d+)\s*\(", line)
        if not m:
            m = re.match(r"^(.+?)(?::\s+)(?:(\d+):)?(\d+):(\d+)\.(\d+)", line)
        if not m:
            continue
        key = m.group(1).strip().rstrip(":").strip()
        # Drop a repeated phase prefix emitted by the progress indicator.
        if ": " in key:
            key = key.split(": ")[-1].strip()
        if m.group(2):
            sec = int(m.group(2)) * 3600 + int(m.group(3)) * 60 + int(m.group(4)) + int(m.group(5).ljust(9, "0")[:9]) / 1e9
        else:
            sec = int(m.group(3)) * 60 + int(m.group(4)) + int(m.group(5).ljust(9, "0")[:9]) / 1e9
        rows[key] = sec
    return rows


def symbol_receiver(sym):
    if sym.startswith("~"):
        return "~proc" if "proc" in sym else "~"
    if "#" in sym:
        recv = sym[1:] if sym.startswith("*") else sym
        recv = recv.split("#", 1)[0]
        return recv.split("@", 1)[0]
    if sym.startswith("*"):
        body = sym[1:]
        # Class method: *Type::method<...>:ret or *Saci::Module.method<...>
        i = body.find("<")
        if i > 0:
            body = body[:i]
        if "." in body:
            body = body.rsplit(".", 1)[0]
        if "::" in body:
            parts = body.split("::")
            last = parts[-1]
            if (last[:1].islower() or last[:1] in "_!?=") and len(parts) > 1:
                parts = parts[:-1]
            body = "::".join(parts)
            return body
        return "<top>"
    return "<data>"


def base_type(receiver):
    r = receiver.strip().lstrip("*")
    if not r:
        return "?"
    if r in ("<data>", "~proc", "~", "<top>"):
        return r
    cut = len(r)
    for i, ch in enumerate(r):
        if ch in "(<":
            cut = i
            break
    r = r[:cut]
    if r.startswith("Saci::"):
        parts = r.split("::")
        return "::".join(parts[:3])
    if r.startswith("::"):
        r = r[2:]
    if r in ("<data>", "~proc", "~", "?"):
        return r
    return r.split("::")[0]


def count_functions(binary):
    out = subprocess.check_output(["nm", "--defined-only", binary], text=True, errors="replace")
    symbols = []
    for line in out.splitlines():
        m = re.match(r"^\s*\S*\s+\S\s+(.*)$", line)
        if m:
            sym = m.group(1).strip()
            if sym:
                symbols.append(sym)
    return symbols


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", default="")
    ap.add_argument("--binary")
    ap.add_argument("--stats")
    ap.add_argument("--cold-stats")
    ap.add_argument("--wall", type=float)
    ap.add_argument("--cold-wall", type=float)
    ap.add_argument("--top", type=int, default=25)
    ap.add_argument("--json")
    args = ap.parse_args()

    result = {"label": args.label}
    if args.stats:
        result["warm"] = parse_stats(args.stats)
    if args.cold_stats:
        result["cold"] = parse_stats(args.cold_stats)
    if args.wall is not None:
        result["wall"] = args.wall
    if args.cold_wall is not None:
        result["cold_wall"] = args.cold_wall
    if args.binary:
        symbols = count_functions(args.binary)
        by_module = collections.Counter()
        by_type = collections.Counter()
        distinct_types = collections.defaultdict(set)
        for sym in symbols:
            for mod in set(re.findall(r"\bSaci::([A-Z][A-Za-z0-9_]*)", sym)):
                by_module[mod] += 1
            recv = symbol_receiver(sym)
            bt = base_type(recv)
            by_type[bt] += 1
            distinct_types[bt].add(recv)
        result["functions"] = len(symbols)
        result["by_module"] = dict(by_module.most_common())
        result["by_type"] = dict(by_type.most_common())
        result["distinct_types"] = {k: len(v) for k, v in distinct_types.items()}
        result["value_union"] = {
            "symbols_mentioning": sum(
                1 for sym in symbols
                if "Saci::Record::CustomValue+" in sym
                or "Saci::Record::TypedValue(" in sym
                or "Array(Float64) | Array(Int32) | Array(Int64) | Array(String) | BigDecimal" in sym
            ),
            "custom_value_symbols": sum(1 for sym in symbols if "Saci::Record::CustomValue+" in sym),
            "typed_value_symbols": sum(1 for sym in symbols if "Saci::Record::TypedValue(" in sym),
        }

    if args.json:
        with open(args.json, "w") as f:
            json.dump(result, f, indent=2, sort_keys=True)

    if args.label:
        print(f"== {args.label} ==")
    if "cold_wall" in result or "wall" in result:
        print(f"wall\tcold={result.get('cold_wall', float('nan')):.3f}s\twarm={result.get('wall', float('nan')):.3f}s")
    warm = result.get("warm") or {}
    cold = result.get("cold") or {}
    ordered = [k for k in STATS_ORDER if k in warm or k in cold]
    ordered += sorted(k for k in warm if k not in ordered)
    for phase in ordered:
        sec = warm.get(phase)
        c = cold.get(phase)
        if c is not None and sec is not None:
            print(f"{phase}\tcold={c:.3f}s\twarm={sec:.3f}s")
        elif sec is not None:
            print(f"{phase}\twarm={sec:.3f}s")
        elif c is not None:
            print(f"{phase}\tcold={c:.3f}s")
    if "functions" in result:
        print(f"total_functions\t{result['functions']}")
        print("-- Saci modules --")
        for k, v in result["by_module"].items():
            print(f"Saci::{k}\t{v}")
        print("-- base types --")
        for k, v in list(result["by_type"].items())[: args.top]:
            n = result["distinct_types"].get(k, 0)
            print(f"{k}\t{v}\tinstantiations={n}")


if __name__ == "__main__":
    main()
