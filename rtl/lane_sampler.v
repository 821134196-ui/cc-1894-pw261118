// ============================================================================
// lane_sampler.v
// ----------------------------------------------------------------------------
// One lane = one interpolating sample chain.  ANCHOR -> TARGET per frame.
//
//   TARGET : sample of the most recently accepted frame.
//   ANCHOR : sample of the frame accepted just before it (the previous
//            segment's tail).  The first sample of a segment is taken at
//            alpha = 1/LEN, never alpha = 0, so a segment can never begin by
//            re-emitting the previous segment's tail sample.
//
// A frame accepted under multiplier `len` (1 or 2) promises exactly `len`
// samples:
//      len 1 : target
//      len 2 : rounded midpoint (away from the anchor), then target
// The multiplier is captured per frame (descriptor), so a later rate change
// cannot shorten a promise already made.
//
// In-flight accounting
//   `cr` counts promised-but-not-yet-delivered samples of this lane.  A frame
//   is accepted only when (cr - 1) + len <= CAP, the worst case where it lands
//   in the same clock a sample leaves.  Two descriptor slots (head + tail, each
//   promising at most 2 samples) hold the rest, so 2 + 2 = 4 is the structural
//   maximum.  in_ready falls both when the slots fill and when the credit
//   would overflow CAP - the two boundary backpressure cases.
//
// The first frame after reset is primed with itself: it promises one sample
// (its target) whatever the multiplier, to avoid a synthetic ramp from the
// reset value of the anchor register.
// ============================================================================
`default_nettype none

module lane_sampler #(
    parameter integer DW  = 8,
    parameter integer CAP = 4
)(
    input  wire          clk,
    input  wire          rst_n,

    // ---- frame acceptance -------------------------------------------
    input  wire          in_push,    // this lane takes a frame now
    input  wire [1:0]    in_len,     // committed multiplier (1 or 2)
    input  wire [DW-1:0] in_data,    // target sample
    input  wire          in_last,    // geometric tail frame
    output wire          in_ready,

    // ---- delivery ----------------------------------------------------
    input  wire          out_ready,  // consumer takes a sample now
    output wire          out_valid,
    output wire [DW-1:0] out_data,
    output wire          out_last,
    output wire          out_busy,

    // ---- status ------------------------------------------------------
    output wire [2:0]    inflight    // promised-but-undelivered samples
);

// ----------------------------------------------------------------------------
// Head descriptor (entry 0) and tail descriptor (entry 1)
// ----------------------------------------------------------------------------
reg [DW-1:0] h_base,  t_base;    // anchor of the segment
reg [DW-1:0] h_tgt,   t_tgt;     // target of the segment
reg [1:0]    h_len,   t_len;     // promised samples (1 or 2)
reg [1:0]    h_rem,   t_rem;     // still to deliver
reg          h_last,  t_last;    // geometric tail flag

reg [1:0]    cnt_q;              // descriptors occupied (0..2)
reg [2:0]    cr_q;               // credit: promised, undelivered (0..4)
reg          primed_q;           // at least one frame accepted
reg [DW-1:0] last_tgt_q;         // target of the last accepted frame

// ----------------------------------------------------------------------------
// Sizing / readiness
// ----------------------------------------------------------------------------
// Frame cost is in_len (1 or 2).  Two descriptors can be occupied at most.
// The credit test is conservative: it assumes the worst case (no sample leaves
// on this clock), so it can only over-gate, never overflow.
wire [2:0] cr_after = (cr_q != 3'd0) ? cr_q - 3'd1 : 3'd0;  // one delivery may free a credit
wire [2:0] cr_plus_len = cr_after + {1'b0, in_len};         // always non-negative
wire       credit_ok   = (cr_plus_len <= CAP);
wire       slot_ok     = (cnt_q != 2'd2);
assign     in_ready    = credit_ok && slot_ok;

// ----------------------------------------------------------------------------
// Interpolation: rounded midpoint away from the anchor
// ----------------------------------------------------------------------------
// hc = ceil(|tgt - base| / 2), applied with the sign of the difference, so a
// difference of one least-significant bit already moves the midpoint away
// from the anchor.  Only header fields feed the sample, so the sample can be
// presented combinationally and consumed at the consumer's pace.
wire signed [DW:0] diff   = $signed({1'b0, h_tgt}) - $signed({1'b0, h_base});
wire        [DW:0] adiff  = diff[DW] ? (~diff + {{DW{1'b0}}, 1'b1}) : diff;
wire        [DW:0] half   = (adiff + {{DW{1'b0}}, 1'b1}) >> 1;   // ceil(|d|/2)
wire signed [DW:0] step_s = diff[DW] ? -$signed(half) : $signed(half);
wire        [DW-1:0] mid  = h_base + step_s[DW-1:0];

wire use_mid = (h_len == 2'd2) && (h_rem == 2'd2);
wire [DW-1:0] cur_smp = use_mid ? mid : (h_len != 2'd0 ? h_tgt : {DW{1'b0}});

// ----------------------------------------------------------------------------
// Handshake
// ----------------------------------------------------------------------------
assign out_valid = (cnt_q != 2'd0);
wire deliver = out_valid && out_ready;
wire ret     = deliver && (h_rem == 2'd1);      // head retires this clock
wire push    = in_push;                          // top gates with in_ready

wire to_head = push && ((cnt_q == 2'd0) || (ret && cnt_q == 2'd1));
wire to_tail = push && (cnt_q == 2'd1) && !ret;

wire [1:0] new_len = primed_q ? in_len : 2'd1;   // prime rule

assign out_last = out_valid && h_last && (h_rem == 2'd1);
assign out_data = cur_smp;
assign inflight = cr_q;
assign out_busy = (cnt_q != 2'd0);

// ----------------------------------------------------------------------------
// Sequential state
// ----------------------------------------------------------------------------
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        h_base <= {DW{1'b0}};  h_tgt <= {DW{1'b0}};
        t_base <= {DW{1'b0}};  t_tgt <= {DW{1'b0}};
        h_len  <= 2'd0;        t_len <= 2'd0;
        h_rem  <= 2'd0;        t_rem <= 2'd0;
        h_last <= 1'b0;        t_last <= 1'b0;
        cnt_q  <= 2'd0;
        cr_q   <= 3'd0;
        primed_q <= 1'b0;
        last_tgt_q <= {DW{1'b0}};
    end else begin
        // ---- credit -------------------------------------------------
        cr_q <= cr_q + (push ? {1'b0, new_len} : 3'd0)
                       - (deliver ? 3'd1 : 3'd0);

        // ---- descriptor retirement / advance ------------------------
        if (deliver) begin
            if (ret) begin
                if (cnt_q == 2'd2) begin
                    h_base <= t_base;  h_tgt <= t_tgt;
                    h_len  <= t_len;   h_rem <= t_rem;
                    h_last <= t_last;
                end
            end else begin
                h_rem <= h_rem - 2'd1;
            end
        end

        // ---- new frame into the free slot ---------------------------
        if (to_head) begin
            h_base <= primed_q ? last_tgt_q : in_data;  // anchor of segment
            h_tgt  <= in_data;
            h_len  <= new_len;
            h_rem  <= new_len;
            h_last <= in_last;
        end
        if (to_tail) begin
            t_base <= last_tgt_q;
            t_tgt  <= in_data;
            t_len  <= new_len;
            t_rem  <= new_len;
            t_last <= in_last;
        end

        // ---- descriptor count, first-frame flag, tail value ---------
        cnt_q <= cnt_q + (push ? 2'd1 : 2'd0) - (ret ? 2'd1 : 2'd0);
        if (push) begin
            primed_q   <= 1'b1;
            last_tgt_q <= in_data;
        end
    end
end

endmodule
`default_nettype wire
