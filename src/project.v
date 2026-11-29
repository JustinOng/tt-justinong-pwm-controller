/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// Reference-only implementation: all state is clocked by clk, not SPI SCLK.
module tt_um_justinong_pwm_controller #(
    parameter PWM_WIDTH = 16,
    parameter FRAC_WIDTH = 4,
    parameter ENABLE_TICK_DIV = 1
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
    localparam [PWM_WIDTH-1:0] RESET_PERIOD =
        {PWM_WIDTH{1'b1}} >> (PWM_WIDTH > 8 ? PWM_WIDTH-8 : 0);
    localparam [31:0] CAPABILITIES =
        PWM_WIDTH | (FRAC_WIDTH << 6) | (8 << 10) | (ENABLE_TICK_DIV << 18);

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

    reg [PWM_WIDTH-1:0] period_shadow;
    reg [DUTY_WIDTH-1:0] duty_shadow [0:7];
    reg [7:0] full_shadow;
    reg [3:0] depth_shadow;
    reg [2:0] tick_exp;
    reg monitor_enable;
    wire [8*DUTY_WIDTH-1:0] duty_bus;
    wire running, pending;
    wire [7:0] pwm;
    wire command_write = write_strobe && address == 7'h02;
    wire clock_write = write_strobe && address == 7'h03;
    wire stop = bypass_asserted || clock_write ||
        (command_write && write_data[1]);

    pwm_core #(
        .PWM_WIDTH(PWM_WIDTH), .FRAC_WIDTH(FRAC_WIDTH),
        .ENABLE_TICK_DIV(ENABLE_TICK_DIV)
    ) core (
        .clk(clk), .rst_n(ref_reset_n),
        .start(command_write && write_data[0]),
        .stop(stop), .commit(command_write && write_data[2]),
        .period_shadow(period_shadow), .duty_shadow(duty_bus),
        .full_shadow(full_shadow), .depth_shadow(depth_shadow),
        .tick_exp(tick_exp), .running(running), .pending(pending), .pwm(pwm)
    );
    genvar channel;
    generate
        for (channel = 0; channel < 8; channel = channel + 1) begin : g_duty_bus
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
            for (i = 0; i < 8; i = i + 1)
                duty_shadow[i] <= 0;
        end else if (write_strobe) begin
            case (address)
                7'h03: monitor_enable <= write_data[4];
                7'h04: period_shadow <= write_data[PWM_WIDTH-1:0];
                7'h05: full_shadow <= write_data[7:0];
                7'h07: depth_shadow <= write_data[3:0];
                7'h08: tick_exp <= ENABLE_TICK_DIV != 0 ? write_data[2:0] : 3'b0;
                default: begin
                    if (address[6:3] == 4'b0010)
                        duty_shadow[address[2:0]] <= write_data[DUTY_WIDTH-1:0];
                end
            endcase
        end
    end

    always @* begin
        read_data = 0;
        case (address)
            7'h00: read_data = 32'h50574d38;
            7'h01: read_data = {24'b0, bypass_sync[1], clock_busy,
                               2'b0, pending, 1'b1, 1'b0, running};
            7'h03: read_data = {27'b0, monitor_enable, 4'b0001};
            7'h04: read_data = {{(32-PWM_WIDTH){1'b0}}, period_shadow};
            7'h05: read_data = {24'b0, full_shadow};
            7'h06: read_data = CAPABILITIES;
            7'h07: read_data = {28'b0, depth_shadow};
            7'h08: read_data = {29'b0, tick_exp};
            default: begin
                if (address[6:3] == 4'b0010)
                    read_data = {{(32-DUTY_WIDTH){1'b0}}, duty_shadow[address[2:0]]};
            end
        endcase
    end

    assign uo_out = pwm & {8{reset_n && ref_reset_n}};
    assign uio_out = {4'b0, pending,
                     (clk && monitor_enable && !clock_busy), 1'b0, miso} &
                    {8{reset_n && ref_reset_n}};
    assign uio_oe = {3'b0, 4'b1111, (!ui_in[2] && ref_reset_n)} &
                   {8{reset_n}};

    wire _unused = &{uio_in, ui_in[7:4], write_data, 1'b0};
endmodule
