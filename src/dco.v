`ifndef SYNTHESIS
`timescale 1ns/1ps
`endif
/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// GF180 DCO: four fixed dlyc cells and 0..15 extra dlyb cells.
// Selection is Gray-coded and captured after a dlyc guard delay, when adjacent
// taps have settled to the same level. Never switch a binary mux word directly.
module dco (
    input  wire       enable,
    input  wire [3:0] tune_word,
    output wire       clock
);
    wire oscillator_enable;
`ifdef SYNTHESIS
    // Keep the ring's fixed gate off the supervisory reset fanout tree.
    // This local buffer drives ten or fewer loads, including tuning resets.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 enable_driver (
        .I(enable), .Z(oscillator_enable)
    );
`else
    assign oscillator_enable = enable;
`endif
    wire guard_clock;
    (* async_reg = "true" *) reg [3:0] tune_meta, tune_active;
    always @(posedge guard_clock or negedge oscillator_enable) begin
        if (!oscillator_enable) begin
            tune_meta <= 4'b1100;
            tune_active <= 4'b1100;
        end else begin
            tune_meta <= tune_word;
            tune_active <= tune_meta;
        end
    end
`ifdef SYNTHESIS
    wire loop_start;
    wire [19:0] delay_chain;
    wire [15:0] selected_tap;
    wire [7:0] mux_l1;
    wire [3:0] mux_l2;
    wire [1:0] mux_l3;
    wire mux_l4;
    wire [2:0] ring_stage;

    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__and2_1 feedback_enable (
        .A1(oscillator_enable), .A2(ring_stage[2]), .Z(loop_start)
    );
    assign delay_chain[0] = loop_start;
    genvar delay_index;
    generate
        for (delay_index = 0; delay_index < 4; delay_index = delay_index + 1) begin : g_fixed_delay
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 delay_cell (
                .I(delay_chain[delay_index]), .Z(delay_chain[delay_index+1])
            );
        end
        for (delay_index = 4; delay_index < 19; delay_index = delay_index + 1) begin : g_tunable_delay
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyb_1 delay_cell (
                .I(delay_chain[delay_index]), .Z(delay_chain[delay_index+1])
            );
        end
        for (delay_index = 0; delay_index < 16; delay_index = delay_index + 1) begin : g_tap
            assign selected_tap[delay_index ^ (delay_index >> 1)] =
                delay_chain[delay_index+4];
        end
    endgenerate

    genvar mux_index;
    generate
        for (mux_index = 0; mux_index < 8; mux_index = mux_index + 1) begin : g_mux_l1
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__mux2_1 select (
                .I0(selected_tap[2*mux_index]), .I1(selected_tap[2*mux_index+1]),
                .S(tune_active[0]), .Z(mux_l1[mux_index])
            );
        end
        for (mux_index = 0; mux_index < 4; mux_index = mux_index + 1) begin : g_mux_l2
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__mux2_1 select (
                .I0(mux_l1[2*mux_index]), .I1(mux_l1[2*mux_index+1]),
                .S(tune_active[1]), .Z(mux_l2[mux_index])
            );
        end
        for (mux_index = 0; mux_index < 2; mux_index = mux_index + 1) begin : g_mux_l3
            (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__mux2_1 select (
                .I0(mux_l2[2*mux_index]), .I1(mux_l2[2*mux_index+1]),
                .S(tune_active[2]), .Z(mux_l3[mux_index])
            );
        end
    endgenerate
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__mux2_1 g_mux_l4_select (
        .I0(mux_l3[0]), .I1(mux_l3[1]), .S(tune_active[3]), .Z(mux_l4)
    );

    // Three inversions maintain odd ring polarity. This local arc breaks the
    // intentional loop for STA; keep the instance name stable.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 ring_inv0 (
        .I(mux_l4), .ZN(ring_stage[0])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 ring_inv1 (
        .I(ring_stage[0]), .ZN(ring_stage[1])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 ring_inv2 (
        .I(ring_stage[1]), .ZN(ring_stage[2])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 tuning_guard (
        .I(ring_stage[2]), .Z(guard_clock)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_2 clock_driver (
        // This node is low when disabled. Enabling therefore cannot create
        // a clock edge before the fixed delay chain has propagated.
        .I(oscillator_enable ? ring_stage[1] : 1'b0), .Z(clock)
    );
`else
    // GF180 Liberty first-table arcs at 1 fF/20 ps: dlyc_1 TT rise/fall
    // 2.284/2.435 ns and dlyb_1 TT 1.229/1.361 ns. Model each traversed
    // cell by its mean arc and 0.6 ns for fixed ring/mux/gating. Half-period
    // is about 10.0 ns at tap 0 (49.8 MHz) and 29.5 ns at tap 15 (17.0 MHz).
    // This nominal model is topology-based, not a characterized PVT bound.
    reg sim_clock;
    initial sim_clock = 1'b0;
    // The physical guard is fed by ring_stage[2], inverted relative to
    // ring_stage[1] at the clock output. It starts high in the stopped ring.
    assign #2.36 guard_clock = ~sim_clock;
    wire [3:0] selected_delay = {tune_active[3], ^tune_active[3:2],
                               ^tune_active[3:1], ^tune_active};
    always begin
        wait (enable);
        #(0.6 + (4 * 2.36) + (selected_delay * 1.295));
        if (enable)
            sim_clock = ~sim_clock;
        else
            sim_clock = 1'b0;
    end
    assign clock = enable ? sim_clock : 1'b0;
`endif
endmodule

`default_nettype wire
