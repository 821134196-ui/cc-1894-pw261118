// ============================================================================
// antiphase_sampler.v
// ----------------------------------------------------------------------------
// Top level: N identical lanes + one checkpointed two-input rate mux.
//
// Whole-frame interface: a frame carries one sample per lane and is offered /
// accepted / delivered as one group.  in_valid/in_data/in_last are group
// buses; in_ready is high only when *every* lane can take a frame, so a
// partially blocked group is never accepted (the handshake is atomic).
//
// Rate discipline (see rate_frontend.v):
//   * sel_rate picks rate_in0 or rate_in1; only multipliers 1 and 2 are legal.
//   * A frame latches the multiplier committed on its own acceptance clock.
//     Promised interpolations are therefore never truncated.
//   * After the selection changes, the new multiplier is only committed when
//     the lanes are drained (no residual chain and no descriptor left).  The
//     first frame of the new segment therefore follows the last DELIVERED
//     sample of the old segment; because it starts at alpha = 1/LEN, it
//     cannot repeat that tail sample.
//   * An invalid multiplier field keeps the previous rhythm: the request is
//     dropped and the sampler continues processing as before.
//
// Per-lane in-flight bound (CAP = 4): at most two descriptor slots each
// promising at most two samples.  in_ready drops both when the slots are
// occupied and when a further promise would exceed the credit cap (boundary
// backpressure).
//
// Latch-free: no level-sensitive always blocks anywhere in the hierarchy.
// ============================================================================
`default_nettype none

module antiphase_sampler #(
    parameter integer LANES  = 4,
    parameter integer DW     = 8,
    parameter integer CAP    = 4
)(
    input  wire                      clk,
    input  wire                      rst_n,

    // ---- rate selection (asynchronous, whole channel) -------------------
    input  wire                      sel_rate,
    input  wire [2:0]                rate_in0,
    input  wire [2:0]                rate_in1,

    // ---- frame input ----------------------------------------------------
    input  wire [LANES-1:0]             in_valid,
    input  wire [LANES-1:0]             in_last,
    input  wire [LANES*DW-1:0]         in_data,
    output wire [LANES-1:0]             in_ready,

    // ---- sample output --------------------------------------------------
    input  wire                         out_ready,
    output wire [LANES-1:0]             out_valid,
    output wire [LANES-1:0]             out_last,
    output wire [LANES*DW-1:0]         out_data,
    output wire [LANES-1:0]             out_busy,

    // ---- visibility -----------------------------------------------------
    output wire [1:0]                   rate_eff,
    output wire                         sel_invalid
);

// ----------------------------------------------------------------------------
// Aggregated readiness / group checkpoint
// ----------------------------------------------------------------------------
wire [LANES-1:0] lane_ready;

wire group_valid = |in_valid;
wire all_ready   = &lane_ready;
wire group_take  = group_valid & all_ready;

assign in_ready = {LANES{all_ready}};

// Committed rate on the current clock.  The checkpoint is the group_take
// edge: all lanes latch the same multiplier (whole-frame contract).
wire [1:0] rate_cp;
wire       cp = group_take;

wire [LANES-1:0] lane_busy;

rate_frontend u_rate (
    .clk         (clk),
    .rst_n       (rst_n),
    .sel_rate    (sel_rate),
    .rate_in0    (rate_in0),
    .rate_in1    (rate_in1),
    .cp          (cp),
    .rate_cp     (rate_cp),
    .rate_eff    (rate_eff),
    .sel_invalid (sel_invalid)
);

// ----------------------------------------------------------------------------
// Lanes
// ----------------------------------------------------------------------------
wire [LANES*3-1:0] lane_inflight;

genvar l;
generate
for (l = 0; l < LANES; l = l + 1) begin : g_lane
    lane_sampler #(.DW(DW), .CAP(CAP)) u_lane (
        .clk       (clk),
        .rst_n     (rst_n),
        .in_push   (cp && in_valid[l]),
        .in_len    (rate_cp),
        .in_data   (in_data[l*DW +: DW]),
        .in_last   (in_last[l]),
        .in_ready  (lane_ready[l]),
        .out_ready (out_ready),
        .out_valid (out_valid[l]),
        .out_data  (out_data[l*DW +: DW]),
        .out_last  (out_last[l]),
        .out_busy  (lane_busy[l]),
        .inflight  (lane_inflight[l*3 +: 3])
    );
end
endgenerate

assign out_busy = lane_busy;

endmodule
`default_nettype wire
