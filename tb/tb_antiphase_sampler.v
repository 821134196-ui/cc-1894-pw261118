 // ============================================================================
// tb_antiphase_sampler.v -- self-checking test bench for antiphase_sampler
//
// Scenarios (each writes build/<name>.csv for the waveform report)
//   s1_rate1        steady multiplier 1
//   s2_rate2        steady multiplier 2
//   s3_switch_1to2  switch 1 -> 2 while chains are in flight
//   s4_switch_2to1  switch 2 -> 1
//   s5_invalid      invalid multiplier field: previous rhythm must continue
//   s6_backpressure boundary backpressure / in-flight cap (CAP = 4)
//
// Oracle (independent of DUT internals)
//   Per lane the bench keeps a FIFO of promised segments (anchor, target,
//   len, rem).  Every accepted frame promises exactly `len` samples, with
//   len = the multiplier committed on that acceptance edge.  Segment slots:
//        len 1 : target
//        len 2 : slot 0 = rounded midpoint away from the anchor, slot 1 = target
//   The first frame of a lane after reset is primed with len 1 and anchors
//   on itself (mirrors the RTL rule that avoids a ramp from the reset value).
//
// Checks
//   * sample values and per-segment counts match the oracle exactly
//   * a segment's first sample never repeats the previous delivered sample
//     when the data actually changed
//   * promised (undelivered) samples per lane never exceed CAP
//   * frame acceptance is atomic (all lanes together, whole frame)
//   * after an invalid multiplier the rhythm is the same as before
//   * at end of scenario every promise was delivered and no extra output
//
// Stimulus is driven on negedge so the posedge handshake is unambiguous.
// ============================================================================
`timescale 1ns/1ps
`default_nettype none

module tb_antiphase_sampler;

localparam integer LANES = 4;
localparam integer DW    = 8;
localparam integer CAP   = 4;
localparam integer QD    = 256;

reg clk = 1'b0;
reg rst_n = 1'b0;
always #5 clk = ~clk;

reg                 sel_rate;
reg  [2:0]          rate_in0, rate_in1;
reg  [LANES-1:0]    in_valid, in_last;
reg  [LANES*DW-1:0] in_data;
wire [LANES-1:0]    in_ready;
reg                 out_ready;
wire [LANES-1:0]    out_valid, out_last, out_busy;
wire [LANES*DW-1:0] out_data;
wire [1:0]          rate_eff;
wire                sel_invalid;

antiphase_sampler #(.LANES(LANES), .DW(DW), .CAP(CAP)) dut (
    .clk(clk), .rst_n(rst_n),
    .sel_rate(sel_rate), .rate_in0(rate_in0), .rate_in1(rate_in1),
    .in_valid(in_valid), .in_last(in_last), .in_data(in_data),
    .in_ready(in_ready),
    .out_ready(out_ready),
    .out_valid(out_valid), .out_last(out_last),
    .out_data(out_data), .out_busy(out_busy),
    .rate_eff(rate_eff), .sel_invalid(sel_invalid)
);

// ----------------------------------------------------------------------------
// Oracle
// ----------------------------------------------------------------------------
reg  [DW-1:0] q_base [0:LANES-1][0:QD-1];
reg  [DW-1:0] q_tgt  [0:LANES-1][0:QD-1];
integer       q_len  [0:LANES-1][0:QD-1];
integer       q_rem  [0:LANES-1][0:QD-1];
integer       q_wr   [0:LANES-1];
integer       q_rd   [0:LANES-1];
reg  [DW-1:0] q_lastd[0:LANES-1];
reg           q_prim [0:LANES-1];
reg  [DW-1:0] q_lasta[0:LANES-1];   // last accepted target

integer errors = 0;
integer bp_cycles = 0;
integer guard = 0;
integer hold_arm = 0;          // an offer is deliberately held at the boundary
integer hold_low = 0;          // clocks with in_ready low during the hold
integer hold_spurious = 0;     // in_ready high while the hold is armed
integer checks = 0;

function [DW-1:0] mid_of;
    input [DW-1:0] base;
    input [DW-1:0] tgt;
    integer d, a, h;
begin
    d = tgt - base;
    a = (d < 0) ? -d : d;
    h = (a + 1) / 2;
    mid_of = (d < 0) ? base - h : base + h;
end
endfunction

// ----------------------------------------------------------------------------
// Bench model of the rate front-end (matches rate_frontend.v)
// ----------------------------------------------------------------------------
reg [1:0]  sel_sync_b;
reg [1:0]  prev_b;
reg [1:0]  eff_b;

function [1:0] mul_of;
    input [2:0] f;
begin
    mul_of = (f == 3'd1) ? 2'd1 : (f == 3'd2) ? 2'd2 : 2'd0;
end
endfunction

// rate that a frame accepted on the current edge commits
wire [1:0] commit_now = (sel_sync_b[1] ? mul_of(rate_in1) : mul_of(rate_in0));
wire [1:0] commit_eff = (commit_now == 2'd0) ? prev_b : commit_now;
wire       accept_now = rst_n && (&in_valid) && (&in_ready);

always @(posedge clk) begin
    if (!rst_n) begin
        sel_sync_b <= 2'b00;
        prev_b     <= 2'd1;
        eff_b      <= 2'd1;
    end else begin
        sel_sync_b <= {sel_sync_b[0], sel_rate};
        if (accept_now) begin
            eff_b  <= commit_eff;
            prev_b <= commit_eff;
        end
    end
end

// undelivered promised samples per lane, straight from the oracle FIFO
wire [7:0] pend0, pend1, pend2, pend3;
assign pend0 = pend_of(0);
assign pend1 = pend_of(1);
assign pend2 = pend_of(2);
assign pend3 = pend_of(3);

function [7:0] pend_of;
    input integer lane;
    integer k, acc;
begin
    acc = 0;
    for (k = q_rd[lane]; k < q_wr[lane]; k = k + 1)
        acc = acc + ((k == q_rd[lane]) ? q_rem[lane][k % QD]
                                       : q_len[lane][k % QD]);
    pend_of = acc[7:0];
end
endfunction

// ----------------------------------------------------------------------------
// CSV snapshot per cycle (waveform source)
// ----------------------------------------------------------------------------
integer csv_fd = 0;
integer cyc = 0;
integer csv_en = 0;
always @(posedge clk) begin
    cyc = cyc + 1;
    if (csv_en && csv_fd != 0) begin
        $fwrite(csv_fd,
          "%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d,%0d\n",
          cyc, rst_n,
          sel_rate, rate_in0, rate_in1,
          in_valid[0], in_ready[0],
          out_valid[0], out_ready, out_last[0],
          in_data[0*DW +: DW],
          out_data[0*DW +: DW], out_data[1*DW +: DW],
          out_data[2*DW +: DW], out_data[3*DW +: DW],
          out_busy[0], out_busy[1], out_busy[2], out_busy[3],
          {1'b0, sel_sync_b}, rate_eff,
          pend0, pend1, pend2, pend3);
    end
end

// ----------------------------------------------------------------------------
// Output checker
// ----------------------------------------------------------------------------
always @(posedge clk) if (rst_n) begin
    for (integer i = 0; i < LANES; i = i + 1) begin
        if (out_valid[i]) begin
            integer ln, rem;
            reg [DW-1:0] exp_val;
            checks = checks + 1;
            if (q_rd[i] >= q_wr[i]) begin
                errors = errors + 1;
                $display("  [FAIL] lane %0d: output with no promise outstanding", i);
            end else begin
                ln  = q_len[i][q_rd[i] % QD];
                rem = q_rem[i][q_rd[i] % QD];
                exp_val = (ln == 2 && rem == 2)
                             ? mid_of(q_base[i][q_rd[i] % QD], q_tgt[i][q_rd[i] % QD])
                             : q_tgt[i][q_rd[i] % QD];
                if (out_data[i*DW +: DW] !== exp_val) begin
                    errors = errors + 1;
                    $display("  [FAIL] lane %0d: expected %0d got %0d (len %0d rem %0d)",
                             i, exp_val, out_data[i*DW +: DW], ln, rem);
                end
                // no-tail-repeat on the first slot of a segment
                if (rem == ln && q_tgt[i][q_rd[i] % QD] != q_lastd[i] &&
                    out_data[i*DW +: DW] == q_lastd[i]) begin
                    errors = errors + 1;
                    $display("  [FAIL] lane %0d: segment repeated the previous tail %0d",
                             i, q_lastd[i]);
                end
                if (out_ready) begin
                    q_lastd[i] = out_data[i*DW +: DW];
                    if (out_last[i] === 1'b1) begin
                        // tail flag must only appear on the last slot
                        if (rem != 1) begin
                            errors = errors + 1;
                            $display("  [FAIL] lane %0d: out_last on slot with rem %0d", i, rem);
                        end
                    end
                    q_rem[i][q_rd[i] % QD] = rem - 1;
                    if (rem == 1) q_rd[i] = q_rd[i] + 1;
                end
            end
        end
    end
end

always @(posedge clk) if (rst_n && (&in_valid) && !(&in_ready))
    bp_cycles = bp_cycles + 1;

// ----------------------------------------------------------------------------
// Acceptance monitor: atomic whole-frame, update oracle
// ----------------------------------------------------------------------------
always @(posedge clk) if (rst_n) begin
    if (|in_valid && &in_ready) begin
        if (!(&in_valid)) begin
            errors = errors + 1;
            $display("  [FAIL] partial frame acceptance (not atomic)");
        end
        ledger_accept(in_data[0*DW +: DW]);

    end
    // cap: promised undelivered samples per lane
    for (integer i = 0; i < LANES; i = i + 1) begin
        integer pend;
        pend = 0;
        for (integer k = q_rd[i]; k < q_wr[i]; k = k + 1)
            pend = pend + ((k == q_rd[i]) ? q_rem[i][k % QD] : q_len[i][k % QD]);
        if (pend > CAP) begin
            errors = errors + 1;
            $display("  [FAIL] lane %0d promised %0d samples > CAP %0d", i, pend, CAP);
        end
    end
end

// ----------------------------------------------------------------------------
// Cap witness: during an armed hold the DUT must not accept; once the hold
// is released the same offer must complete.  Also counts gated offer clocks
// over the whole run (in_valid && !in_ready with the offer held by design).
integer cap_cycle_first = -1;
integer cap_hits = 0;
always @(posedge clk) if (rst_n) begin
    if (!(&in_ready) && (&in_valid)) begin
        cap_hits = cap_hits + 1;
        if (cap_cycle_first < 0) cap_cycle_first = cyc;
    end
    if (hold_arm) begin
        if (&in_ready) begin
            hold_spurious = hold_spurious + 1;
        end else begin
            hold_low = hold_low + 1;
        end
    end
end

// ----------------------------------------------------------------------------
// Stimulus helper (all driven on negedge)
// ----------------------------------------------------------------------------
task automatic do_reset;
begin
    @(negedge clk);
    rst_n = 1'b0;
    in_valid = {LANES{1'b0}};
    in_last  = {LANES{1'b0}};
    in_data  = {LANES*DW{1'b0}};
    sel_rate = 1'b0;
    rate_in0 = 3'd1;
    rate_in1 = 3'd2;
    out_ready = 1'b1;
    for (integer i = 0; i < LANES; i = i + 1) begin
        q_wr[i] = 0; q_rd[i] = 0;
        q_lastd[i] = 0; q_lasta[i] = 0; q_prim[i] = 1'b0;
    end
    repeat (5) @(negedge clk);
    rst_n = 1'b1;
    repeat (3) @(negedge clk);
end
endtask

function [DW-1:0] lane_val;
    input [DW-1:0] base;
    input integer i;
begin
    lane_val = base ^ {4'b0, i[3:0]} ^ (i * 8'd8);
end
endfunction

// Record an accepted frame in the oracle (all lanes, whole frame).
task automatic ledger_accept(input [DW-1:0] base);
    integer ln;
begin
    for (integer i = 0; i < LANES; i = i + 1) begin
        ln = commit_eff;
        if (!q_prim[i]) ln = 1;            // prime rule
        q_base[i][q_wr[i] % QD] = q_prim[i] ? q_lasta[i] : in_data[i*DW +: DW];
        q_tgt [i][q_wr[i] % QD] = in_data[i*DW +: DW];
        q_len [i][q_wr[i] % QD] = ln;
        q_rem [i][q_wr[i] % QD] = ln;
        q_wr[i] = q_wr[i] + 1;
        q_prim[i] = 1'b1;
        q_lasta[i] = in_data[i*DW +: DW];
    end
end
endtask

task automatic set_frame(input [DW-1:0] base, input integer last);
begin
    in_valid = {LANES{1'b1}};
    in_last  = last ? {LANES{1'b1}} : {LANES{1'b0}};
    for (integer i = 0; i < LANES; i = i + 1)
        in_data[i*DW +: DW] = lane_val(base, i);
end
endtask

// Offer one whole frame; blocks (holding in_valid) until the DUT takes it.
integer g_len_seen;
task automatic send_frame(input [DW-1:0] base, input integer last);
    integer guard;
begin
    set_frame(base, last);
    guard = 0;
    // sample readiness just after a posedge: continuous-assign outputs
    // reflect the pre-edge registered state at that instant
    @(posedge clk);
    while (!(&in_ready)) begin
        @(posedge clk);
        guard = guard + 1;
        if (guard > 1200) begin
            errors = errors + 1;
            $display("  [FAIL] in_ready never asserted (deadlock)");
            @(negedge clk);
            in_valid = {LANES{1'b0}};
            in_last  = {LANES{1'b0}};
            disable send_frame;
        end
    end
    // accepted on the edge just sampled; deassert on the following negedge
    @(negedge clk);
    in_valid = {LANES{1'b0}};
    in_last  = {LANES{1'b0}};
end
endtask

task automatic settle(input integer n);
begin
    repeat (n) @(negedge clk);
end
endtask

task automatic drain_all(input integer stall_pattern);
    integer guard, any;
begin
    guard = 0;
    any = 1;
    while (any) begin
        any = 0;
        for (integer i = 0; i < LANES; i = i + 1)
            if (q_rd[i] < q_wr[i]) any = 1;
        if (guard > 2000) begin
            $display("  [FAIL] drain timeout, lane0 promises left %0d", q_wr[0] - q_rd[0]);
            errors = errors + 1;
            any = 0;
        end
        out_ready = (stall_pattern && (guard % 4 == 2)) ? 1'b0 : 1'b1;
        @(negedge clk);
        guard = guard + 1;
    end
    out_ready = 1'b1;
    repeat (3) @(negedge clk);
end
endtask

task automatic check_empty(input [255:0] tag);
    integer any;
begin
    any = 0;
    for (integer i = 0; i < LANES; i = i + 1)
        if (q_rd[i] != q_wr[i]) any = 1;
    if (any) begin
        errors = errors + 1;
        $display("  [FAIL] %0s: promises left undelivered", tag);
    end
end
endtask

task automatic open_dump(input [255:0] name);
    reg [255:0] p;
begin
    p = {"build/", name};
    // CSV only: the report generator reads the traces; a VCD per scenario
    // would be hundreds of MB for a 50-clock run
    csv_fd = $fopen({p, ".csv"}, "w");
    $fwrite(csv_fd,
      "cycle,rst_n,sel,rin0,rin1,in_valid0,in_ready0,out_valid0,out_ready,out_last0,din0,dout0,dout1,dout2,dout3,busy0,busy1,busy2,busy3,sel_sync,eff,pend0,pend1,pend2,pend3\n");
    csv_en = 1;
    cyc = 0;
end
endtask

task automatic close_dump;
begin
    if (csv_fd != 0) $fclose(csv_fd);
    csv_fd = 0;
    csv_en = 0;
end
endtask

// ----------------------------------------------------------------------------
// Global timeout
// ----------------------------------------------------------------------------
initial begin
    #500000;
    $display("== GLOBAL TIMEOUT ==");
    $display("RESULT: %0d checks, %0d errors", checks, errors);
    $finish;
end

// ----------------------------------------------------------------------------
// Scenarios
// ----------------------------------------------------------------------------
integer n, pre_errors, seed, r;

initial begin
    $display("== antiphase_sampler test bench ==");

    // ------------------------------------------------------------- s1_rate1
    open_dump("s1_rate1");
    do_reset();
    sel_rate = 1'b0; rate_in0 = 3'd1; rate_in1 = 3'd2;
    settle(6);
    pre_errors = errors;
    for (n = 0; n < 10; n = n + 1) begin
        send_frame(8'd10 + n * 8'd6, n == 9);
        settle(2);
    end
    drain_all(0);
    check_empty("s1_rate1");
    $display("s1_rate1: errors %0d", errors - pre_errors);
    close_dump();

    // ------------------------------------------------------------- s2_rate2
    open_dump("s2_rate2");
    do_reset();
    sel_rate = 1'b1; rate_in0 = 3'd1; rate_in1 = 3'd2;
    settle(6);
    pre_errors = errors;
    for (n = 0; n < 10; n = n + 1) begin
        send_frame(8'd20 + n * 8'd6, n == 9);
        settle(1);
    end
    drain_all(0);
    check_empty("s2_rate2");
    $display("s2_rate2: errors %0d", errors - pre_errors);
    close_dump();

    // ------------------------------------------------------- s3_switch_1to2
    open_dump("s3_switch_1to2");
    do_reset();
    sel_rate = 1'b0; rate_in0 = 3'd1; rate_in1 = 3'd2;
    settle(6);
    pre_errors = errors;
    for (n = 0; n < 4; n = n + 1) begin
        send_frame(8'd30 + n * 8'd6, 0);
        settle(1);
    end
    sel_rate = 1'b1;                       // request change mid-stream
    settle(2);                             // one frame may be in flight
    for (n = 0; n < 8; n = n + 1) begin
        send_frame(8'd70 + n * 8'd6, n == 7);
        settle(1);
    end
    drain_all(0);
    check_empty("s3_switch_1to2");
    $display("s3_switch_1to2: errors %0d, final rate_eff %0d", errors - pre_errors, rate_eff);
    close_dump();

    // ------------------------------------------------------- s4_switch_2to1
    open_dump("s4_switch_2to1");
    do_reset();
    sel_rate = 1'b1; rate_in0 = 3'd1; rate_in1 = 3'd2;
    settle(6);
    pre_errors = errors;
    for (n = 0; n < 4; n = n + 1) begin
        send_frame(8'd40 + n * 8'd6, 0);
        settle(1);
    end
    sel_rate = 1'b0;
    settle(2);
    for (n = 0; n < 8; n = n + 1) begin
        send_frame(8'd100 + n * 8'd6, n == 7);
        settle(1);
    end
    drain_all(0);
    check_empty("s4_switch_2to1");
    $display("s4_switch_2to1: errors %0d, final rate_eff %0d", errors - pre_errors, rate_eff);
    close_dump();

    // ------------------------------------------------------------ s5_invalid
    open_dump("s5_invalid");
    do_reset();
    sel_rate = 1'b0; rate_in0 = 3'd2; rate_in1 = 3'd2;
    settle(6);
    pre_errors = errors;
    for (n = 0; n < 4; n = n + 1) begin
        send_frame(8'd50 + n * 8'd6, 0);
        settle(1);
    end
    sel_rate = 1'b1; rate_in1 = 3'd5; rate_in0 = 3'd5;   // both illegal
    settle(6);
    for (n = 0; n < 8; n = n + 1) begin
        send_frame(8'd130 + n * 8'd6, n == 7);
        settle(1);
    end
    drain_all(0);
    check_empty("s5_invalid");
    $display("s5_invalid: errors %0d, rate_eff %0d (must be 2)", errors - pre_errors, rate_eff);
    if (rate_eff != 2'd2) begin
        errors = errors + 1;
        $display("  [FAIL] invalid multiplier changed the rhythm");
    end
    close_dump();

    // -------------------------------------------------------- s6_backpressure
    // Boundary backpressure, two sub-cases:
    //   a) bounded burst: the consumer is stalled, two rate-2 frames fill the
    //      lane (4 credits / 2 descriptors); a third offer is held and in_ready
    //      must stay low until the consumer releases.  This is the cap boundary
    //      annotated on the waveform.
    //   b) sustainable streaming: consumer takes one sample every third clock
    //      while frames keep being offered; in_ready must gate each offer
    //      (in_valid && !in_ready) without ever losing a promise.
    open_dump("s6_backpressure");
    do_reset();
    sel_rate = 1'b1; rate_in0 = 3'd1; rate_in1 = 3'd2;
    out_ready = 1'b0;
    settle(6);
    pre_errors = errors;
    bp_cycles = 0;

    // ---- (a) bounded burst against a stalled consumer -----------------
    // The first frame is lapped by the second (the chain stretches), so the
    // lane is already at its four-credit window after those two.  The third
    // offer is armed and must be refused: sample from in_ready's value just
    // before the edge, after which the DUT may accept.
    send_frame(8'd60, 0);
    send_frame(8'd68, 0);
    set_frame(8'd76, 0);                 // third offer, deliberately held
    hold_arm = 1;
    // the cap witness samples in_ready on the edge itself (pre-update
    // value), so a plain edge walk is enough for the counter
    repeat (5) @(negedge clk);
    hold_arm = 0;
    if (hold_spurious != 0) begin
        errors = errors + 1;
        $display("  [FAIL] a frame was accepted while the lane was at CAP (%0d clks)", hold_spurious);
    end
    $display("  cap boundary: %0d clocks refused at the credit window", hold_low);

    // release the consumer until the held offer completes
    out_ready = 1'b1;
    guard = 0;
    @(posedge clk);
    while (!(&in_ready)) begin : s6_release
        @(posedge clk);
        guard = guard + 1;
        if (guard > 12) begin
            errors = errors + 1;
            $display("  [FAIL] held offer never completed after release");
            guard = 0;
            disable s6_release;
        end
    end
    @(negedge clk);
    in_valid = {LANES{1'b0}};
    in_last  = {LANES{1'b0}};
    // drain the burst put out so far, then stream at a sustainable rate
    out_ready = 1'b1;
    settle(8);
    out_ready = 1'b0;
    settle(2);

    // ---- (b) sustainable slow-consumer streaming ----------------------
    for (n = 0; n < 10; n = n + 1) begin
        send_frame(8'd84 + n * 8'd8, n == 9);
        out_ready = 1'b1;
        settle(2);
        out_ready = 1'b0;
        settle(1);
    end
    out_ready = 1'b1;
    drain_all(1);
    check_empty("s6_backpressure");
    $display("s6_backpressure: errors %0d, gated offer clocks %0d", errors - pre_errors, bp_cycles);
    close_dump();

    // ------------------------------------------------------------ s7_stress
    // Random selection (with occasional illegal fields), random data, random
    // consumer stalls.  The generic oracle must hold for every sample.
    open_dump("s7_stress");
    do_reset();
    sel_rate = 1'b0; rate_in0 = 3'd1; rate_in1 = 3'd2;
    settle(6);
    pre_errors = errors;
    seed = 32'h1234_5678;
    for (n = 0; n < 200; n = n + 1) begin
        r = $random(seed);
        sel_rate = r[0];
        if ((r % 11) == 0)
            rate_in0 = r[5:3];               // illegal field sometimes
        else
            rate_in0 = r[1] ? 3'd1 : 3'd2;
        if ((r % 13) == 0)
            rate_in1 = r[8:6];
        else
            rate_in1 = r[2] ? 3'd2 : 3'd1;
        out_ready = ((r % 7) != 0);
        if ((r % 17) == 0) out_ready = 1'b0;
        send_frame(r[15:8], n == 199);
        settle(1 + (r[19:18]));
        out_ready = 1'b1;
        settle(1);
    end
    out_ready = 1'b1;
    drain_all(1);
    check_empty("s7_stress");
    $display("s7_stress: errors %0d, rate_eff %0d", errors - pre_errors, rate_eff);
    close_dump();

    // ------------------------------------------------------------- summary
    $display("== RESULT: %0d checks, %0d errors ==", checks, errors);
    if (errors == 0) $display("PASS");
    else             $display("FAIL");
    $finish;
end

endmodule
`default_nettype wire
