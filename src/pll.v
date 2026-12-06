/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none
`ifndef SYNTHESIS
`timescale 1ns/1ps
`endif

// Reciprocal digital PLL: measure the reference in raw ring ticks, then
// distribute each corrected frame across 2*M output half-periods.
module pwm_pll (
    input  wire       clk_ref,
    input  wire       rst_n,
    input  wire       enable,
    input  wire [2:0] mult,
    output wire       clk_pll,
    output wire       locked,
    output wire       failed
);
    (* keep = 1 *) wire pll_enable = rst_n && enable;
    (* keep = 1 *) wire raw_clock;
    dco dco (.enable(pll_enable), .clock(raw_clock));

    // Only the second stage releases logic; the first has no other loads.
    (* async_reg = "true", keep = 1 *) reg [1:0] raw_reset_pipe;
    (* keep = 1 *) wire raw_ready = raw_reset_pipe[1];
    always @(posedge raw_clock or negedge pll_enable) begin
        if (!pll_enable)
            raw_reset_pipe <= 0;
        else
            raw_reset_pipe <= {raw_reset_pipe[0], 1'b1};
    end

    // Delay private datapath release and separate its synchronous reset load
    // from the Gray source. This flag may be stale on the first restart tick:
    // raw_ready still clears the output and both measurement tokens, and
    // the private state sees a low flag on the next two raw ticks.
    (* keep = 1 *) reg datapath_ready;
    always @(posedge raw_clock)
        datapath_ready <= raw_ready;

    // The clock manager sets the mode during a multi-cycle disabled interval
    // and keeps it fixed throughout acquisition and operation.
    (* keep = 1 *) reg [1:0] mult_active;
    always @(posedge clk_ref)
        if (!enable)
            mult_active <= mult[1:0];

    (* async_reg = "true", keep = 1 *) reg ref_sync1, ref_sync2;
    reg ref_previous, ref_low_seen, ref_event, ref_event_sample;
    always @(posedge raw_clock) begin
        ref_sync1 <= clk_ref;
        ref_sync2 <= ref_sync1;
        ref_previous <= ref_sync2;
        // Do not interpret a high input at ring startup as a reference rise.
        if (!raw_ready)
            ref_low_seen <= 1'b0;
        else
            ref_low_seen <= ref_low_seen || !ref_sync2;
        // Match the two ticks of feedback staging without biasing either
        // the measured reference interval or the phase observation.
        ref_event_sample <= raw_ready && ref_low_seen && ref_sync2 && !ref_previous;
        ref_event <= raw_ready && ref_event_sample;
    end

    wire mode_x2 = mult_active == 2'd1;
    wire mode_x4 = mult_active == 2'd2;
    wire mode_x8 = !mode_x2 && !mode_x4;
    (* keep = 1 *) reg clock_level;
    reg [3:0] phase_code;
    reg phase_low, phase_advance, phase_clock_level;
    // Four Johnson bits encode eight output cycles without a phase adder
    // in the edge path. The two phase votes describe its binary decoding.
    wire phase_middle = phase_code[3] ^ phase_code[1];
    wire phase_leads = (mode_x2 && phase_low) ||
                       (mode_x4 && phase_middle) ||
                       (mode_x8 && phase_code[3]);
    wire phase_in_window = (mode_x2 && (phase_low ^ phase_clock_level)) ||
                           (mode_x4 && (phase_code[2] ^ phase_code[0])) ||
                           (mode_x8 && phase_code[1]);

    reg [8:0] timer;
    reg carry3, carry4, carry5, carry6, correction3, correction6, overflow, seen_ref;
    reg clear_timer, measure_event, event_add, event_near, event_aligned;
    reg phase_lead_sample, phase_near_sample, phase_seen;
    // Predict the terminal decode alongside the increment. Sharing the upper
    // increment carry chain here otherwise lengthens every frame-valid path.
    reg timer_full;
    reg timer_near_min;
    wire next_low_correction = timer[2:0] == 3'd5 || timer[2:0] == 3'd6;
    // Register the exact predicate one timer tick early (T-3).
    // A cleared timer decodes as aligned only in x2 mode.
    reg integer_frame;
    // The preceding raw capture's low three bits, decoded at T-2.
    reg previous_low_pair, previous_high_pair;
    // Decode the next low timer bits alongside the increment. This removes
    // the carry/decode chain from the reference-event capture path.
    reg timer_high_pair;
    wire quota_short = mode_x8 && phase_seen && previous_low_pair && (&timer[2:0]);
    wire quota_long = mode_x8 && phase_seen && previous_high_pair && timer[2:0] == 3'd5;
    // Once a valid in-window frame has occurred, preserve integer half-grid
    // programs even during a transient bad phase vote. Keep authentic phase
    // qualification so sustained bad tracking still faults.
    wire aligned_integer = integer_frame && (phase_near_sample || phase_seen);
    always @(posedge raw_clock) begin
        clear_timer <= !raw_ready || ref_event;
        measure_event <= raw_ready && ref_event && seen_ref;
        phase_lead_sample <= phase_leads;
        phase_near_sample <= phase_in_window;
        integer_frame <= clear_timer ? mode_x2 :
                         timer[0] && (mode_x2 || !timer[1]) && (!mode_x8 || timer[2]);
        timer_high_pair <= clear_timer || (&timer[2:1]) || !(|timer[2:0]);
        // Sweep in one direction outside the window: opposite corrections
        // at the far wrap can otherwise bounce forever across phase zero.
        // Two adjacent timestamp differences share their middle sample.
        // Near an aligned x8 word, oppose an isolated long/short vote whose
        // preceding capture lay across the same boundary.
        event_add <= quota_long || (!quota_short &&
                     (phase_lead_sample || !phase_near_sample || integer_frame));
        event_near <= phase_near_sample;
        event_aligned <= aligned_integer;
        // These history bits are consumed only after phase_seen. By then a
        // complete measured reference has overwritten both, so neither reset
        // nor seen_ref belongs in their raw-clock capture/hold path.
        if (ref_event) begin
            // The low-pair predicate excludes timer_full (low bits 111).
            previous_low_pair <= !overflow &&
                                 (timer[2:1] == 2'b10 || timer[2:0] == 3'd3);
            previous_high_pair <= !overflow && !timer_full && timer_high_pair;
        end
        if (clear_timer) begin
            timer <= 0;
            timer_full <= 0;
            timer_near_min <= 0;
            carry3 <= 0;
            carry4 <= 0;
            carry5 <= 0;
            carry6 <= 0;
            correction3 <= 0;
            correction6 <= 0;
            overflow <= 0;
        end else begin
            timer[2:0] <= timer[2:0] + 1'b1;
            timer[3] <= timer[3] ^ carry3;
            timer[4] <= timer[4] ^ carry4;
            timer[5] <= timer[5] ^ carry5;
            timer[8:6] <= timer[8:6] + carry6;
            // Predict each carry from the count before its increment.
            carry3 <= timer[2:0] == 3'd6;
            carry4 <= timer[3:0] == 4'd14;
            carry5 <= timer[4:0] == 5'd30;
            carry6 <= timer[5:0] == 6'd62;
            timer_full <= timer == 9'd510;
            // Current low count is 14/15 on the following edge.
            timer_near_min <= timer[3] && next_low_correction;
            correction3 <= next_low_correction;
            correction6 <= next_low_correction && (&timer[5:3]);
            overflow <= overflow || timer_full;
        end
        if (!raw_ready)
            seen_ref <= 1'b0;
        else
            seen_ref <= seen_ref || ref_event;
    end

    reg [8:0] frame_length;
    reg program_fits, program_near;
    wire program_frame;
    (* keep = 1 *) reg phase_good_raw;
    reg [6:0] half_base;
    reg [3:0] fraction;
    reg active;
    reg base_terminal, base_upper_zero, base_borrow2, base_borrow5;
    wire commit_frame = program_frame && program_fits;
    wire [10:0] scaled = (mode_x2 ? {frame_length, 2'b00} : 11'd0) |
                         (mode_x4 ? {1'b0, frame_length, 1'b0} : 11'd0) |
                         (mode_x8 ? {2'b00, frame_length} : 11'd0);
    // This clock only writes the private divider program. Its low-phase
    // transparent latch cannot shorten any admitted raw clock pulse.
    (* keep = 1 *) wire bank_clock;
`ifdef SYNTHESIS
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__icgtp_4 pll_bank_gate (
        .CLK(raw_clock), .E(commit_frame), .TE(1'b0), .Q(bank_clock)
    );
`else
    reg bank_request;
    always @*
        if (!raw_clock)
            bank_request = commit_frame;
    assign bank_clock = raw_clock && bank_request;
`endif
`ifdef SYNTHESIS
    // This launch drives both bank enable and tracking state. Give the
    // early-clock bank gate a low-slew source without changing its cycle.
    gf180mcu_fd_sc_mcu7t5v0__dffq_2 program_frame_ff (
        .CLK(raw_clock), .D(raw_ready && measure_event), .Q(program_frame)
    );
`else
    reg program_frame_value;
    always @(posedge raw_clock)
        program_frame_value <= raw_ready && measure_event;
    assign program_frame = program_frame_value;
`endif
    always @(posedge raw_clock) begin
        // At the registered event the timer holds T-1. A correction of up
        // to one tick is applied to T. For an aligned integer frame the
        // timer is odd: adding one changes the upper bits just like adding
        // two but clears bit zero, avoiding a second wide adder.
        frame_length[0] <= timer[0] && !event_aligned;
        frame_length[2:1] <= timer[2:1] + event_add;
        frame_length[5:3] <= timer[5:3] + (event_add && correction3);
        frame_length[8:6] <= timer[8:6] + (event_add && correction6);
        // Reject T >= 512, correction overflow (510+2), and N < 16.
        program_fits <= !overflow && !timer_full &&
                        !(event_add && correction6 && (&timer[8:6])) &&
                        ((|timer[8:4]) || (event_add && timer_near_min));
        program_near <= event_near;

        if (!datapath_ready) begin
            active <= 1'b0;
            phase_good_raw <= 1'b0;
            phase_seen <= 1'b0;
        end else if (program_frame) begin
            phase_good_raw <= program_fits && program_near;
            if (program_fits && program_near)
                phase_seen <= 1'b1;
            if (program_fits)
                active <= 1'b1;
        end
    end
    always @(posedge bank_clock) begin
        half_base <= scaled[10:4];
        fraction <= scaled[3:0];
        base_terminal <= mode_x8 && frame_length[8:5] == 0;
        base_upper_zero <= (!mode_x2 && frame_length[8:6] == 0) &&
                           (!mode_x4 || !frame_length[5]);
        base_borrow2 <= (mode_x2 && frame_length[3:2] == 0) ||
                        (mode_x4 && frame_length[4:3] == 0) ||
                        (mode_x8 && frame_length[5:4] == 0);
        base_borrow5 <= !(|frame_length[6:4]) &&
                        !((mode_x2 && frame_length[2]) ||
                          (!mode_x8 && frame_length[3]) ||
                          (!mode_x2 && frame_length[7]) ||
                          (mode_x8 && frame_length[8]));
    end

    reg [6:0] remaining;
    wire [3:0] residue_low;
    reg residue_carry;
    reg count_busy, remaining_upper_zero, borrow2, borrow5;
    wire no_finish;
    wire finish = !no_finish;
    wire no_reload;
    wire finish_reload = !no_reload;
`ifdef SYNTHESIS
    // Same terminal predicate on two independent drivers: counter reload
    // fanout must not burden the output toggle and fractional feedback.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__or2_4 output_control (
        .A1(count_busy), .A2(residue_carry), .Z(no_finish)
    );
    // The wide counter muxes consume the busy polarity. Drive it directly,
    // rather than adding an inverter and repair buffer after a NOR.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__or2_4 reload_control (
        .A1(count_busy), .A2(residue_carry), .Z(no_reload)
    );
`else
    assign no_finish = count_busy || residue_carry;
    assign no_reload = no_finish;
`endif
    wire [3:0] fractional_generate = residue_low & fraction;
    wire [3:0] fractional_propagate = residue_low | fraction;
    (* keep = 1 *) wire carry2 = fractional_generate[1] ||
                               (fractional_propagate[1] && fractional_generate[0]);
    wire carry3_sum = fractional_generate[2] ||
                      (fractional_propagate[2] && carry2);
    (* keep = 1 *) wire high_propagate = &fractional_propagate[3:2];
    wire high_generate = fractional_generate[3] ||
                         (fractional_propagate[3] && fractional_generate[2]);
    wire carry4_sum = high_generate || (high_propagate && carry2);
    wire [4:0] residue_sum = {carry4_sum, (residue_low ^ fraction) ^
                                         {carry3_sum, carry2, fractional_generate[0], 1'b0}};
    // Use the integrated mux and put initialization on its hold input,
    // outside the carry path. This is ordinary raw-clocked storage.
    wire [3:0] residue_hold = datapath_ready ? residue_low : 4'b0;
    wire residue_load = datapath_ready && finish;
    genvar residue_bit;
    generate
        for (residue_bit = 0; residue_bit < 4; residue_bit = residue_bit + 1) begin : residue_ff
`ifdef SYNTHESIS
            gf180mcu_fd_sc_mcu7t5v0__sdffq_1 ff (
                .CLK(raw_clock), .D(residue_hold[residue_bit]), .SE(residue_load),
                .SI(residue_sum[residue_bit]), .Q(residue_low[residue_bit])
            );
`else
            reg value;
            always @(posedge raw_clock)
                value <= residue_load ? residue_sum[residue_bit] : residue_hold[residue_bit];
            assign residue_low[residue_bit] = value;
`endif
        end
    endgenerate
    always @(posedge raw_clock) begin
        // Reload one whole bank from the preceding edge, even if a new
        // program is committed here. A half consumes exactly its loaded
        // integer duration plus the carry from its fractional addition.
        remaining[1:0] <= finish_reload ? half_base[1:0] : remaining[1:0] - 1'b1;
        remaining[4:2] <= finish_reload ? half_base[4:2] : remaining[4:2] - borrow2;
        remaining[6:5] <= finish_reload ? half_base[6:5] : remaining[6:5] - borrow5;
        borrow2 <= finish_reload ? base_borrow2 : remaining[1:0] == 1;
        borrow5 <= finish_reload ? base_borrow5 : remaining[4:0] == 1;

        // A carry extends the interval at its end, not by stalling the
        // wide counter. Terminal stays asserted across that extra tick.
        if (finish_reload) begin
            count_busy <= !base_terminal;
            remaining_upper_zero <= base_upper_zero;
        end else begin
            if (remaining_upper_zero && remaining[1:0] == 2)
                count_busy <= 1'b0;
            if (borrow2 && remaining[6:2] == 1)
                remaining_upper_zero <= 1'b1;
        end
        // Encode startup in the terminal state, not in each reload path.
        // Commit arms the first half only once the complete bank is valid.
        if (!datapath_ready)
            count_busy <= 1'b1;
        else if (!active)
            count_busy <= !commit_frame;

        // Consume a carry at terminal. Before activation clear any stale
        // carry in parallel with (and independently of) the busy bit.
        residue_carry <= (finish && residue_sum[4]) ||
                         (count_busy && residue_carry && active);

        phase_advance <= finish && clock_level;
        phase_clock_level <= clock_level;

        if (!datapath_ready) begin
            phase_code <= 0;
            phase_low <= 1'b0;
        end else if (phase_advance) begin
            phase_code <= {phase_code[2:0], !phase_code[3]};
            phase_low <= !phase_low;
        end
    end

    // Give the DDR data flops and selector one small local clock branch.
    // Their relative phases depend on a bounded local path, not CTS skew
    // between a global clock pin and an early unbuffered selector.
    (* keep = 1 *) wire oddr_word_clock;
    (* keep = 1 *) wire oddr_first, oddr_high, oddr_low;
    wire oddr_first_next = raw_ready && (clock_level ^ (finish && !residue_low[3]));
    always @(posedge raw_clock) begin
        if (!raw_ready)
            clock_level <= 1'b0;
        else
            clock_level <= clock_level ^ finish;
    end
    wire clock_interpolated;
`ifdef SYNTHESIS
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__clkbuf_8 oddr_word_driver (
        .I(raw_clock), .Z(oddr_word_clock)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dffq_1 oddr_first_ff (
        .CLK(oddr_word_clock), .D(oddr_first_next), .Q(oddr_first)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dffnq_2 oddr_high_ff (
        .CLKN(oddr_word_clock), .D(oddr_first), .Q(oddr_high)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__dffq_2 oddr_low_ff (
        .CLK(oddr_word_clock), .D(clock_level), .Q(oddr_low)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__mux2_1 pll_phase_mux (
        .I0(oddr_low), .I1(oddr_high), .S(oddr_word_clock), .Z(clock_interpolated)
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__clkbuf_2 pll_output_driver (
        .I(clock_interpolated), .Z(clk_pll)
    );
`else
    reg first_value, high_value, low_value;
    assign oddr_word_clock = raw_clock;
    always @(posedge oddr_word_clock) begin
        first_value <= oddr_first_next;
        low_value <= clock_level;
    end
    always @(negedge oddr_word_clock)
        high_value <= oddr_first;
    assign oddr_first = first_value;
    assign oddr_high = high_value;
    assign oddr_low = low_value;
    assign clock_interpolated = oddr_word_clock ? oddr_high : oddr_low;
    assign clk_pll = clock_interpolated;
`endif

    (* keep = 1 *) wire gray_ready;
`ifdef SYNTHESIS
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__and2_4 gray_release_guard (
        .A1(raw_ready), .A2(datapath_ready), .Z(gray_ready)
    );
`else
    assign gray_ready = raw_ready && datapath_ready;
`endif

    // Advance reflected Gray code directly. Parity selects bit zero on
    // even steps and the bit above the least-significant one on odd steps.
    // The top-bit rule closes the 128-state cycle without a binary bank.
    (* keep = 1 *) reg [6:0] edge_gray;
    reg edge_parity;
    wire [6:0] gray_toggle;
    assign gray_toggle[0] = !edge_parity;
    assign gray_toggle[1] = edge_parity && edge_gray[0];
    assign gray_toggle[6] = edge_parity && !(|edge_gray[4:0]);
    genvar gray_bit;
    generate
        for (gray_bit = 2; gray_bit < 6; gray_bit = gray_bit + 1) begin : g_gray_toggle
            assign gray_toggle[gray_bit] = edge_parity &&
                edge_gray[gray_bit-1] && !(|edge_gray[gray_bit-2:0]);
        end
    endgenerate
    always @(posedge clk_pll or negedge gray_ready) begin
        if (!gray_ready) begin
            edge_parity <= 0;
            edge_gray <= 0;
        end else begin
            edge_parity <= !edge_parity;
            edge_gray <= edge_gray ^ gray_toggle;
        end
    end
    (* async_reg = "true", keep = 1 *) reg [6:0] gray_sync1, gray_sync2;
    (* async_reg = "true", keep = 1 *) reg phase_good_sync1, phase_good_sync2;
    always @(posedge clk_ref) begin
        gray_sync1 <= edge_gray;
        gray_sync2 <= gray_sync1;
        phase_good_sync1 <= phase_good_raw;
        phase_good_sync2 <= phase_good_sync1;
    end
    wire [6:0] gray_pairs = gray_sync2 ^ (gray_sync2 >> 1);
    wire [6:0] gray_quads = gray_pairs ^ (gray_pairs >> 2);
    wire [6:0] observed_edges = gray_quads ^ (gray_quads >> 4);

    reg [11:0] reference_cycles;
    reg [6:0] last_count;
    reg window_started, empty_window, frequency_good;
    reg [4:0] tracking_cycles;
    reg locked_state, failed_state;
    wire [6:0] edges = observed_edges - last_count;
    reg frequency_in_window;
    reg short_two, long_two;
    reg previous_short_two, previous_long_two;
    reg window_phase_veto;
    always @* begin
        case (mult_active)
            2'd1: begin
                frequency_in_window = edges == 15 || edges == 16 || edges == 17;
                short_two = edges == 14;
                long_two = edges == 18;
            end
            2'd2: begin
                frequency_in_window = edges == 31 || edges == 32 || edges == 33;
                short_two = edges == 30;
                long_two = edges == 34;
            end
            default: begin
                frequency_in_window = edges == 63 || edges == 64 || edges == 65;
                short_two = edges == 62;
                long_two = edges == 66;
            end
        endcase
    end

    wire window_update = &reference_cycles[2:0];
    // Once locked, a phase-good opposite ±2 pair is exactly on frequency
    // over 16 refs. Any phase veto breaks the pair; do not reuse either end.
    wire endpoint_eligible = locked_state && window_started && !window_phase_veto && phase_good_sync2;
    wire cancel_endpoints = endpoint_eligible &&
                            ((short_two && previous_long_two) || (long_two && previous_short_two));
    wire frequency_accepted = window_started && (frequency_in_window || cancel_endpoints);
    wire qualified = (window_update ? frequency_accepted : frequency_good) && phase_good_sync2;
    assign locked = pll_enable && locked_state;
    assign failed = pll_enable && failed_state;
    // Supervision runs even when the ring or divider doesn't. Discard the
    // first synchronizer-fill window; thereafter use 8 refs, ±1 output edge.
    always @(posedge clk_ref) begin
        if (!pll_enable) begin
            reference_cycles <= 0;
            last_count <= 0;
            window_started <= 0;
            empty_window <= 0;
            frequency_good <= 0;
            window_phase_veto <= 0;
            previous_short_two <= 0;
            previous_long_two <= 0;
            tracking_cycles <= 0;
            locked_state <= 0;
            failed_state <= 0;
        end else if (!failed_state) begin
            reference_cycles <= reference_cycles + 1'b1;
            if (window_update) begin
                last_count <= observed_edges;
                window_started <= 1'b1;
                empty_window <= window_started && edges == 0;
                frequency_good <= frequency_accepted;
                window_phase_veto <= 0;
                previous_short_two <= endpoint_eligible && !cancel_endpoints && short_two;
                previous_long_two <= endpoint_eligible && !cancel_endpoints && long_two;
            end else if (!phase_good_sync2) begin
                window_phase_veto <= 1;
            end

            if ((window_update && empty_window && edges == 0) ||
                (!locked_state && &reference_cycles)) begin
                locked_state <= 1'b0;
                failed_state <= 1'b1;
            end else if (qualified) begin
                if (locked_state)
                    tracking_cycles <= 0;
                else if (&tracking_cycles) begin
                    locked_state <= 1'b1;
                    tracking_cycles <= 0;
                end else
                    tracking_cycles <= tracking_cycles + 1'b1;
            end else if (!locked_state)
                tracking_cycles <= 0;
            else if (tracking_cycles == 5'd15) begin
                locked_state <= 1'b0;
                failed_state <= 1'b1;
            end else
                tracking_cycles <= tracking_cycles + 1'b1;
        end
    end
endmodule

`default_nettype wire
