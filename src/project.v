/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// Reference-only implementation: all state is clocked by clk, not SPI SCLK.
module tt_um_justinong_pwm_controller #(
    parameter PWM_WIDTH = 16,
    parameter FRAC_WIDTH = 4,
    parameter ENABLE_TICK_DIV = 1,
    parameter NUM_CHANNELS = 2
) (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
    localparam DUTY_WIDTH = PWM_WIDTH + FRAC_WIDTH;
    localparam DEPTH_WIDTH = FRAC_WIDTH > 0 ? $clog2(FRAC_WIDTH + 1) : 1;
    localparam [PWM_WIDTH-1:0] RESET_PERIOD =
        {PWM_WIDTH{1'b1}} >> (PWM_WIDTH > 8 ? PWM_WIDTH-8 : 0);
    localparam [31:0] CAPABILITIES =
        PWM_WIDTH | (FRAC_WIDTH << 6) | (NUM_CHANNELS << 10) | (ENABLE_TICK_DIV << 18);

    wire reset_n = rst_n && ena;
    (* async_reg = "true" *) reg [1:0] reset_sync;
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n)
            reset_sync <= 0;
        else
            reset_sync <= {reset_sync[0], 1'b1};
    end
    wire ref_reset_n = reset_sync[1];

    (* async_reg = "true" *) reg [1:0] bypass_sync;
    reg bypass_previous;
    wire bypass_asserted = bypass_sync[1] && !bypass_previous;
    reg clock_busy;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            bypass_sync <= 0;
            bypass_previous <= 0;
            clock_busy <= 0;
        end else begin
            bypass_sync <= {bypass_sync[0], ui_in[3]};
            bypass_previous <= bypass_sync[1];
            clock_busy <= bypass_asserted;
        end
    end

    wire [6:0] address;
    wire write_strobe;
    wire [31:0] write_data;
    reg [31:0] read_data;
    wire miso;
    pwm_spi_slave spi (
        .clk(clk), .rst_n(ref_reset_n),
        .sclk(ui_in[0]), .mosi(ui_in[1]), .cs_n(ui_in[2]),
        .miso(miso), .reg_address(address),
        .write_strobe(write_strobe), .write_data(write_data),
        .read_data(read_data)
    );

    // Header decoding settles many reference clocks before payload completion.
    // Register it so address shifting cannot feed the PWM stop/load critical path.
    reg [8:0] register_select;
    reg [NUM_CHANNELS-1:0] duty_select;
    integer decode_index;
    always @(posedge clk) begin
        for (decode_index = 0; decode_index < 9; decode_index = decode_index + 1)
            register_select[decode_index] <= address == decode_index[6:0];
        for (decode_index = 0; decode_index < NUM_CHANNELS; decode_index = decode_index + 1)
            duty_select[decode_index] <= address == 7'h10 + decode_index[6:0];
    end

    reg [PWM_WIDTH-1:0] period_shadow;
    reg [DUTY_WIDTH-1:0] duty_shadow [0:NUM_CHANNELS-1];
    reg [NUM_CHANNELS-1:0] full_shadow;
    reg [DEPTH_WIDTH-1:0] depth_shadow;
    reg [2:0] tick_exp;
    reg monitor_enable;
    wire [NUM_CHANNELS*DUTY_WIDTH-1:0] duty_bus;
    wire running, pending;
    wire [NUM_CHANNELS-1:0] pwm;
    wire command_write = write_strobe && register_select[2];
    wire clock_write = write_strobe && register_select[3];
    wire stop = bypass_asserted || clock_write ||
        (command_write && write_data[1]);

    pwm_core #(
        .PWM_WIDTH(PWM_WIDTH), .FRAC_WIDTH(FRAC_WIDTH),
        .ENABLE_TICK_DIV(ENABLE_TICK_DIV), .NUM_CHANNELS(NUM_CHANNELS)
    ) core (
        .clk(clk), .rst_n(ref_reset_n),
        .start(command_write && write_data[0]),
        .stop(stop), .commit(command_write && write_data[2]),
        .period_shadow(period_shadow), .duty_shadow(duty_bus),
        .full_shadow(full_shadow), .depth_shadow({{(4-DEPTH_WIDTH){1'b0}}, depth_shadow}),
        .tick_exp(tick_exp), .running(running), .pending(pending), .pwm(pwm)
    );
    genvar channel;
    generate
        for (channel = 0; channel < NUM_CHANNELS; channel = channel + 1) begin : g_duty_bus
            assign duty_bus[channel*DUTY_WIDTH +: DUTY_WIDTH] =
                duty_shadow[channel];
        end
    endgenerate

    integer i;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            period_shadow <= RESET_PERIOD;
            full_shadow <= 0;
            depth_shadow <= 0;
            tick_exp <= 0;
            monitor_enable <= 0;
            for (i = 0; i < NUM_CHANNELS; i = i + 1)
                duty_shadow[i] <= 0;
        end else if (write_strobe) begin
            if (register_select[3])
                monitor_enable <= write_data[4];
            if (register_select[4])
                period_shadow <= write_data[PWM_WIDTH-1:0];
            if (register_select[5])
                full_shadow <= write_data[NUM_CHANNELS-1:0];
            if (register_select[7])
                depth_shadow <= write_data[DEPTH_WIDTH-1:0];
            if (register_select[8])
                tick_exp <= ENABLE_TICK_DIV != 0 ? write_data[2:0] : 3'b0;
            for (i = 0; i < NUM_CHANNELS; i = i + 1)
                if (duty_select[i])
                    duty_shadow[i] <= write_data[DUTY_WIDTH-1:0];
        end
    end

    integer read_channel;
    reg [DUTY_WIDTH-1:0] duty_read;
    always @* begin
        duty_read = 0;
        for (read_channel = 0; read_channel < NUM_CHANNELS; read_channel = read_channel + 1)
            duty_read = duty_read | (duty_shadow[read_channel] &
                {DUTY_WIDTH{duty_select[read_channel]}});
    end

    always @* begin
        read_data = (32'h50574d38 & {32{register_select[0]}}) |
            ({24'b0, bypass_sync[1], clock_busy, 2'b0, pending, 1'b1, 1'b0, running} &
             {32{register_select[1]}}) |
            ({27'b0, monitor_enable, 4'b0001} & {32{register_select[3]}}) |
            ({{(32-PWM_WIDTH){1'b0}}, period_shadow} & {32{register_select[4]}}) |
            ({{(32-NUM_CHANNELS){1'b0}}, full_shadow} & {32{register_select[5]}}) |
            (CAPABILITIES & {32{register_select[6]}}) |
            ({{(32-DEPTH_WIDTH){1'b0}}, depth_shadow} & {32{register_select[7]}}) |
            ({29'b0, tick_exp} & {32{register_select[8]}}) |
            {{(32-DUTY_WIDTH){1'b0}}, duty_read};
    end

    // Predict CLOCK_BUSY's next value rather than driving the monitor through
    // the high-fanout reset/control trees. This also blanks bypass transitions.
    reg monitor_active;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n)
            monitor_active <= 1'b0;
        else
            monitor_active <= monitor_enable && !bypass_asserted;
    end
    wire monitor_clock = clk && monitor_active && reset_n;
`ifdef SYNTHESIS
    // Clock nets are excluded from ordinary resizer slew repair. Explicit
    // GF180 drive strength meets the external load; RTL models its buffer.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 clock_monitor_driver (
        .I(monitor_clock), .Z(uio_out[2])
    );
`else
    assign uio_out[2] = monitor_clock;
`endif

    assign uo_out = {{(8-NUM_CHANNELS){1'b0}}, pwm} & {8{reset_n && ref_reset_n}};
    assign uio_out[7:3] = {4'b0, (pending && reset_n && ref_reset_n)};
    assign uio_out[1:0] = {1'b0, (miso && reset_n && ref_reset_n)};
    assign uio_oe = {3'b0, 4'b1111, (!ui_in[2] && ref_reset_n)} &
                   {8{reset_n}};

    wire _unused = &{uio_in, ui_in[7:4], write_data, 1'b0};
endmodule
