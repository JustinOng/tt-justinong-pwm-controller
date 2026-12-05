/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// SPI and supervision remain on clk even if the PLL clock fails.
module tt_um_justinong_pwm_controller #(
    parameter PWM_WIDTH = 12,
    parameter FRAC_WIDTH = 3,
    parameter ENABLE_TICK_DIV = 0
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
        PWM_WIDTH | (FRAC_WIDTH << 6) | (1 << 10) |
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
    // Status uses eight mutable bits even when the PWM datapath is narrower.
    pwm_spi_slave #(.PAYLOAD_WIDTH(DUTY_WIDTH < 8 ? 8 : DUTY_WIDTH)) spi (
        .clk(clk), .rst_n(ref_reset_n),
        .sclk(ui_in[0]), .mosi(ui_in[1]), .cs_n(ui_in[2]),
        .miso(miso), .reg_address(address),
        .write_strobe(write_strobe), .write_data(write_data),
        .read_data(read_data)
    );

    // Address is stable throughout the 32-bit payload and write strobe.
    wire [8:0] register_select;
    genvar decode_index;
    for (decode_index = 0; decode_index < 9; decode_index = decode_index + 1) begin : g_address
        assign register_select[decode_index] = address == decode_index[6:0];
    end
    wire duty_select = address == 7'h10;

    reg [PWM_WIDTH-1:0] period_shadow;
    reg [DUTY_WIDTH-1:0] duty_shadow;
    reg full_shadow;
    reg [DEPTH_WIDTH-1:0] depth_shadow;
    reg [2:0] tick_exp;
    reg running, pending;
    wire pwm;
    wire command_write = write_strobe && register_select[2];
    // Even invalid host traffic must not reopen isolation or redirect recovery.
    wire clock_write = write_strobe && register_select[3] && !clock_busy;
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
            // Record a failure even if an earlier source change already
            // started isolation. The old PLL stays enabled until DISABLE.
            if (bypass_asserted || fault_event)
                clock_config <= {clock_config[4], 4'b0001};
            if (fault_event)
                pll_fault <= 1;
            else if (command_write && write_data[3])
                pll_fault <= 0;
            if (bypass_asserted || (fault_event &&
                clock_state != ISOLATE && clock_state != DISABLE)) begin
                clock_busy <= 1;
                clock_state <= ISOLATE;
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
        end else if (!clock_busy && command_write &&
                     (write_data[0] || write_data[2])) begin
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
        .ENABLE_TICK_DIV(ENABLE_TICK_DIV)
    ) core (
        .clk(pwm_clk), .rst_n(pwm_reset_n),
        .start(request_event && !core_running),
        .stop(1'b0), .commit(request_event && core_running),
        .period_shadow(period_shadow), .duty_shadow(duty_shadow),
        .full_shadow(full_shadow), .depth_shadow({{(4-DEPTH_WIDTH){1'b0}}, depth_shadow}),
        .tick_exp(tick_exp), .running(core_running), .pending(core_pending), .pwm(pwm)
    );

    // The two wide reference banks each share a write strobe. One low-phase
    // latch per bank replaces feedback muxes; reset is independent of clocks.
    wire period_write_clk, duty_write_clk;
    pwm_write_gate period_gate(clk, write_strobe && register_select[4], period_write_clk);
    pwm_write_gate duty_gate(clk, write_strobe && duty_select, duty_write_clk);
    always @(posedge period_write_clk or negedge ref_reset_n) begin
        if (!ref_reset_n) period_shadow <= RESET_PERIOD;
        else period_shadow <= write_data[PWM_WIDTH-1:0];
    end
    always @(posedge duty_write_clk or negedge ref_reset_n) begin
        if (!ref_reset_n) duty_shadow <= 0;
        else duty_shadow <= write_data[DUTY_WIDTH-1:0];
    end

    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            full_shadow <= 0;
            depth_shadow <= 0;
            tick_exp <= 0;
        end else if (write_strobe) begin
            if (register_select[5])
                full_shadow <= write_data[0];
            if (register_select[7])
                depth_shadow <= write_data[DEPTH_WIDTH-1:0];
            if (register_select[8])
                tick_exp <= ENABLE_TICK_DIV != 0 ? write_data[2:0] : 3'b0;
        end
    end

    always @* begin
        read_data = (32'h50574d38 & {32{register_select[0]}}) |
            ({24'b0, bypass_sync[1], clock_busy, 1'b0, pll_fault, pending,
              !pll_selected, (pll_locked && pll_selected), running} &
             {32{register_select[1]}}) |
            ({27'b0, clock_config} & {32{register_select[3]}}) |
            ({{(32-PWM_WIDTH){1'b0}}, period_shadow} & {32{register_select[4]}}) |
            ({31'b0, full_shadow} & {32{register_select[5]}}) |
            (CAPABILITIES & {32{register_select[6]}}) |
            ({{(32-DEPTH_WIDTH){1'b0}}, depth_shadow} & {32{register_select[7]}}) |
            ({29'b0, tick_exp} & {32{register_select[8]}}) |
            ({{(32-DUTY_WIDTH){1'b0}}, duty_shadow} & {32{duty_select}});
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
        .I(monitor_clock), .Z(uo_out[2])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 lock_status_driver (
        .I(lock_status), .Z(uo_out[1])
    );
`else
    assign uo_out[2] = monitor_clock;
    assign uo_out[1] = lock_status;
`endif

    assign uo_out[0] = pwm && reset_n && pwm_release && pwm_reset_n;
    assign uo_out[7:3] = {3'b0, (pll_fault && reset_n && ref_reset_n),
                        (pending && reset_n && ref_reset_n)};
    assign uio_out[7:1] = 7'b0;
    assign uio_out[0] = miso && reset_n && ref_reset_n;
    assign uio_oe = {7'b0, (!ui_in[2] && ref_reset_n && reset_n)};

    wire _unused = &{uio_in, ui_in[7:4], write_data, 1'b0};
endmodule

module pwm_write_gate(input wire clk, input wire write_enable, output wire bank_clk);
`ifdef SYNTHESIS
    gf180mcu_fd_sc_mcu7t5v0__icgtp_2 gate (.CLK(clk), .E(write_enable), .TE(1'b0), .Q(bank_clk));
`else
    reg enable_latched;
    always @* if (!clk) enable_latched = write_enable;
    assign bank_clk = clk && enable_latched;
`endif
endmodule
