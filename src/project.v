/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// SPI and supervision remain on clk even if the PLL clock fails.
module tt_um_justinong_pwm_controller #(
    parameter PWM_WIDTH = 16,
    parameter FRAC_WIDTH = 4,
    parameter ENABLE_TICK_DIV = 0,
    parameter NUM_CHANNELS = 1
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
        PWM_WIDTH | (FRAC_WIDTH << 6) | (NUM_CHANNELS << 10) |
        (3 << 14) | (1 << 17) | (ENABLE_TICK_DIV << 18);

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
    reg [4:0] clock_config;
    reg pll_enable, pll_selected, pll_fault;
    reg [2:0] clock_state;
    reg [2:0] drain_cycles;
    wire pll_clk, pll_locked, pll_failed;
    wire pwm_clk;
    wire selected_clock;
`ifdef SYNTHESIS
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__mux2_2 clock_source_mux (
        .I0(clk), .I1(pll_clk), .S(pll_selected), .Z(selected_clock)
    );
`else
    assign selected_clock = pll_selected ? pll_clk : clk;
`endif
    assign pwm_clk = selected_clock;
    pwm_pll pll (
        .clk_ref(clk), .rst_n(ref_reset_n), .enable(pll_enable),
        .mult(clock_config[3:1]), .clk_pll(pll_clk),
        .locked(pll_locked), .failed(pll_failed)
    );
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            bypass_sync <= 0;
            bypass_previous <= 0;
        end else begin
            bypass_sync <= {bypass_sync[0], ui_in[3]};
            bypass_previous <= bypass_sync[1];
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
    wire [NUM_CHANNELS*DUTY_WIDTH-1:0] duty_bus;
    reg running, pending;
    wire [NUM_CHANNELS-1:0] pwm;
    wire command_write = write_strobe && register_select[2];
    wire clock_write = write_strobe && register_select[3];
    wire fault_event = pll_enable && pll_failed;
    wire stop = bypass_asserted || fault_event || clock_write ||
        (command_write && write_data[1]);

    // Isolation precedes mux changes by a complete reference cycle. Neither
    // source needs to acknowledge switching, including a DCO stuck high.
    localparam IDLE = 0, ISOLATE = 1, DISABLE = 2, CONFIGURE = 3,
               ACQUIRE = 4, SETTLE = 5, DRAIN = 6;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            clock_config <= 5'b00001;
            clock_busy <= 0;
            clock_state <= IDLE;
            pll_enable <= 0;
            pll_selected <= 0;
            pll_fault <= 0;
            drain_cycles <= 0;
        end else begin
            if (command_write && write_data[3])
                pll_fault <= 0;
            if (bypass_asserted || (fault_event &&
                clock_state != ISOLATE && clock_state != DISABLE)) begin
                clock_config <= {clock_config[4], 4'b0001};
                clock_busy <= 1;
                clock_state <= ISOLATE;
                if (fault_event)
                    pll_fault <= 1;
            end else if (clock_write) begin
                clock_config <= bypass_sync[1] ?
                    {write_data[4], 4'b0001} : write_data[4:0];
                clock_busy <= 1;
                clock_state <= ISOLATE;
            end else case (clock_state)
                ISOLATE: begin
                    pll_selected <= 0;
                    clock_state <= DISABLE;
                end
                DISABLE: begin
                    pll_enable <= 0;
                    drain_cycles <= 7;
                    clock_state <= DRAIN;
                end
                DRAIN: begin
                    // Let the disabled ring's delay chain settle before a
                    // fresh enable; no stale high level may become an edge.
                    if (drain_cycles == 0)
                        clock_state <= CONFIGURE;
                    else
                        drain_cycles <= drain_cycles - 1'b1;
                end
                CONFIGURE: begin
                    if (clock_config[0] || bypass_sync[1]) begin
                        clock_busy <= 0;
                        clock_state <= IDLE;
                    end else begin
                        pll_enable <= 1;
                        clock_state <= ACQUIRE;
                    end
                end
                ACQUIRE: if (pll_locked) begin
                    pll_selected <= 1;
                    clock_state <= SETTLE;
                end
                SETTLE: begin
                    clock_busy <= 0;
                    clock_state <= IDLE;
                end
                default: clock_state <= IDLE;
            endcase
        end
    end

    // Bundled-data toggle handshake. The host holds shadows until the returned
    // acknowledgement; STOP resets both sides without waiting for PWM clocks.
    reg pwm_release, request;
    wire transfer_reset_n = ref_reset_n && pwm_release;
    (* async_reg = "true" *) reg [1:0] pwm_reset_sync;
    always @(posedge pwm_clk or negedge transfer_reset_n) begin
        if (!transfer_reset_n)
            pwm_reset_sync <= 0;
        else
            pwm_reset_sync <= {pwm_reset_sync[0], 1'b1};
    end
    wire pwm_reset_n = pwm_reset_sync[1];
    (* async_reg = "true" *) reg [1:0] req_sync;
    (* async_reg = "true" *) reg [1:0] ack_sync;
    reg request_seen, acknowledge, transfer_active;
    wire core_running, core_pending;
    wire request_event = req_sync[1] != request_seen;
    always @(posedge pwm_clk or negedge pwm_reset_n) begin
        if (!pwm_reset_n) begin
            req_sync <= 0;
            request_seen <= 0;
            acknowledge <= 0;
            transfer_active <= 0;
        end else begin
            req_sync <= {req_sync[0], request};
            if (request_event) begin
                request_seen <= req_sync[1];
                transfer_active <= 1;
            end else if (transfer_active && !core_pending) begin
                acknowledge <= request_seen;
                transfer_active <= 0;
            end
        end
    end
    always @(posedge clk or negedge transfer_reset_n) begin
        if (!transfer_reset_n)
            ack_sync <= 0;
        else
            ack_sync <= {ack_sync[0], acknowledge};
    end
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            pwm_release <= 0;
            request <= 0;
            running <= 0;
            pending <= 0;
        end else if (stop) begin
            pwm_release <= 0;
            request <= 0;
            running <= 0;
            pending <= 0;
        end else if (command_write && (write_data[0] || write_data[2])) begin
            pwm_release <= 1;
            request <= !request;
            pending <= 1;
        end else if (pending && ack_sync[1] == request) begin
            pending <= 0;
            running <= 1;
        end
    end

    pwm_core #(
        .PWM_WIDTH(PWM_WIDTH), .FRAC_WIDTH(FRAC_WIDTH),
        .ENABLE_TICK_DIV(ENABLE_TICK_DIV), .NUM_CHANNELS(NUM_CHANNELS)
    ) core (
        .clk(pwm_clk), .rst_n(pwm_reset_n),
        .start(request_event && !core_running),
        .stop(1'b0), .commit(request_event && core_running),
        .period_shadow(period_shadow), .duty_shadow(duty_bus),
        .full_shadow(full_shadow), .depth_shadow({{(4-DEPTH_WIDTH){1'b0}}, depth_shadow}),
        .tick_exp(tick_exp), .running(core_running), .pending(core_pending), .pwm(pwm)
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
            for (i = 0; i < NUM_CHANNELS; i = i + 1)
                duty_shadow[i] <= 0;
        end else if (write_strobe) begin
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
            ({24'b0, bypass_sync[1], clock_busy, 1'b0, pll_fault, pending,
              !pll_selected, (pll_locked && pll_selected), running} &
             {32{register_select[1]}}) |
            ({27'b0, clock_config} & {32{register_select[3]}}) |
            ({{(32-PWM_WIDTH){1'b0}}, period_shadow} & {32{register_select[4]}}) |
            ({{(32-NUM_CHANNELS){1'b0}}, full_shadow} & {32{register_select[5]}}) |
            (CAPABILITIES & {32{register_select[6]}}) |
            ({{(32-DEPTH_WIDTH){1'b0}}, depth_shadow} & {32{register_select[7]}}) |
            ({29'b0, tick_exp} & {32{register_select[8]}}) |
            {{(32-DUTY_WIDTH){1'b0}}, duty_read};
    end

    // Diagnostic only: blank the selected clock during every transition.
    reg monitor_active;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n)
            monitor_active <= 1'b0;
        else
            monitor_active <= clock_config[4] && !clock_busy && !stop;
    end
    wire monitor_clock = pwm_clk && monitor_active && reset_n;
    wire lock_status = pll_locked && pll_selected && reset_n && ref_reset_n;
`ifdef SYNTHESIS
    // Clock nets are excluded from ordinary resizer slew repair. Explicit
    // GF180 drive strength meets the external load; RTL models its buffer.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 clock_monitor_driver (
        .I(monitor_clock), .Z(uio_out[2])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 lock_status_driver (
        .I(lock_status), .Z(uio_out[1])
    );
`else
    assign uio_out[2] = monitor_clock;
    assign uio_out[1] = lock_status;
`endif

    assign uo_out = {{(8-NUM_CHANNELS){1'b0}}, pwm} &
                    {8{reset_n && pwm_release && pwm_reset_n}};
    assign uio_out[7:3] = {3'b0, (pll_fault && reset_n && ref_reset_n),
                         (pending && reset_n && ref_reset_n)};
    assign uio_out[0] = miso && reset_n && ref_reset_n;
    assign uio_oe = {3'b0, 4'b1111, (!ui_in[2] && ref_reset_n)} &
                   {8{reset_n}};

    wire _unused = &{uio_in, ui_in[7:4], write_data, 1'b0};
endmodule
