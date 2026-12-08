// ============================================================================
// rate_frontend.v
// ----------------------------------------------------------------------------
// Two-input multiplier mux, validity filter and checkpointed commit.
//
//   sel_rate  asynchronous channel-wide selection (double-flopped)
//   rate_in0  multiplier field 0, legal values: 1, 2
//   rate_in1  multiplier field 1, legal values: 1, 2
//
// A frame latches the multiplier effective on its own acceptance edge
// (checkpoint).  rate_eff only moves at a checkpoint, so a rate change can
// never truncate an interpolation sequence that was already promised.
//
// If the selected field holds an invalid multiplier (0, 3..7) the request is
// ignored: rate_cp falls back to rate_prev, the last multiplier that was
// ever legal, and the sampler keeps its previous rhythm.
//
// Latch-free: all outputs are functions of registers or primary inputs.
// ============================================================================
`default_nettype none

module rate_frontend (
    input  wire       clk,
    input  wire       rst_n,
    // sel_rate is treated as a slow channel control: it must be held stable
    // for at least three clocks before it can affect a checkpoint (two-flop
    // synchroniser + one committed checkpoint).  A faster toggle than that
    // is a protocol violation of the host, not a sampler state.
    input  wire       sel_rate,
    input  wire [2:0] rate_in0,
    input  wire [2:0] rate_in1,

    input  wire       cp,          // a frame checkpoint happens this clock
    output wire [1:0] rate_cp,     // multiplier for a frame accepted now
    output wire [1:0] rate_eff,    // registered committed multiplier
    output wire       sel_invalid  // selected field is not a legal multiplier
);

// ----------------------------------------------------------------------------
// Selection synchroniser (asynchronous request, two flops)
// ----------------------------------------------------------------------------
reg [1:0] sel_sync_q;              // [0] first flop, [1] stable request
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) sel_sync_q <= 2'b00;
    else        sel_sync_q <= {sel_sync_q[0], sel_rate};
end
wire sel_q = sel_sync_q[1];

// ----------------------------------------------------------------------------
// Two-input rate mux: decode each field, 0 means illegal
// ----------------------------------------------------------------------------
wire [1:0] mul0 = (rate_in0 == 3'd1) ? 2'd1 :
                  (rate_in0 == 3'd2) ? 2'd2 : 2'd0;
wire [1:0] mul1 = (rate_in1 == 3'd1) ? 2'd1 :
                  (rate_in1 == 3'd2) ? 2'd2 : 2'd0;

wire [1:0] sel_val = sel_q ? mul1 : mul0;   // mux output, 0 = illegal
wire       sel_ok  = (sel_val != 2'd0);

reg [1:0] rate_eff_q;
reg [1:0] rate_prev_q;

wire [1:0] prev_valid = (rate_prev_q == 2'd2) ? 2'd2 : 2'd1;

// Multiplexer glitch filter: the selection itself is registered above; a
// frame only samples it through rate_cp at its acceptance edge.
assign rate_cp = sel_ok ? sel_val : prev_valid;

// ----------------------------------------------------------------------------
// Checkpointed commit
// ----------------------------------------------------------------------------
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        rate_eff_q  <= 2'd1;
        rate_prev_q <= 2'd1;
    end else if (cp) begin
        if (sel_ok) begin
            rate_eff_q  <= sel_val;
            rate_prev_q <= sel_val;
        end else begin
            rate_eff_q  <= prev_valid;
            rate_prev_q <= prev_valid;
        end
    end
end

assign rate_eff    = rate_eff_q;
assign sel_invalid = !sel_ok;

endmodule
`default_nettype wire
