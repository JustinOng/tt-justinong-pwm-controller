/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

module pwm_spi_slave #(
    // Bits above this width must be constant for the selected address.
    parameter PAYLOAD_WIDTH = 16
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        sclk,
    input  wire        mosi,
    input  wire        cs_n,
    output reg         miso,
    output reg  [6:0]  reg_address,
    output reg         write_strobe,
    output wire [15:0] write_data,
    input  wire [15:0] read_data
);

    (* async_reg = "true" *) reg sclk_meta;
    (* async_reg = "true" *) reg sclk_sync;
    reg sclk_prev;
    (* async_reg = "true" *) reg mosi_meta;
    (* async_reg = "true" *) reg mosi_sync;
    (* async_reg = "true" *) reg cs_meta;
    (* async_reg = "true" *) reg cs_sync;
    reg cs_prev;

    reg [PAYLOAD_WIDTH-1:0] data_shift;
    reg [4:0] bit_count;
    reg read_mode;
    // Saturate one count past a complete frame. These phase predicates are
    // derived from the count; separate sticky phase bits can disagree with it.
    wire header = bit_count < 5'd8;
    wire data_phase = !header && bit_count < 5'd24;
    wire frame_complete = bit_count == 5'd24;
    reg shift_pending;
    reg shift_bit;

    wire sclk_rise = sclk_sync && !sclk_prev;
    wire sclk_fall = !sclk_sync && sclk_prev;
    wire snapshot_read;
`ifdef SYNTHESIS
    // Keep the high-fanout snapshot strobe off a slow four-input NOR output.
    // The header decode has only one load; the final two-input gate drives
    // both the bank enable and the read-data selection.
    (* keep = 1 *) gf180mcu_fd_sc_mcu7t5v0__and2_4 read_snapshot_enable (
        .A1(!cs_sync && read_mode && bit_count == 5'd8),
        .A2(sclk_fall), .Z(snapshot_read)
    );
`else
    assign snapshot_read = !cs_sync && sclk_fall && read_mode && bit_count == 5'd8;
`endif

    // Constant upper bits need no storage. Mutable read bits shift out of
    // the same bank used for writes, avoiding a payload-wide read mux.
    localparam [4:0] READ_SHIFT_BEGIN = PAYLOAD_WIDTH == 16 ?
        5'd9 : 5'd24 - PAYLOAD_WIDTH[4:0];
    wire read_payload = bit_count >= READ_SHIFT_BEGIN;
    wire read_shift = !cs_sync && sclk_fall && read_mode &&
                      data_phase && read_payload;
    assign write_data = {{(16-PAYLOAD_WIDTH){1'b0}}, data_shift};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sclk_meta <= 1'b0;
            sclk_sync <= 1'b0;
            sclk_prev <= 1'b0;
            mosi_meta <= 1'b0;
            mosi_sync <= 1'b0;
            cs_meta <= 1'b1;
            cs_sync <= 1'b1;
            cs_prev <= 1'b1;
            bit_count <= 5'b0;
            read_mode <= 1'b0;
            shift_pending <= 1'b0;
            shift_bit <= 1'b0;
            miso <= 1'b0;
            reg_address <= 7'b0;
            write_strobe <= 1'b0;
        end else begin
            sclk_meta <= sclk;
            sclk_sync <= sclk_meta;
            sclk_prev <= sclk_sync;
            mosi_meta <= mosi;
            mosi_sync <= mosi_meta;
            cs_meta <= cs_n;
            cs_sync <= cs_meta;
            cs_prev <= cs_sync;
            write_strobe <= 1'b0;
            // Stage write shifting; read capture and MISO retain their
            // original edge latency and capture the same response word.
            shift_pending <= !cs_sync && sclk_rise && data_phase && !read_mode;
            shift_bit <= mosi_sync;

            if (cs_sync) begin
                if (!cs_prev && frame_complete && !read_mode)
                    write_strobe <= 1'b1;
                bit_count <= 5'b0;
                read_mode <= 1'b0;
                miso <= 1'b0;
            end else begin
                if (cs_prev)
                    reg_address <= 7'b0;

                if (sclk_rise) begin
                    if (bit_count < 5'd25)
                        bit_count <= bit_count + 1'b1;
                    if (bit_count == 5'd0)
                        read_mode <= mosi_sync;
                    if (header)
                        reg_address <= {reg_address[5:0], mosi_sync};
                end

                if (sclk_fall && read_mode && !header) begin
                    if (snapshot_read) begin
                        miso <= read_data[15];
                    end else if (data_phase) begin
                        if (PAYLOAD_WIDTH < 15 && !read_payload)
                            miso <= read_data[4'd7 - bit_count[3:0]];
                        else
                            miso <= data_shift[PAYLOAD_WIDTH-1];
                    end else begin
                        miso <= 1'b0;
                    end
                end
            end
        end
    end

    // Every valid write overwrites all mutable bits. CS hold guarantees
    // completion before write_strobe; partial transfers affect only staging.
    // A read snapshots changing status on the same edge that presents bit 15.
    wire data_write_clk;
    pwm_write_gate data_gate(clk, snapshot_read || shift_pending || read_shift, data_write_clk);
    always @(posedge data_write_clk) begin
        if (snapshot_read)
            // Bit 15 is already presented on MISO at this edge.
            data_shift <= read_data[PAYLOAD_WIDTH-1:0] << (PAYLOAD_WIDTH == 16);
        else
            data_shift <= (data_shift << 1) |
                          {{(PAYLOAD_WIDTH-1){1'b0}}, shift_pending && shift_bit};
    end

endmodule

