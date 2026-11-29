/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// Reference-clock PWM engine. Shadow data stays stable while pending is high.
module pwm_core #(
    parameter PWM_WIDTH = 16,
    parameter FRAC_WIDTH = 4,
    parameter ENABLE_TICK_DIV = 1
) (
    input wire clk,
    input wire rst_n,
    input wire start,
    input wire stop,
    input wire commit,
    input wire [PWM_WIDTH-1:0] period_shadow,
    input wire [8*(PWM_WIDTH+FRAC_WIDTH)-1:0] duty_shadow,
    input wire [7:0] full_shadow,
    input wire [3:0] depth_shadow,
    input wire [2:0] tick_exp,
    output reg running,
    output reg pending,
    output wire [7:0] pwm
);
    localparam DUTY_WIDTH = PWM_WIDTH + FRAC_WIDTH;
    localparam PHASE_WIDTH = FRAC_WIDTH > 0 ? FRAC_WIDTH : 1;
    localparam [PWM_WIDTH-1:0] RESET_PERIOD =
        {PWM_WIDTH{1'b1}} >> (PWM_WIDTH > 8 ? PWM_WIDTH-8 : 0);

    reg start_pending;
    reg [PWM_WIDTH-1:0] counter;
    reg [PWM_WIDTH-1:0] period_active;
    reg [3:0] depth_active;
    wire [PWM_WIDTH-1:0] next_counter = counter + 1'b1;
    wire tick;
    wire rollover = running && tick && (counter == period_active);
    wire boundary = start_pending || rollover;
    wire load_config = pending && boundary;
    wire [3:0] upcoming_depth = pending ? depth_shadow : depth_active;
    wire [PHASE_WIDTH-1:0] next_phase;
    wire [PHASE_WIDTH-1:0] upcoming_phase = start_pending ?
        {PHASE_WIDTH{1'b0}} : next_phase;

    generate
        if (ENABLE_TICK_DIV != 0) begin : g_tick_divider
            reg [6:0] phase;
            wire [6:0] terminal = 7'h7f >> (3'd7 - tick_exp);
            assign tick = phase == terminal;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    phase <= 0;
                else if (stop || !running || tick)
                    phase <= 0;
                else
                    phase <= phase + 1'b1;
            end
        end else begin : g_no_tick_divider
            assign tick = 1'b1;
        end
        if (FRAC_WIDTH > 0) begin : g_dither
            reg [FRAC_WIDTH-1:0] phase;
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
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            running <= 0;
            pending <= 0;
            start_pending <= 0;
            counter <= 0;
            period_active <= RESET_PERIOD;
            depth_active <= 0;
        end else if (stop) begin
            running <= 0;
            pending <= 0;
            start_pending <= 0;
            counter <= 0;
            period_active <= RESET_PERIOD;
            depth_active <= 0;
        end else begin
            if (start) begin
                pending <= 1;
                start_pending <= 1;
            end else if (commit) begin
                pending <= 1;
            end
            if (boundary) begin
                counter <= 0;
                if (load_config) begin
                    period_active <= period_shadow;
                    depth_active <= depth_shadow;
                    pending <= 0;
                end
                if (start_pending) begin
                    start_pending <= 0;
                    running <= 1;
                end
            end else if (running && tick) begin
                counter <= next_counter;
            end
        end
    end

    genvar ch, bit_index;
    generate
        for (ch = 0; ch < 8; ch = ch + 1) begin : g_channel
            reg [DUTY_WIDTH-1:0] duty_active;
            reg full_active;
            reg extra_active;
            reg output_active;
            wire [DUTY_WIDTH-1:0] shadow =
                duty_shadow[ch*DUTY_WIDTH +: DUTY_WIDTH];
            wire [DUTY_WIDTH-1:0] upcoming_duty =
                pending ? shadow : duty_active;
            wire upcoming_full = pending ? full_shadow[ch] : full_active;
            wire [PWM_WIDTH-1:0] integer_duty = duty_active[FRAC_WIDTH +: PWM_WIDTH];
            wire [PWM_WIDTH-1:0] upcoming_integer = upcoming_duty[FRAC_WIDTH +: PWM_WIDTH];
            wire upcoming_extra;
            if (FRAC_WIDTH > 0) begin : g_fraction
                wire [FRAC_WIDTH-1:0] reversed_phase;
                wire [FRAC_WIDTH-1:0] fraction = upcoming_duty[FRAC_WIDTH-1:0];
                for (bit_index = 0; bit_index < FRAC_WIDTH;
                     bit_index = bit_index + 1) begin : g_reverse
                    assign reversed_phase[bit_index] =
                        upcoming_phase[FRAC_WIDTH-1-bit_index];
                end
                assign upcoming_extra = (upcoming_depth != 0) &&
                    ((fraction >> (FRAC_WIDTH - upcoming_depth)) >
                     (reversed_phase >> (FRAC_WIDTH - upcoming_depth)));
            end else begin : g_integer_only
                assign upcoming_extra = 1'b0;
            end

            // Equality clearing avoids a per-channel full-width adder. With an
            // extension, clear one tick after C == I. Rollover has priority,
            // naturally saturating I+extra at P, even at the counter maximum.
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    duty_active <= 0;
                    full_active <= 0;
                    extra_active <= 0;
                    output_active <= 0;
                end else if (stop) begin
                    duty_active <= 0;
                    full_active <= 0;
                    extra_active <= 0;
                    output_active <= 0;
                end else if (boundary) begin
                    if (load_config) begin
                        duty_active <= shadow;
                        full_active <= full_shadow[ch];
                    end
                    extra_active <= upcoming_extra;
                    output_active <= upcoming_full ||
                        (upcoming_integer != 0) || upcoming_extra;
                end else if (running && tick && !full_active) begin
                    if (extra_active ? (counter == integer_duty) :
                                       (next_counter == integer_duty))
                        output_active <= 0;
                end
            end
            assign pwm[ch] = output_active;
        end
    endgenerate
endmodule
