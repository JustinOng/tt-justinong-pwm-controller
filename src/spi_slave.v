/* SPDX-License-Identifier: Apache-2.0 */
`default_nettype none

module pwm_spi_slave (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        sclk,
    input  wire        mosi,
    input  wire        cs_n,
    output reg         miso,
    output reg  [6:0]  reg_address,
    output reg         write_strobe,
    output wire [31:0] write_data,
    input  wire [31:0] read_data
);

    (* async_reg = "true" *) reg sclk_meta;
    (* async_reg = "true" *) reg sclk_sync;
    reg sclk_prev;
    (* async_reg = "true" *) reg mosi_meta;
    (* async_reg = "true" *) reg mosi_sync;
    (* async_reg = "true" *) reg cs_meta;
    (* async_reg = "true" *) reg cs_sync;
    reg cs_prev;

    reg [6:0] header_shift;
    reg [31:0] data_shift;
    reg [5:0] bit_count;
    reg read_mode;

    wire sclk_rise = sclk_sync && !sclk_prev;
    wire sclk_fall = !sclk_sync && sclk_prev;

    // RX and TX share storage. Keep it stable through the write-strobe cycle.
    assign write_data = data_shift;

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
            header_shift <= 7'b0;
            data_shift <= 32'b0;
            bit_count <= 6'b0;
            read_mode <= 1'b0;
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

            if (cs_sync) begin
                if (!cs_prev && bit_count == 6'd40 && !read_mode)
                    write_strobe <= 1'b1;
                header_shift <= 7'b0;
                bit_count <= 6'b0;
                read_mode <= 1'b0;
                miso <= 1'b0;
            end else begin
                if (sclk_rise) begin
                    if (bit_count < 6'd8) begin
                        header_shift <= {header_shift[5:0], mosi_sync};
                        bit_count <= bit_count + 1'b1;
                        if (bit_count == 6'd7) begin
                            reg_address <= {header_shift[5:0], mosi_sync};
                            read_mode <= header_shift[6];
                        end
                    end else if (bit_count < 6'd40) begin
                        if (!read_mode)
                            data_shift <= {data_shift[30:0], mosi_sync};
                        bit_count <= bit_count + 1'b1;
                    end else if (bit_count == 6'd40) begin
                        // Saturate above the valid length so overlong transfers
                        // cannot wrap back to a valid transaction.
                        bit_count <= 6'd41;
                    end
                end

                if (sclk_fall && read_mode) begin
                    if (bit_count == 6'd8) begin
                        data_shift <= read_data;
                        miso <= read_data[31];
                    end else if (bit_count > 6'd8 && bit_count <= 6'd40) begin
                        data_shift <= {data_shift[30:0], 1'b0};
                        miso <= data_shift[30];
                    end
                end
            end
        end
    end

endmodule
