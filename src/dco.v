`ifndef SYNTHESIS
`timescale 1ns/1ps
`endif
/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// GF180 timebase for the digitally controlled fractional divider in pwm_pll.
// No live-select mux in the feedback loop. Keep these instance names stable:
// extracted timing and transistor characterization follow the same ring.
module dco (
    input  wire enable,
    output wire clock
);
`ifdef SYNTHESIS
    wire oscillator_enable, loop_start, delayed, output_data;
    wire [2:0] ring_stage;
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 enable_driver (
        .I(enable), .Z(oscillator_enable)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__and2_1 feedback_enable (
        .A1(oscillator_enable), .A2(ring_stage[2]), .Z(loop_start)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 fixed_delay (
        .I(loop_start), .Z(delayed)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 ring_inv0 (
        .I(delayed), .ZN(ring_stage[0])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 ring_inv1 (
        .I(ring_stage[0]), .ZN(ring_stage[1])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__inv_1 ring_inv2 (
        .I(ring_stage[1]), .ZN(ring_stage[2])
    );
    // ring_stage[1] is low when disabled. Shutdown is asynchronous and
    // follows isolation; it never waits for another oscillator edge.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__and2_1 output_gate (
        .A1(ring_stage[1]), .A2(oscillator_enable), .Z(output_data)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_2 clock_driver (
        .I(output_data), .Z(clock)
    );
`else
    // Nominal routed DLYC_1 prototype: TT, 3.3 V, 25 C, nominal SPEF
    // and cell RC. Override per extracted plant; these are not timing arcs.
    real high_ns, low_ns, start_ns;
    reg sim_clock;
    initial begin
        if (!$value$plusargs("RAW_HIGH_NS=%f", high_ns)) high_ns = 3.307;
        if (!$value$plusargs("RAW_LOW_NS=%f", low_ns)) low_ns = 3.344;
        if (!$value$plusargs("RAW_START_NS=%f", start_ns)) start_ns = 4.076;
        if (high_ns <= 0 || low_ns <= 0 || start_ns <= 0)
            $fatal(1, "Invalid raw oscillator timing model");
        sim_clock = 1'b0;
        forever begin
            wait (enable === 1'b1);
            #(start_ns);
            while (enable === 1'b1) begin
                sim_clock = 1'b1;
                #(high_ns);
                sim_clock = 1'b0;
                #(low_ns);
            end
        end
    end
    assign clock = enable && sim_clock;
`endif
endmodule

`default_nettype wire
