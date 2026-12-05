/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// Selected-clock PWM engine. Shadow data stays stable until acknowledgement.
module pwm_core #(
    parameter PWM_WIDTH = 12,
    parameter FRAC_WIDTH = 3
) (
    input wire clk,
    input wire rst_n,
    input wire start,
    input wire stop,
    input wire commit,
    input wire [PWM_WIDTH-1:0] period_shadow,
    input wire [PWM_WIDTH+FRAC_WIDTH-1:0] duty_shadow,
    input wire [3:0] depth_shadow,
    output reg running,
    output reg pending,
    output wire pwm
);
    localparam DUTY_WIDTH = PWM_WIDTH + FRAC_WIDTH;
    localparam PHASE_WIDTH = FRAC_WIDTH > 0 ? FRAC_WIDTH : 1;
    localparam COUNTER_GROUPS = (PWM_WIDTH + 3) / 4;

    reg start_pending;
    reg [PWM_WIDTH-1:0] counter;
    reg at_period_top;
    // Compare the current count with predecremented thresholds: increment
    // carry must not feed the period/duty equality trees on every PWM edge.
    reg [PWM_WIDTH-1:0] period_active;
    wire [PWM_WIDTH-1:0] period_preceding;
    assign period_preceding[0] = ~period_shadow[0];
    reg [PHASE_WIDTH-1:0] fraction_mask_active;
    wire [PWM_WIDTH-1:0] next_counter;
    wire [COUNTER_GROUPS-1:0] counter_carry;
    assign counter_carry[0] = 1'b1;
    assign next_counter[0] = ~counter[0];
    genvar counter_bit;
    generate
        for (counter_bit = 1; counter_bit < PWM_WIDTH;
             counter_bit = counter_bit + 1) begin : g_counter_carry
            assign period_preceding[counter_bit] =
                period_shadow[counter_bit] ^ ~(|period_shadow[counter_bit-1:0]);
            if (counter_bit % 4 == 0) begin : g_group_first
                assign next_counter[counter_bit] =
                    counter[counter_bit] ^ counter_carry[counter_bit/4];
            end else begin : g_group_rest
                assign next_counter[counter_bit] = counter[counter_bit] ^
                    (counter_carry[counter_bit/4] &&
                     (&counter[(counter_bit/4)*4 +: counter_bit%4]));
            end
        end
        if (COUNTER_GROUPS > 1) begin : g_group_predict
            // Each registered carry equals AND(current lower count bits).
            // Predict it from the terminal-minus-one pattern, without routing
            // the current increment carry through the whole counter.
            (* keep = 1 *) wire [COUNTER_GROUPS-2:0] group_terminal;
            assign group_terminal[0] = (&counter[3:1]) && !counter[0];
            genvar group_index;
            for (group_index = 1; group_index < COUNTER_GROUPS-1;
                 group_index = group_index + 1) begin : g_terminal
                assign group_terminal[group_index] =
                    &counter[group_index*4 +: 4];
            end
            for (group_index = 1; group_index < COUNTER_GROUPS;
                 group_index = group_index + 1) begin : g_carry
                reg carry;
                assign counter_carry[group_index] = carry;
                always @(posedge clk) begin
                    if (stop || boundary)
                        carry <= 1'b0;
                    else if (running)
                        carry <= &group_terminal[group_index-1:0];
                end
            end
        end
    endgenerate
    wire rollover = at_period_top;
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
        if (FRAC_WIDTH > 0) begin : g_dither
            reg [FRAC_WIDTH-1:0] phase;
            genvar mask_bit;
            for (mask_bit = 0; mask_bit < FRAC_WIDTH;
                 mask_bit = mask_bit + 1) begin : g_mask_decode
                assign fraction_mask_shadow[mask_bit] =
                    (depth_shadow > (FRAC_WIDTH - 1 - mask_bit)) &&
                    (depth_shadow <= FRAC_WIDTH);
            end
            assign next_phase = phase + 1'b1;
            always @(posedge clk) begin
                if (stop || start_pending)
                    phase <= 0;
                else if (rollover)
                    phase <= next_phase;
            end
        end else begin : g_no_dither
            assign next_phase = 0;
            assign fraction_mask_shadow = 0;
        end
    endgenerate

    // START seeds private timebase state before running/output can become valid.
    // Held reset must clear control/outputs, not these unobservable data flops.
    always @(posedge clk) begin
        if (stop || boundary)
            counter <= 0;
        else if (running)
            counter <= next_counter;
        // Only this predictor needs idle qualification. Keeping running out
        // of rollover removes it from the wide active-bank load critical path.
        if (stop || (!running && !start_pending))
            at_period_top <= 0;
        else if (boundary)
            at_period_top <= pending ? (period_shadow == 0) : (&period_active);
        else
            at_period_top <= counter == period_active;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            running <= 0;
            pending <= 0;
            start_pending <= 0;
        end else if (stop) begin
            running <= 0;
            pending <= 0;
            start_pending <= 0;
        end else begin
            if (start) begin
                pending <= 1;
                start_pending <= 1;
            end else if (commit) begin
                pending <= 1;
            end
            if (boundary) begin
                if (load_config)
                    pending <= 0;
                if (start_pending) begin
                    start_pending <= 0;
                    running <= 1;
                end
            end
        end
    end

    // START always loads the complete active bank before it can affect outputs.
    // STOP cancels its use, so wide active registers need neither reset nor clear.
    always @(posedge clk) begin
        if (load_config && !stop) begin
            period_active <= period_preceding;
            fraction_mask_active <= fraction_mask_shadow;
        end
    end

    reg [DUTY_WIDTH-1:0] duty_active;
    reg full_active;
    reg extra_active;
    reg output_active;
    reg at_threshold;
    wire upcoming_nonzero = pending ?
        (duty_shadow[FRAC_WIDTH +: PWM_WIDTH] != 0) :
        !(&duty_active[FRAC_WIDTH +: PWM_WIDTH]);
    wire full_shadow_value = &duty_shadow;
    wire upcoming_full = pending ? full_shadow_value : full_active;
    wire [PWM_WIDTH-1:0] integer_duty = duty_active[FRAC_WIDTH +: PWM_WIDTH];
    wire threshold_match = counter == integer_duty;
    wire [PWM_WIDTH-1:0] duty_preceding;
    assign duty_preceding[0] = ~duty_shadow[FRAC_WIDTH];
    wire upcoming_extra;
    genvar bit_index;
    generate
        for (bit_index = 1; bit_index < PWM_WIDTH;
             bit_index = bit_index + 1) begin : g_duty_preceding
            assign duty_preceding[bit_index] =
                duty_shadow[FRAC_WIDTH+bit_index] ^
                ~(|duty_shadow[FRAC_WIDTH +: bit_index]);
        end
        if (FRAC_WIDTH > 0) begin : g_fraction
            wire [FRAC_WIDTH-1:0] reversed_phase;
            wire [FRAC_WIDTH-1:0] fraction = pending ?
                duty_shadow[FRAC_WIDTH-1:0] : duty_active[FRAC_WIDTH-1:0];
            for (bit_index = 0; bit_index < FRAC_WIDTH;
                 bit_index = bit_index + 1) begin : g_reverse
                assign reversed_phase[bit_index] =
                    upcoming_phase[FRAC_WIDTH-1-bit_index];
            end
            assign upcoming_extra = (fraction & fraction_mask) >
                (reversed_phase & fraction_mask);
            always @(posedge clk) begin
                if (load_config && !stop)
                    duty_active[FRAC_WIDTH-1:0] <= duty_shadow[FRAC_WIDTH-1:0];
            end
        end else begin : g_integer_only
            assign upcoming_extra = 1'b0;
        end
    endgenerate

    always @(posedge clk) begin
        if (load_config && !stop) begin
            duty_active[FRAC_WIDTH +: PWM_WIDTH] <= duty_preceding;
            full_active <= full_shadow_value;
        end
    end

    // Delay the equality comparator by one tick for a fractional extension.
    // Seed I=0 at the boundary for one-tick pulses. Rollover wins over clearing,
    // so I+extra saturates without overflow. START seeds comparator/dither data.
    always @(posedge clk) begin
        if (boundary && !stop) begin
            extra_active <= upcoming_extra;
            at_threshold <= !upcoming_nonzero;
        end else if (running && !stop) begin
            at_threshold <= threshold_match;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            output_active <= 0;
        end else if (stop) begin
            output_active <= 0;
        end else if (boundary) begin
            output_active <= upcoming_full || upcoming_nonzero || upcoming_extra;
        end else if (running) begin
            if (!full_active && (extra_active ? at_threshold : threshold_match))
                output_active <= 0;
        end
    end
    assign pwm = output_active;
endmodule
