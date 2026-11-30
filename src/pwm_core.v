/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// Reference-clock PWM engine. Shadow data stays stable while pending is high.
module pwm_core #(
    parameter PWM_WIDTH = 16,
    parameter FRAC_WIDTH = 4,
    parameter ENABLE_TICK_DIV = 1,
    parameter NUM_CHANNELS = 2
) (
    input wire clk,
    input wire rst_n,
    input wire start,
    input wire stop,
    input wire commit,
    input wire [PWM_WIDTH-1:0] period_shadow,
    input wire [NUM_CHANNELS*(PWM_WIDTH+FRAC_WIDTH)-1:0] duty_shadow,
    input wire [NUM_CHANNELS-1:0] full_shadow,
    input wire [3:0] depth_shadow,
    input wire [2:0] tick_exp,
    output reg running,
    output reg pending,
    output wire [NUM_CHANNELS-1:0] pwm
);
    localparam DUTY_WIDTH = PWM_WIDTH + FRAC_WIDTH;
    localparam PHASE_WIDTH = FRAC_WIDTH > 0 ? FRAC_WIDTH : 1;

    reg start_pending;
    reg [PWM_WIDTH-1:0] counter;
    reg at_period_top;
    reg [PWM_WIDTH-1:0] period_active;
    reg [PHASE_WIDTH-1:0] fraction_mask_active;
    wire [PWM_WIDTH-1:0] next_counter = counter + 1'b1;
    wire tick;
    wire rollover = running && tick && at_period_top;
    wire boundary = start_pending || rollover;
    wire load_config = pending && boundary;
    wire [PHASE_WIDTH-1:0] fraction_mask_shadow;
    wire [PHASE_WIDTH-1:0] next_phase;
    wire [PHASE_WIDTH-1:0] upcoming_phase = start_pending ?
        {PHASE_WIDTH{1'b0}} : next_phase;
    // Decode depth before bank selection; COMMIT must not feed shift arithmetic.
    wire [PHASE_WIDTH-1:0] fraction_mask = pending ?
        fraction_mask_shadow : fraction_mask_active;

    generate
        if (ENABLE_TICK_DIV != 0) begin : g_tick_divider
            reg [6:0] phase;
            reg tick_due;
            wire [6:0] next_divider_phase = phase + 1'b1;
            wire [6:0] terminal = 7'h7f >> (3'd7 - tick_exp);
            assign tick = tick_due;
            // Predict the next phase's terminal match. tick_exp is programmed
            // only while stopped; START still gets a full 2^Q-cycle first tick.
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    phase <= 0;
                    tick_due <= 1;
                end else if (stop || !running || tick) begin
                    phase <= 0;
                    tick_due <= tick_exp == 0;
                end else begin
                    phase <= next_divider_phase;
                    tick_due <= next_divider_phase == terminal;
                end
            end
        end else begin : g_no_tick_divider
            assign tick = 1'b1;
        end
        if (FRAC_WIDTH > 0) begin : g_dither
            reg [FRAC_WIDTH-1:0] phase;
            assign fraction_mask_shadow =
                {FRAC_WIDTH{1'b1}} << (FRAC_WIDTH - depth_shadow);
            assign next_phase = phase + 1'b1;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    phase <= 0;
                else if (stop || start_pending)
                    phase <= 0;
                else if (rollover)
                    phase <= next_phase;
            end
        end else begin : g_no_dither
            assign next_phase = 0;
            assign fraction_mask_shadow = 0;
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            running <= 0;
            pending <= 0;
            start_pending <= 0;
            counter <= 0;
            at_period_top <= 0;
        end else if (stop) begin
            running <= 0;
            pending <= 0;
            start_pending <= 0;
            counter <= 0;
            at_period_top <= 0;
        end else begin
            if (start) begin
                pending <= 1;
                start_pending <= 1;
            end else if (commit) begin
                pending <= 1;
            end
            if (boundary) begin
                counter <= 0;
                // Seed the new period while counter is reset to zero.
                at_period_top <= pending ? (period_shadow == 0) : (period_active == 0);
                if (load_config)
                    pending <= 0;
                if (start_pending) begin
                    start_pending <= 0;
                    running <= 1;
                end
            end else if (running && tick) begin
                counter <= next_counter;
                // Anticipate equality so the wide comparator does not feed
                // the high-fanout configuration-load enable in the same cycle.
                at_period_top <= next_counter == period_active;
            end
        end
    end

    // START always loads the complete active bank before it can affect outputs.
    // STOP cancels its use, so wide active registers need neither reset nor clear.
    always @(posedge clk) begin
        if (load_config && !stop) begin
            period_active <= period_shadow;
            fraction_mask_active <= fraction_mask_shadow;
        end
    end

    genvar ch, bit_index;
    generate
        for (ch = 0; ch < NUM_CHANNELS; ch = ch + 1) begin : g_channel
            reg [DUTY_WIDTH-1:0] duty_active;
            reg full_active;
            reg extra_active;
            reg output_active;
            reg at_threshold;
            wire [DUTY_WIDTH-1:0] shadow =
                duty_shadow[ch*DUTY_WIDTH +: DUTY_WIDTH];
            wire upcoming_nonzero = pending ?
                (shadow[FRAC_WIDTH +: PWM_WIDTH] != 0) :
                (duty_active[FRAC_WIDTH +: PWM_WIDTH] != 0);
            wire upcoming_full = pending ? full_shadow[ch] : full_active;
            wire [PWM_WIDTH-1:0] integer_duty = duty_active[FRAC_WIDTH +: PWM_WIDTH];
            wire threshold_match = next_counter == integer_duty;
            wire upcoming_extra;
            if (FRAC_WIDTH > 0) begin : g_fraction
                wire [FRAC_WIDTH-1:0] reversed_phase;
                wire [FRAC_WIDTH-1:0] fraction = pending ?
                    shadow[FRAC_WIDTH-1:0] : duty_active[FRAC_WIDTH-1:0];
                for (bit_index = 0; bit_index < FRAC_WIDTH;
                     bit_index = bit_index + 1) begin : g_reverse
                    assign reversed_phase[bit_index] =
                        upcoming_phase[FRAC_WIDTH-1-bit_index];
                end
                assign upcoming_extra = (fraction & fraction_mask) >
                    (reversed_phase & fraction_mask);
            end else begin : g_integer_only
                assign upcoming_extra = 1'b0;
            end

            always @(posedge clk) begin
                if (load_config && !stop) begin
                    duty_active <= shadow;
                    full_active <= full_shadow[ch];
                end
            end

            // One equality comparator per channel, delayed by one tick for a
            // fractional extension. Seed I=0 at the boundary for one-tick pulses.
            // Rollover wins over clearing, so I+extra saturates without overflow.
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    extra_active <= 0;
                    output_active <= 0;
                    at_threshold <= 0;
                end else if (stop) begin
                    extra_active <= 0;
                    output_active <= 0;
                    at_threshold <= 0;
                end else if (boundary) begin
                    extra_active <= upcoming_extra;
                    at_threshold <= !upcoming_nonzero;
                    output_active <= upcoming_full || upcoming_nonzero || upcoming_extra;
                end else if (running && tick) begin
                    at_threshold <= threshold_match;
                    if (!full_active && (extra_active ? at_threshold : threshold_match))
                        output_active <= 0;
                end
            end
            assign pwm[ch] = output_active;
        end
    endgenerate
endmodule
