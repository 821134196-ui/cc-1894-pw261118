# Timing contract for `antiphase_sampler`

This file is the reference the RTL comments and the test bench are written
against.  `I1..I7` are the invariants checked by the bench; `V1..V7` map them
to simulation/proof evidence.

## Terms

| term | meaning |
|---|---|
| frame | one fresh sample per lane, offered as a whole group |
| acceptance edge / checkpoint | the clock on which `in_valid && in_ready` |
| segment | the set of samples promised by one accepted frame |
| anchor | the last sample a lane actually **delivered** |
| target | the sample of the most recently accepted frame |
| in flight | promised but not yet delivered samples, plus waiting descriptors |
| multiplier | 1 = one sample per frame; 2 = midpoint + target per frame |

## Contract

### I1 -- Exact inventory per segment

Every accepted frame yields exactly `len` samples, where `len` is the
multiplier committed on its acceptance edge (`1 <= len <= 2`).
No sample is dropped, duplicated, or added.

### I2 -- Promises survive a rate change

A frame's `len` is written into its descriptor at acceptance and never
rewritten.  A change of `sel_rate` after that frame's acceptance cannot alter
the segment: the lane emits the full remaining inventory before it can be
refilled with the next multiplier.

### I3 -- Segment head never repeats the previous tail

The chain samples `alpha = j/len`, `j = 1..len`.  `alpha = 0` (the anchor,
i.e. the previous tail) is not in the emitted set.  For `len = 2` the first
sample is the midpoint rounded *away* from the anchor, so even a 1-LSB
difference produces a distinct value.  A value equal to the previous tail is
only possible when the frame data itself did not change (a genuine hold).

### I4 -- Invalid multiplier keeps the previous rhythm

`rate_in0[2:0]` and `rate_in1[2:0]` accept only 1 and 2.  When the selected
value is illegal, the request is dropped and the frame uses `rate_prev`, the
last legal commitment.  `rate_eff` remains at that value and `sel_invalid`
reports the condition.  The sampler never stalls and never emits a segment
of an unknown length.

### I5 -- At most four in-flight samples per lane

`CAP = 4`.  A frame may only be accepted when `(credit - 1) + len <= CAP`
(the worst case, when the frame lands on a clock where a sample also leaves)
and a descriptor slot is free.  The lane keeps two descriptors (head: being
emitted; tail: waiting) of at most two samples each, so `2 + 2 = 4` is the
structural maximum.  `in_ready` falls on both boundaries: slot exhaustion and
credit exhaustion; the source's offer is held, never dropped.

### I6 -- Whole-frame atomicity

All lanes accept, emit and retire the same frame on the same edge.
`in_ready` is group-wide; a partially ready group is never accepted.

### I7 -- Latch-free implementation

No level-sensitive storage anywhere: every sequential element is a
positive-edge flip-flop with asynchronous reset, and every combinational
output is a continuous assignment over registered values or primary inputs.

## Verification map

| invariant | evidence |
|---|---|
| I1 | oracle in `tb` rebuilds each segment from `(anchor, target, len)` and compares every delivered sample; s1/s2 count 1x/2x ratio |
| I2 | s3/s4 switch the selection with chains in flight; the switch marker coincides with the first new-rate sample, and every old-rate promise is still delivered (`scripts/boundary_report.py`) |
| I3 | `tb` fails if a segment head equals the previous delivered sample while the frame data differs; covers every scenario including s7 stress |
| I4 | s5 selects illegal fields: the boundary report shows 0 committed-rate changes |
| I5 | per-lane credit monitor in `tb`; s6 stalls the consumer and forces the boundary |
| I6 | `tb` flags any edge with `|in_valid` but not `&in_ready`; s6 exercises it under backpressure |
| I7 | Yosys `proc; opt; check -assert; select -assert-none t:*DLATCH*` over 8 parameter corners |

## Boundary behaviour summary

| event | where it is visible |
|---|---|
| rate request change | dotted marker in the waveform; `sel_rate` step |
| rate commit | dashed marker + annotation `commit N`; `rate_eff` step |
| final old-rate sample | last teal sample before the dashed marker |
| first new-rate sample | first teal sample at/after the dashed marker |
| backpressure | `in_ready` drops while `in_valid` is high (s6); no frame is lost, the offer is simply held |

## Corner cases

* **First frame per lane after reset** is primed with itself: `len = 1` and
  anchor = target, so there is no synthetic ramp from the reset value.
* **A switch requested while the consumer is also stalled**: acceptance waits
  for both the consumer (credit) and the commit (checkpoint), so the order of
  the wiggles does not affect the inventory.
* **Selection changes back to the old value before a checkpoint**: the
  committed rate simply does not move; no partial segment exists.
* **Invalid field on the *unselected* input**: irrelevant, the mux never
  looks at it.
