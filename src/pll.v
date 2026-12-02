/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none
`ifndef SYNTHESIS
`timescale 1ns/1ps
`endif

// Reference-domain digital PLL. `mult` is the exponent: 1, 2, 3 mean x2,
// x4, x8. A Gray edge counter provides a full-rate frequency measurement;
// the divided feedback clock and reference feed a bang-bang phase detector.
module pwm_pll (
    input  wire       clk_ref,
    input  wire       rst_n,
    input  wire       enable,
    input  wire [2:0] mult,
    output wire       clk_pll,
    output wire       locked,
    output wire       failed
);
    reg locked_state, failed_state;
    reg [3:0] tune_word;
    (* keep = 1 *) wire [3:0] tune_faster = tune_word - 4'd1;
    (* keep = 1 *) wire [3:0] tune_slower = tune_word + 4'd1;
    (* keep = 1 *) wire [3:0] tune_faster_gray = tune_faster ^ (tune_faster >> 1);
    (* keep = 1 *) wire [3:0] tune_slower_gray = tune_slower ^ (tune_slower >> 1);
    reg [1:0] mult_active;
    // Only used after the manager has held enable low for several ref cycles.
    always @(posedge clk_ref) begin
        if (!enable)
            mult_active <= mult[1:0];
    end
    // Register Gray selection at the source, including the binary 7/8 carry.
    // Commit binary/Gray tuning together: removing the former output-register
    // delay compensates the new frequency-measurement pipeline stage.
    reg [3:0] tune_gray;
    // The manager isolates PWM before disabling the oscillator. A failure
    // report must not itself gate a still-running selected clock.
    wire pll_enable = rst_n && enable;
    // Asynchronous visible reset; private reference-domain data is initialized
    // synchronously while disabled, before the manager can enable acquisition.
    assign locked = pll_enable && locked_state;
    assign failed = pll_enable && failed_state;
    dco dco (
        .enable(pll_enable),
        .tune_word(tune_gray),
        .clock(clk_pll)
    );

    // Full-rate oscillator edge counter. Gray coding ensures only one bit
    // changes at each DCO edge before the reference-domain synchronizer.
    reg [6:0] dco_binary_count;
    reg [6:0] dco_gray_count;
    wire [6:0] dco_binary_next = dco_binary_count + 1'b1;
    always @(posedge clk_pll or negedge pll_enable) begin
        if (!pll_enable) begin
            dco_binary_count <= 0;
            dco_gray_count <= 0;
        end else begin
            dco_binary_count <= dco_binary_next;
            dco_gray_count <= dco_binary_next ^ (dco_binary_next >> 1);
        end
    end

    (* async_reg = "true" *) reg [6:0] gray_sync1, gray_sync2;
    // The disabled DCO counter is zero. The discarded first window gives these
    // ordinary synchronizer flops ample fill time; no reset/data gating needed.
    always @(posedge clk_ref) begin
        gray_sync1 <= dco_gray_count;
        gray_sync2 <= gray_sync1;
    end

    // Parallel-prefix Gray decode: three XOR levels rather than six serial
    // suffix XORs before the registered window subtraction.
    (* keep = 1 *) wire [6:0] gray_pairs = gray_sync2 ^ (gray_sync2 >> 1);
    (* keep = 1 *) wire [6:0] gray_quads = gray_pairs ^ (gray_pairs >> 2);
    wire [6:0] decoded_count = gray_quads ^ (gray_quads >> 4);

    // Divide the DCO by the requested ratio to create phase-detector feedback.
    reg [1:0] feedback_div_count;
    reg feedback_clk;
    wire [1:0] feedback_half_terminal = (mult_active == 2'd1) ? 2'd0 :
                                        (mult_active == 2'd2) ? 2'd1 : 2'd3;
    always @(posedge clk_pll or negedge pll_enable) begin
        if (!pll_enable) begin
            feedback_div_count <= 0;
            feedback_clk <= 0;
        end else if (feedback_div_count == feedback_half_terminal) begin
            feedback_div_count <= 0;
            feedback_clk <= ~feedback_clk;
        end else begin
            feedback_div_count <= feedback_div_count + 1'b1;
        end
    end

    // Classic two-flop phase/frequency detector. Either clock raises its
    // output; common asynchronous clear releases both once both have arrived.
    // UP means reference leads (DCO/feedback too slow); DOWN means feedback
    // leads (DCO too fast). The shared reset is local to this detector.
`ifdef SYNTHESIS
    wire pfd_up, pfd_down;
`else
    reg pfd_up, pfd_down;
`endif
    wire pfd_both = pfd_up && pfd_down;
    // Four serial dlyc cells delay reset assertion and, critically, hold the
    // common reset active while their falling transition drains after the PFD
    // outputs clear. This gives the async-reset flops time to observe RN low.
    // pll_enable remains a direct term so disable asynchronously clears both
    // outputs without waiting for the delay chain.
    wire [4:0] pfd_reset_delay;
    assign pfd_reset_delay[0] = pfd_both;
`ifdef SYNTHESIS
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 pfd_reset_delay0 (
        .I(pfd_reset_delay[0]), .Z(pfd_reset_delay[1])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 pfd_reset_delay1 (
        .I(pfd_reset_delay[1]), .Z(pfd_reset_delay[2])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 pfd_reset_delay2 (
        .I(pfd_reset_delay[2]), .Z(pfd_reset_delay[3])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dlyc_1 pfd_reset_delay3 (
        .I(pfd_reset_delay[3]), .Z(pfd_reset_delay[4])
    );
`else
    // Nominal TT model follows the four-cell chain (dlyc mean ~= 2.36 ns);
    // extracted per-corner minimum pulse width must be proven from Liberty.
    assign #2.36 pfd_reset_delay[1] = pfd_reset_delay[0];
    assign #2.36 pfd_reset_delay[2] = pfd_reset_delay[1];
    assign #2.36 pfd_reset_delay[3] = pfd_reset_delay[2];
    assign #2.36 pfd_reset_delay[4] = pfd_reset_delay[3];
`endif
    wire pfd_reset_n = pll_enable && !pfd_reset_delay[4];
`ifdef SYNTHESIS
    // Keep the intentional self-clearing detector as technology primitives;
    // generic async-reset connectivity otherwise overapproximates a data loop.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dffrnq_1 pfd_reference (
        .CLK(clk_ref), .D(1'b1), .RN(pfd_reset_n), .Q(pfd_up)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dffrnq_1 pfd_feedback (
        .CLK(feedback_clk), .D(1'b1), .RN(pfd_reset_n), .Q(pfd_down)
    );
`else
    always @(posedge clk_ref or negedge pfd_reset_n) begin
        if (!pfd_reset_n)
            pfd_up <= 1'b0;
        else
            pfd_up <= 1'b1;
    end
    always @(posedge feedback_clk or negedge pfd_reset_n) begin
        if (!pfd_reset_n)
            pfd_down <= 1'b0;
        else
            pfd_down <= 1'b1;
    end
`endif

    // Mid-cycle PFD state is the phase-error window. Sample the raw pair at
    // the reference falling edge, then give it a full reference cycle to
    // settle before decoding. Separate asynchronous votes for lock and
    // direction could disagree even for a single PFD transition.
    (* async_reg = "true" *) reg [1:0] phase_sample, phase_sync;
    always @(negedge clk_ref) begin
        phase_sample <= {pfd_up, pfd_down};
        phase_sync <= phase_sample;
    end
    // Only an unmatched edge at the cutoff is a late phase observation.
    // Both high means the edges already paired and are waiting for the
    // delayed clear; it is not a meaningful phase direction.
    wire phase_window_good = phase_sync[1] == phase_sync[0];
    wire phase_lag = phase_sync == 2'b10 && tune_word != 0;
    wire phase_lead = phase_sync == 2'b01 && tune_word != 4'd15;

    // One counter supplies both the 8-cycle window phase and acquisition limit.
    // Good-run qualification and locked bad-run monitoring share storage.
    reg [11:0] reference_cycles;
    reg window_update;
    // Once failed the counter is private; avoiding a hold mux on every bit
    // saves area. The manager's disabled interval synchronously clears it.
    always @(posedge clk_ref) begin
        if (!pll_enable) begin
            reference_cycles <= 0;
            window_update <= 0;
        end else begin
            reference_cycles <= reference_cycles + 1'b1;
            // Predict the existing count==7 update, without another loop delay.
            window_update <= reference_cycles[2:0] == 3'd6;
        end
    end
    reg [6:0] previous_window_count;
    reg window_started;
    reg frequency_good;
    reg [4:0] tracking_cycles;
    // Keep increment arithmetic off the falling-edge phase qualification path.
    (* keep = 1 *) wire [4:0] tracking_next = tracking_cycles + 1'b1;
    reg empty_window;
    reg [6:0] measured_edges;
    always @(posedge clk_ref) begin
        if (!pll_enable)
            measured_edges <= 0;
        else
            measured_edges <= decoded_count - previous_window_count;
    end
    reg frequency_in_window, frequency_slow;
    always @* begin
        case (mult_active)
            1: begin
                frequency_in_window = measured_edges == 15 ||
                    measured_edges == 16 || measured_edges == 17;
                frequency_slow = measured_edges < 16;
            end
            2: begin
                frequency_in_window = measured_edges == 31 ||
                    measured_edges == 32 || measured_edges == 33;
                frequency_slow = measured_edges < 32;
            end
            default: begin
                frequency_in_window = measured_edges == 63 ||
                    measured_edges == 64 || measured_edges == 65;
                frequency_slow = measured_edges < 64;
            end
        endcase
    end


    // Fixed qualification/monitor constants:
    // * Frequency: expected 8*2^mult DCO rising edges per 8 reference cycles,
    //   accepted within +/-1 edge (x2 +/-6.25%, x4 +/-3.125%, x8 +/-1.5625%).
    // * Phase: no unmatched PFD edge at clk_ref falling edge, used one
    //   reference cycle later. Paired-edge reset overlap is not phase error.
    // * Activity: two consecutive empty 8-cycle windows (at most 27 reference
    //   cycles after loss including synchronizer latency); 16 bad cycles lose lock.
    // * Lock after 32 consecutive frequency+phase-qualified cycles; acquisition
    //   timeout at 4096 reference cycles. These are RTL model constants, not
    //   claims of silicon-characterized PVT limits or signoff.
    always @(posedge clk_ref) begin
        if (!pll_enable) begin
            tune_word <= 4'd8;
            tune_gray <= 4'b1100;
            locked_state <= 1'b0;
            failed_state <= 1'b0;
            previous_window_count <= 0;
            window_started <= 1'b0;
            frequency_good <= 1'b0;
            tracking_cycles <= 0;
            empty_window <= 0;
        end else if (!failed_state) begin

            if (window_update) begin
                previous_window_count <= previous_window_count + measured_edges;
                if (window_started) begin
                    empty_window <= measured_edges == 0;
                    frequency_good <= frequency_in_window;
                    if (!frequency_in_window) begin
                        if (frequency_slow) begin
                            if (tune_word != 0) begin
                                tune_word <= tune_faster;
                                tune_gray <= tune_faster_gray;
                            end
                        end else if (tune_word != 4'd15) begin
                            tune_word <= tune_slower;
                            tune_gray <= tune_slower_gray;
                        end
                    end else if (phase_lag) begin
                        tune_word <= tune_faster;
                        tune_gray <= tune_faster_gray;
                    end else if (phase_lead) begin
                        tune_word <= tune_slower;
                        tune_gray <= tune_slower_gray;
                    end
                end else begin
                    // Discard the initial synchronizer-fill interval.
                    window_started <= 1'b1;
                    frequency_good <= 1'b0;
                end
            end

            if (window_update && window_started &&
                empty_window && measured_edges == 0) begin
                failed_state <= 1'b1;
                locked_state <= 1'b0;
                tracking_cycles <= 0;
            end else if (!locked_state && reference_cycles == 12'd4095) begin
                failed_state <= 1'b1;
                tracking_cycles <= 0;
            end else if (frequency_good && phase_window_good) begin
                if (locked_state) begin
                    tracking_cycles <= 0;
                end else if (tracking_cycles == 5'd31) begin
                    locked_state <= 1'b1;
                    tracking_cycles <= 0;
                end else begin
                    tracking_cycles <= tracking_next;
                end
            end else if (locked_state) begin
                if (tracking_cycles == 5'd15) begin
                    failed_state <= 1'b1;
                    locked_state <= 1'b0;
                    tracking_cycles <= 0;
                end else begin
                    tracking_cycles <= tracking_next;
                end
            end else begin
                tracking_cycles <= 0;
            end
        end
    end
endmodule

`default_nettype wire
