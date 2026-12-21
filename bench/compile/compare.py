#!/usr/bin/env python3
"""Compare two bench/compile/summarize.py JSON files."""
import argparse
import json


def load(path):
    with open(path) as f:
        return json.load(f)


def pct(old, new):
    if old in (None, 0):
        return "-"
    return f"{(new - old) * 100.0 / old:+.1f}%"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("before")
    ap.add_argument("after")
    args = ap.parse_args()
    a, b = load(args.before), load(args.after)

    print(f"# {a.get('label', args.before)} -> {b.get('label', args.after)}")
    print("\n## Stats")
    print(f"{'phase':<36} {'before':>10} {'after':>10} {'delta':>9}")
    for key, name in (("cold_wall", "cold wall"), ("wall", "warm wall")):
        if key in a and key in b:
            print(f"{name:<36} {a[key]:>9.3f}s {b[key]:>9.3f}s {pct(a[key], b[key]):>9}")
    cold_a, cold_b = a.get("cold", {}), b.get("cold", {})
    warm_a, warm_b = a.get("warm", {}), b.get("warm", {})
    phases = ["Semantic (main)", "Codegen (crystal)", "Codegen (bc+obj)", "Codegen (linking)"]
    phases += sorted(set(cold_a) | set(cold_b) | set(warm_a) | set(warm_b))
    seen = set()
    for phase in phases:
        if phase in seen:
            continue
        seen.add(phase)
        ca, cb = cold_a.get(phase), cold_b.get(phase)
        wa, wb = warm_a.get(phase), warm_b.get(phase)
        if ca is None and cb is None and wa is None and wb is None:
            continue
        print(f"{phase + ' (cold)':<36} {ca or 0:>9.3f}s {cb or 0:>9.3f}s {pct(ca, cb):>9}")
        print(f"{phase + ' (warm)':<36} {wa or 0:>9.3f}s {wb or 0:>9.3f}s {pct(wa, wb):>9}")

    print("\n## Functions")
    fa, fb = a.get("functions", 0), b.get("functions", 0)
    print(f"total: {fa} -> {fb} ({pct(fa, fb)})")
    ma, mb = a.get("by_module", {}), b.get("by_module", {})
    modules = sorted(set(ma) | set(mb), key=lambda m: mb.get(m, 0) - ma.get(m, 0))
    print(f"\n{'Saci::Module':<24} {'before':>9} {'after':>9} {'delta':>9}")
    for mod in modules:
        x, y = ma.get(mod, 0), mb.get(mod, 0)
        if x or y:
            print(f"{mod:<24} {x:>9} {y:>9} {y - x:>+9}")
    ta, tb = a.get("by_type", {}), b.get("by_type", {})
    types = sorted(set(ta) | set(tb), key=lambda t: tb.get(t, 0) - ta.get(t, 0))
    print(f"\n{'base type':<36} {'before':>9} {'after':>9} {'delta':>9}")
    for t in types[:30]:
        x, y = ta.get(t, 0), tb.get(t, 0)
        if abs(y - x) > 0 or x > 20:
            print(f"{t:<36} {x:>9} {y:>9} {y - x:>+9}")
    for name in ("value_union",):
        if name in a or name in b:
            print(f"\n{name}: {a.get(name)} -> {b.get(name)}")


if __name__ == "__main__":
    main()
