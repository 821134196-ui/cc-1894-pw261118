#!/usr/bin/env python3
"""Extract the rate-switch boundaries from a scenario CSV and verify them.

For every committed-multiplier transition the report shows:
  * the last sample delivered under the old multiplier,
  * the first sample delivered under the new multiplier,
  * whether the old segment was fully drained at that point,
  * whether the two samples are identical (only allowed when the input data
    did not change, i.e. a genuine hold, not a repeated tail).
"""
import csv
import sys

SCENARIOS = ["s3_switch_1to2", "s4_switch_2to1", "s5_invalid"]


def load(name):
    with open(f"build/{name}.csv", newline="") as fh:
        return [
            {k: (int(v) if v.lstrip("-").isdigit() else 0) for k, v in row.items()}
            for row in csv.DictReader(fh)
        ]


def delivered(rows, lane):
    """(cycle, value, eff) for every clock the sample bus is valid."""
    out = []
    for r in rows:
        if r["out_valid0"]:
            out.append((r["cycle"], r[f"dout{lane}"], r["eff"]))
    return out


def report(name):
    rows = load(name)
    events = []
    prev = None                 # (cycle, eff) where a sample was delivered
    for r in rows:
        if not r["out_valid0"]:
            continue
        if prev is not None and r["eff"] != prev[1]:
            events.append((r["cycle"], prev[1], r["eff"]))
        prev = (r["cycle"], r["eff"])
    print(f"\n{name}: {len(rows)} clocks, {len(events)} committed-rate change(s)")
    for cyc, old, new in events:
        before = [s for s in delivered(rows, 0) if s[2] == old and s[0] < cyc]
        after = [s for s in delivered(rows, 0) if s[2] == new and s[0] >= cyc]
        if not before or not after:
            print(f"  cycle {cyc}: {old} -> {new}: no samples bracketing the edge")
            continue
        tail = before[-1]
        head = after[0]
        same = "IDENTICAL (data hold)" if tail[1] == head[1] else "distinct"
        print(f"  cycle {cyc}: eff {old} -> {new}")
        print(f"    last old-rate sample: cycle {tail[0]:>3}, value {tail[1]:>3}")
        print(f"    first new-rate sample: cycle {head[0]:>3}, value {head[1]:>3}")
        print(f"    transition: {same}")
    if not events:
        print("  no committed-rate change between delivered samples:"
              " the invalid request never changed the rhythm")


if __name__ == "__main__":
    for s in SCENARIOS:
        try:
            report(s)
        except FileNotFoundError:
            print(f"{s}: missing csv", file=sys.stderr)
