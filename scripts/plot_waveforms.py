#!/usr/bin/env python3
"""Render the sampler scenarios from build/*.csv into design-style SVGs.

The test bench streams one CSV row per clock (all 4 lanes), so the plots are
drawn straight from the simulated data - no re-derivation.
"""
import csv
import os
import sys
from collections import defaultdict

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.ticker import MaxNLocator

BUILD = "build"
OUT = "docs/waveforms"

# palette: one neutral grid, one accent per semantic role
INK = "#1f2933"
MUTED = "#9aa5b1"
GRID = "#e4e7eb"
PETROL = "#0b6e6e"      # delivered samples
AMBER = "#d97706"       # input data
SLATE = "#52606d"       # control
RED = "#b91c1c"         # violations / markers

# scenario captions and legend hints
SCENARIOS = [
    ("s1_rate1", "s1_rate1.png",
     "Steady multiplier 1: one delivered sample per accepted frame"),
    ("s2_rate2", "s2_rate2.png",
     "Steady multiplier 2: midpoint then target per accepted frame"),
    ("s3_switch_1to2", "s3_switch_1to2.png",
     "Multiplier 1 -> 2 mid-stream; committed chains finish first"),
    ("s4_switch_2to1", "s4_switch_2to1.png",
     "Multiplier 2 -> 1 mid-stream"),
    ("s5_invalid", "s5_invalid.png",
     "Invalid multiplier field: sampler keeps the previous rhythm"),
    ("s6_backpressure", "s6_backpressure.png",
     "Boundary backpressure: in_ready falls at the in-flight cap"),
]


def load(name):
    path = os.path.join(BUILD, name + ".csv")
    rows = []
    with open(path, newline="") as fh:
        for row in csv.DictReader(fh):
            rows.append({k: (int(v) if v.isdigit() else 0) for k, v in row.items()})
    return rows


def thin(rows, width):
    """Return rows only where at least one plotted signal changed."""
    keep = []
    prev = None
    for r in rows:
        sig = tuple(r[k] for k in width)
        if sig != prev:
            keep.append(r)
            prev = sig
    return keep


def draw(name, fname, caption):
    rows = load(name)
    if not rows:
        raise SystemExit(f"empty csv for {name}")
    # keep every row: the CSV is now complete from cycle 1 (rst_n is logged)

    # trim the reset / settle prefix: keep a few clocks of context before
    # the first frame or sample, the scenario itself is what matters
    first = None
    for i, r in enumerate(rows):
        if r["in_valid0"] or r["out_valid0"]:
            first = i
            break
    if first is not None and first > 1:
        rows = rows[max(0, first - 2):]

    # collapse to the clocks where something moved
    keys = ["sel", "in_valid0", "in_ready0", "out_valid0", "out_ready",
            "out_last0", "din0", "eff", "busy0"]
    rows = thin(rows, keys)
    # guard: drop the final sample if it did not change anything
    if len(rows) > 3 and rows[-1] == rows[-2]:
        rows = rows[:-1]

    cyc = [r["cycle"] for r in rows]
    n = len(rows)
    fig_h = 5.6
    fig, axes = plt.subplots(5, 1, figsize=(12, fig_h), sharex=True,
                             gridspec_kw={"hspace": 0.22})

    def step(ax, ys, color, label, fill=None, valid=None):
        if valid is not None:
            ys = [y if v else float("nan") for y, v in zip(ys, valid)]
        ax.step(cyc, ys, where="post", color=color, linewidth=1.6, label=label)
        if fill:
            ax.fill_between(cyc, 0, [0 if str(y) == "nan" else y for y in ys],
                            step="post", color=color, alpha=0.10)
        vals = [y for y in ys if str(y) != "nan"]
        hi = max(vals) if vals else 1
        ax.set_ylim(-0.25, max(1.25, hi + 0.25) if hi <= 2 else hi * 1.12)
        if hi <= 2:
            ax.set_yticks(sorted({int(v) for v in vals}))
        ax.set_ylabel(label, color=SLATE, fontsize=9)
        ax.tick_params(axis="both", labelsize=8, colors=SLATE)

    # 1) rate selection + committed multiplier
    ax = axes[0]
    step(ax, [r["sel"] for r in rows], SLATE, "sel_rate")
    ax.plot(cyc, [r["eff"] for r in rows], color=PETROL, linewidth=2.2,
            drawstyle="steps-post", label="rate_eff (committed)")
    ax.set_yticks([1, 2])
    ax.set_ylabel("rate", color=SLATE, fontsize=9)

    # 2) input handshake
    ax = axes[1]
    step(ax, [r["in_valid0"] for r in rows], AMBER, "in_valid[0]", fill=True)
    step(ax, [r["in_ready0"] for r in rows], SLATE, "in_ready[0]")

    # 3) output handshake
    ax = axes[2]
    step(ax, [r["out_valid0"] for r in rows], PETROL, "out_valid[0]", fill=True)
    step(ax, [r["out_ready"] for r in rows], MUTED, "out_ready")
    valid0 = [r["out_valid0"] for r in rows]

    # 4) lane 0 samples + geometric tail marker
    ax = axes[3]
    ax.step(cyc, [r["dout0"] if v else float("nan") for r, v in zip(rows, valid0)],
            where="post", color=PETROL, linewidth=1.8, label="out_data[0]")
    tail_x = [r["cycle"] for r in rows if r["out_last0"]]
    tail_y = [r["dout0"] for r in rows if r["out_last0"]]
    if tail_x:
        ax.plot(tail_x, tail_y, linestyle="none", marker="v", color=RED,
                markersize=5, label="out_last[0]")
    ax.set_ylabel("lane 0", color=SLATE, fontsize=9)
    ax.tick_params(labelsize=8, colors=SLATE)
    ylo = min((r["dout0"] for r in rows if r["out_valid0"]), default=0)
    yhi = max((r["dout0"] for r in rows if r["out_valid0"]), default=1)
    pad = max(4, (yhi - ylo) // 10)
    ax.set_ylim(ylo - pad, yhi + pad)

    # 5) lanes 2..3 for antiphase visibility
    ax = axes[4]
    for idx, (col, colr) in enumerate([("dout1", PETROL), ("dout2", AMBER), ("dout3", SLATE)]):
        vals = [r[col] if r["out_valid0"] else float("nan") for r in rows]
        ln_, = ax.step(cyc, vals, where="post", color=colr,
                       linewidth=1.2, label=f"lane {idx+1}")
        ln_.set_alpha(0.85 if idx == 0 else 0.55)
    ax.set_ylabel("lanes 1-3", color=SLATE, fontsize=9)
    ax.tick_params(labelsize=8, colors=SLATE)
    ax.set_xlabel("clock cycle", color=SLATE, fontsize=9)

    for ax in axes:
        ax.set_facecolor("white")
        ax.grid(True, color=GRID, linewidth=0.6, which="both")
        for side in ("top", "right"):
            ax.spines[side].set_visible(False)
        for side in ("left", "bottom"):
            ax.spines[side].set_color(MUTED)
        ax.xaxis.set_major_locator(MaxNLocator(nbins=14, integer=True))

    first_active = next((r["cycle"] for r in rows
                         if r["in_valid0"] or r["out_valid0"]), 0)
    for i in range(1, len(rows)):
        if rows[i]["eff"] != rows[i-1]["eff"] and rows[i]["cycle"] > first_active:
            for ax in axes:
                ax.axvline(rows[i]["cycle"], color=AMBER, linewidth=1.0,
                           linestyle="--", alpha=0.75)
            axes[0].annotate(f"commit {rows[i]['eff']}",
                             xy=(rows[i]["cycle"], 1.02), fontsize=7,
                             color=AMBER, rotation=90, va="bottom", ha="right")
    for i in range(1, len(rows)):
        if rows[i]["sel"] != rows[i-1]["sel"]:
            for ax in axes:
                ax.axvline(rows[i]["cycle"], color=SLATE, linewidth=0.8,
                           linestyle=":", alpha=0.6)

    # shade the windows where a frame is offered while the lane is full:
    # that is the boundary backpressure the sampler imposes on the source
    runs, start = [], None
    for r in rows:
        blocked = bool(r["in_valid0"]) and not bool(r["in_ready0"])
        if blocked and start is None:
            start = r["cycle"]
        elif not blocked and start is not None:
            runs.append((start, r["cycle"]))
            start = None
    if start is not None:
        runs.append((start, rows[-1]["cycle"] + 1))
    for x0, x1 in runs:
        for ax in axes:
            ax.axvspan(x0, x1, color=AMBER, alpha=0.10, linewidth=0)
        axes[1].annotate("held offer\n(in-flight cap)", xy=((x0 + x1) / 2, 0.55),
                         ha="center", va="center", fontsize=7, color=AMBER)
    # one shared legend below the panels: no label can sit on a trace
    handles, labels = [], []
    for ax in axes:
        for h, lb in zip(*ax.get_legend_handles_labels()):
            if lb not in labels:
                handles.append(h)
                labels.append(lb)
    fig.legend(handles, labels, loc="lower center", ncol=5,
               frameon=False, fontsize=8, bbox_to_anchor=(0.5, -0.125))

    fig.suptitle(caption, color=INK, fontsize=11, x=0.01, ha="left", y=0.985)
    fig.patch.set_facecolor("white")
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, fname)
    fig.savefig(path, dpi=160, bbox_inches="tight", facecolor="white",
                pad_inches=0.18)
    plt.close(fig)
    print(f"wrote {path}  ({len(rows)} visible clocks of {n})")


def main():
    for name, fname, caption in SCENARIOS:
        if not os.path.exists(os.path.join(BUILD, name + ".csv")):
            print(f"skip {name}: no csv", file=sys.stderr)
            continue
        draw(name, fname, caption)


if __name__ == "__main__":
    main()
