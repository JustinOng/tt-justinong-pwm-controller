/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

// SPI and supervision remain on clk even if the PLL clock fails.
module tt_um_justinong_pwm_controller #(
    parameter PWM_WIDTH = 12,
    parameter FRAC_WIDTH = 3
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
    reg [3:1] clock_config;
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
        .mult({1'b0, clock_config[3:2]}), .clk_pll(pll_clk),
        .locked(pll_locked), .failed(pll_failed)
    );
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            bypass_sync <= 0;
            bypass_previous <= 0;
        end else begin
            bypass_sync <= {bypass_sync[0], ui_in[0]};
            bypass_previous <= bypass_sync[1];
        end
    end

    wire [6:0] address;
    wire write_strobe;
    wire [15:0] write_data;
    reg [15:0] read_data;
    wire miso;
    wire spi_cs_n = uio_in[0];
    // Status uses eight mutable bits even when the PWM datapath is narrower.
    pwm_spi_slave #(.PAYLOAD_WIDTH(DUTY_WIDTH < 8 ? 8 : DUTY_WIDTH)) spi (
        .clk(clk), .rst_n(ref_reset_n),
        .sclk(uio_in[3]), .mosi(uio_in[1]), .cs_n(spi_cs_n),
        .miso(miso), .reg_address(address),
        .write_strobe(write_strobe), .write_data(write_data),
        .read_data(read_data)
    );

    // Address is stable throughout the 16-bit payload and write strobe.
    wire [4:0] register_select;
    genvar decode_index;
    for (decode_index = 0; decode_index < 5; decode_index = decode_index + 1) begin : g_address
        assign register_select[decode_index] = address == decode_index[6:0];
    end
    wire duty_select = address == 7'h10;

    reg [PWM_WIDTH-1:0] period_limit;
    reg period_zero;
    wire [PWM_WIDTH-1:0] period_readback = period_limit + 1'b1;
    reg [DUTY_WIDTH-1:0] duty_shadow;
    reg [DUTY_WIDTH-1:0] duty_transfer;
    reg enabled, pending, duty_dirty;
    wire running;
    wire pwm;
    wire command_write = write_strobe && register_select[2];
    // Clock fields may change only in a separate, settled stopped write.
    // Unchanged fields remain legal while running and never restart PWM.
    wire [3:1] requested_clock = bypass_sync[1] ?
        {2'b00, write_data[1]} : write_data[3:1];
    wire clock_changed = requested_clock != clock_config;
    wire config_write = write_strobe && register_select[3] && !clock_busy &&
        (!clock_changed || (!enabled && !write_data[0]));
    wire clock_write = config_write && clock_changed;
    wire enable_rise = config_write && write_data[0] && !enabled;
    wire enable_fall = config_write && !write_data[0] && enabled;
    wire fault_event = pll_enable && pll_failed;
    wire stop = bypass_asserted || fault_event || clock_write || enable_fall;

    // Isolation precedes mux changes by a complete reference cycle. Neither
    // source needs to acknowledge switching, including a DCO stuck high.
    localparam IDLE = 0, ISOLATE = 1, DISABLE = 2, CONFIGURE = 3,
               ACQUIRE = 4, SETTLE = 5, DRAIN = 6;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            clock_config <= 0;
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
                clock_config <= {2'b00, clock_config[1]};
            if (fault_event)
                pll_fault <= 1;
            else if (command_write && write_data[0])
                pll_fault <= 0;
            if (bypass_asserted || (fault_event &&
                clock_state != ISOLATE && clock_state != DISABLE)) begin
                clock_busy <= 1;
                clock_state <= ISOLATE;
            end else if (clock_write) begin
                clock_config <= requested_clock;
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
                    if (clock_config[3:2] == 0 || bypass_sync[1]) begin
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

    // Latest-wins mailbox: SPI may overwrite duty_shadow at any time.
    // duty_transfer stays stable until the PWM domain captures it; receipt
    // acknowledges independently of rollover so received updates can coalesce.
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
    reg request_seen, acknowledge;
    wire core_running;
    (* async_reg = "true" *) reg [1:0] running_sync;
    assign running = running_sync[1];
    always @(posedge clk or negedge transfer_reset_n) begin
        if (!transfer_reset_n)
            running_sync <= 0;
        else
            running_sync <= {running_sync[0], core_running};
    end
    wire request_event = req_sync[1] != request_seen;
    always @(posedge pwm_clk or negedge pwm_reset_n) begin
        if (!pwm_reset_n) begin
            req_sync <= 0;
            request_seen <= 0;
            acknowledge <= 0;
        end else begin
            req_sync <= {req_sync[0], request};
            if (request_event) begin
                request_seen <= req_sync[1];
                acknowledge <= req_sync[1];
            end
        end
    end
    always @(posedge clk or negedge transfer_reset_n) begin
        if (!transfer_reset_n)
            ack_sync <= 0;
        else
            ack_sync <= {ack_sync[0], acknowledge};
    end
    wire launch_transfer = enable_rise ||
        (enabled && !pending && duty_dirty);
    // Every start loads the mailbox before the synchronized request arrives.
    // Its payload therefore needs no reset or per-bit feedback mux.
    wire transfer_write_clk;
    pwm_write_gate transfer_gate(clk, ref_reset_n && !stop && launch_transfer,
                                 transfer_write_clk);
    always @(posedge transfer_write_clk)
        duty_transfer <= duty_shadow;
    // A write concurrent with launch belongs to the next mailbox snapshot.
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n)
            duty_dirty <= 0;
        else if (write_strobe && duty_select)
            duty_dirty <= 1;
        else if (!stop && launch_transfer)
            duty_dirty <= 0;
    end
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            pwm_release <= 0;
            request <= 0;
            pending <= 0;
            enabled <= 0;
        end else if (stop) begin
            pwm_release <= 0;
            request <= 0;
            pending <= 0;
            enabled <= 0;
        end else begin
            if (config_write)
                enabled <= write_data[0];
            if (launch_transfer) begin
                pwm_release <= 1;
                request <= !request;
                pending <= 1;
            end else if (pending && ack_sync[1] == request) begin
                pending <= 0;
            end
        end
    end

    pwm_core #(
        .PWM_WIDTH(PWM_WIDTH), .FRAC_WIDTH(FRAC_WIDTH)
    ) core (
        .clk(pwm_clk), .rst_n(pwm_reset_n),
        .start(request_event && !core_running),
        .stop(1'b0), .update(request_event && core_running),
        .period_limit(period_limit), .period_zero(period_zero),
        .duty_value(duty_transfer),
        .running(core_running), .pwm(pwm)
    );

    // The two wide reference banks each share a write strobe. One low-phase
    // latch per bank replaces feedback muxes; reset is independent of clocks.
    wire period_write_clk, duty_write_clk;
    pwm_write_gate period_gate(clk, write_strobe && register_select[4] &&
        !enabled && !clock_busy, period_write_clk);
    pwm_write_gate duty_gate(clk, write_strobe && duty_select, duty_write_clk);
    always @(posedge period_write_clk or negedge ref_reset_n) begin
        if (!ref_reset_n) begin
            period_limit <= RESET_PERIOD - 1'b1;
            period_zero <= RESET_PERIOD == 0;
        end else begin
            period_limit <= write_data[PWM_WIDTH-1:0] - 1'b1;
            period_zero <= write_data[PWM_WIDTH-1:0] == 0;
        end
    end
    always @(posedge duty_write_clk or negedge ref_reset_n) begin
        if (!ref_reset_n) duty_shadow <= 0;
        else duty_shadow <= write_data[DUTY_WIDTH-1:0];
    end


    always @* begin
        read_data = (16'h4d39 & {16{register_select[0]}}) |
            ({8'b0, bypass_sync[1], clock_busy, 1'b0, pll_fault, 1'b0,
              !pll_selected, (pll_locked && pll_selected), running} &
             {16{register_select[1]}}) |
            ({12'b0, clock_config, enabled} & {16{register_select[3]}}) |
            ({{(16-PWM_WIDTH){1'b0}}, period_readback} & {16{register_select[4]}}) |
            ({{(16-DUTY_WIDTH){1'b0}}, duty_shadow} & {16{duty_select}});
    end

    // Diagnostic only: blank the selected clock during every transition.
    reg monitor_active;
    always @(posedge clk or negedge ref_reset_n) begin
        if (!ref_reset_n)
            monitor_active <= 1'b0;
        else
            monitor_active <= clock_config[1] && !clock_busy && !stop;
    end
    wire monitor_clock = pwm_clk && monitor_active && reset_n;
    wire lock_status = pll_locked && pll_selected && reset_n && ref_reset_n;
`ifdef SYNTHESIS
    // Clock nets are excluded from ordinary resizer slew repair. Explicit
    // GF180 drive strength meets the external load; RTL models its buffer.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 clock_monitor_driver (
        .I(monitor_clock), .Z(uo_out[3])
    );
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__buf_8 lock_status_driver (
        .I(lock_status), .Z(uo_out[1])
    );
`else
    assign uo_out[3] = monitor_clock;
    assign uo_out[1] = lock_status;
`endif

    assign uo_out[0] = pwm && reset_n && pwm_release && pwm_reset_n;
    assign uo_out[2] = pll_fault && reset_n && ref_reset_n;
    assign uo_out[7:4] = 4'b0;
    assign uio_out = {5'b0, (miso && reset_n && ref_reset_n), 2'b0};
    assign uio_oe = {5'b0, (!spi_cs_n && ref_reset_n && reset_n), 2'b0};

    wire _unused = &{uio_in[7:4], uio_in[2], ui_in[7:1], write_data, 1'b0};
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
