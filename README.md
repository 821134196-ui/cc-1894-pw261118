# Antiphase sampler with a check-pointed two-input rate mux

RTL for a multi-lane interpolating sampler whose multiplier can be switched
between two calibrated input fields, with a strict delivery contract across
the switch.

```
rtl/rate_frontend.v       two-input rate mux, validity filter, checkpointed commit
rtl/lane_sampler.v        one interpolating anchor/target chain (per lane)
rtl/antiphase_sampler.v   top level: N lanes + one rate front-end
tb/tb_antiphase_sampler.v self-checking bench, 7 scenarios
scripts/plot_waveforms.py traces -> docs/waveforms/*.png
scripts/boundary_report.py switch-boundary verification from the traces
check/syn.ys             Yosys script (optional standalone use)
docs/SPEC.md             timing contract, invariants, verification mapping
```

## Requirements covered

| Requirement (translated) | Where |
|---|---|
| Sampler multiplier switches between two inputs | `rate_frontend.v` mux + `sel_rate` |
| Interpolations already promised before the switch are all delivered | per-frame latched `in_len`, chains never truncated (`lane_sampler.v`) |
| The first sample after a switch must not repeat the previous segment's tail | chain starts at alpha = 1/LEN; anchor = last *delivered* sample |
| After an invalid multiplier, processing continues at the previous rhythm | `rate_prev` fallback in `rate_frontend.v` |
| At most four in-flight samples per lane | credit `cr_q <= CAP` + two descriptor slots (`CAP = 4`) |
| Waveforms for both multipliers and for boundary backpressure | scenarios s1, s2, s6 in `docs/waveforms/` |
| Fully latch-free | only clocked blocks + continuous assigns; Yosys latch proof |

## Data model in one paragraph

Each accepted frame carries one fresh sample per lane.  It becomes a chain
`ANCHOR -> TARGET`, where ANCHOR is the sample the lane actually delivered
last and TARGET is the new frame sample.  A rate-1 frame promises one sample
(TARGET); a rate-2 frame promises two (rounded midpoint, then TARGET).  The
midpoint is rounded *away* from the anchor, so a segment can only begin on
the anchor value if the input data itself did not change.  Because the chain
sample is `alpha = j/LEN` with `j = 1..LEN`, `alpha = 0` (the anchor, i.e. the
previous tail) is structurally unreachable - that is the no-repeat guarantee,
not a numerical accident.

The multiplier is latched per frame from the rate committed on that frame's
acceptance edge.  A later change of `sel_rate` cannot shorten a chain that is
already promised: those samples leave the lane in full before the new
multiplier is committed.  The commit itself only happens at a checkpoint
(an acceptance edge), never asynchronously.

## Interface

```
clk, rst_n
sel_rate                  channel-wide selection (async, double-flopped)
rate_in0/rate_in1[2:0]    multiplier fields; 1 = one sample, 2 = midpoint+target
in_valid/in_last/in_data  whole-frame input (one sample per lane)
in_ready                  group-level, high only if every lane can accept
out_ready                 consumer take (whole frame)
out_valid/out_last/out_data, out_busy
rate_eff[1:0]             committed multiplier (visibility)
```

Frame acceptance is atomic: `in_ready = &lane_ready`, and a frame is taken
only when `|in_valid` and every lane is ready.  The offer must be held until
accepted.

## In-flight bound (CAP = 4)

`lane_sampler` keeps a credit counter of promised-but-undelivered samples and
two descriptor slots (head is being emitted, tail is waiting).

* a frame costs `len` credits (1 or 2) and one slot;
* `in_ready` falls when the worst-case credit `(cr - 1) + len > CAP` **or**
  both descriptor slots are occupied;
* the maximum is 2 samples in the head plus 2 in the tail = 4, so with
  `CAP = 4` the descriptor backpressure and the credit backpressure coincide
  at the same boundary.  When the lane cannot take a frame the source's
  offer is simply held (`in_valid` high, `in_ready` low); no frame is lost.

## Rate switch, step by step (s3, multiplier 1 -> 2)

```
cycle 23      last rate-1 sample delivered, value 48 (the segment tail)
cycle 24      sel_rate changes -> caught by the 2-flop synchroniser
cycle 26      last rate-1 acceptance checkpoint (frame taken, chain promised)
cycle 27      commit moves to rate 2 (dashed marker in the waveform)
cycle 27      first rate-2 sample: midpoint(48, 70) = 59
cycle 28      second rate-2 sample: target 70
```

The last rate-1 sample (48) and the first rate-2 sample (59) are distinct, and
no rate-1 promise is dropped.  See `docs/waveforms/s3_switch_1to2.png`.
`scripts/boundary_report.py` prints this evidence for s3/s4/s5:

```
s3_switch_1to2: 1 committed-rate change
  cycle 27: eff 1 -> 2
    last old-rate sample:  cycle 23, value 48
    first new-rate sample: cycle 27, value 59
    transition: distinct
s4_switch_2to1: 1 committed-rate change
  cycle 27: eff 2 -> 1
    last old-rate sample:  cycle 24, value 58
    first new-rate sample: cycle 27, value 100
    transition: distinct
```

## Invalid multiplier

If the selected field is not 1 or 2, `rate_cp` falls back to `rate_prev` (the
last legal commitment).  The samples keep coming at the previous rhythm; the
registered `rate_eff` stays at the previous value and `sel_invalid` is raised
for visibility.  Scenario s5 switches the selection to an illegal field while
the other field is also illegal: the trace shows a continuous 2x rhythm and
`rate_eff = 2` at the end.

## Latch freedom

There is no `always @(*)` block and no incomplete assignment branch anywhere
in the hierarchy.  Combinational outputs are continuous assignments over
registered values; every clocked block resets all of its state.  Yosys
`proc; opt; check -assert; select -assert-none t:*DLATCH*` passes for
`LANES in {1,2,4,8}`, `DW in {8,16,25}`, `CAP in {2,3,4}`.

## Running

```
make sim        # 7 scenarios, 2112 self-checks, must print PASS
make waves      # docs/waveforms/*.png
make boundary   # rate-switch boundary report
make synth      # Yosys synthesis + latch proof, default config
make check      # everything
```

If `make` is unavailable, the equivalent commands are in the Makefile
(`iverilog -g2012 -o build/tb.out tb/*.v rtl/*.v` then `cd build && vvp tb.out`).

Tool versions used: Icarus Verilog 11.0 (`-g2012`), Yosys 0.23, Python 3.11
with matplotlib.  The RTL is a Verilog-2001 subset (flat ports and flat buses)
so both tools read the same sources regardless of packed-array support.

## Simulation result

```
s1_rate1:        errors 0
s2_rate2:        errors 0
s3_switch_1to2:  errors 0, final rate_eff 2
s4_switch_2to1:  errors 0, final rate_eff 1
s5_invalid:      errors 0, rate_eff 2 (previous rhythm kept)
s6_backpressure: errors 0, 5 clocks refused at the credit window
s7_stress:       errors 0
== RESULT: 2112 checks, 0 errors ==
PASS
```

## Waveforms

| | |
|---|---|
| multiplier 1 | ![](docs/waveforms/s1_rate1.png) |
| multiplier 2 | ![](docs/waveforms/s2_rate2.png) |
| 1 -> 2 switch | ![](docs/waveforms/s3_switch_1to2.png) |
| 2 -> 1 switch | ![](docs/waveforms/s4_switch_2to1.png) |
| invalid multiplier | ![](docs/waveforms/s5_invalid.png) |
| boundary backpressure | ![](docs/waveforms/s6_backpressure.png) |

Every panel is drawn from the same CSV the checker asserts on; the rate
request is the dotted vertical line, the rate commit is the dashed line with
the `commit N` annotation.  `out_last` (red triangle) marks the geometric tail
of the frame sequence.

## Scope notes

* The interpolator is midpoint-based (rate 2 gets one intermediate sample).
  A longer chain would need a fractional accumulator; the interface and
  contract are unchanged, only `lane_sampler`'s descriptor would grow.
* `out_busy` is the lane-level occupancy flag; the per-lane credit is also
  exported as `inflight` for verification.
* The waveforms are drawn from the same CSV the checker asserts on, so the
  plots and the pass/fail result cannot diverge.
