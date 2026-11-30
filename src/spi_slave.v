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

    reg [31:0] data_shift;
    reg [5:0] bit_count;
    reg read_mode;
    reg header_done;
    reg data_phase;
    reg complete;
    reg overflow;
    reg first_read;
    reg shift_pending;
    reg shift_bit;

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
            bit_count <= 6'b0;
            read_mode <= 1'b0;
            header_done <= 1'b0;
            data_phase <= 1'b0;
            complete <= 1'b0;
            overflow <= 1'b0;
            first_read <= 1'b0;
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
            // Stage only shifting; first-read capture and MISO retain their
            // original edge latency and capture the same response word.
            shift_pending <= !cs_sync &&
                ((sclk_rise && data_phase && !read_mode) ||
                 (sclk_fall && read_mode && header_done && !first_read &&
                  (data_phase || complete) && !overflow));
            shift_bit <= mosi_sync && !read_mode;

            if (cs_sync) begin
                if (!cs_prev && complete && !overflow && !read_mode)
                    write_strobe <= 1'b1;
                bit_count <= 6'b0;
                read_mode <= 1'b0;
                header_done <= 1'b0;
                data_phase <= 1'b0;
                complete <= 1'b0;
                overflow <= 1'b0;
                first_read <= 1'b0;
                miso <= 1'b0;
            end else begin
                if (cs_prev)
                    reg_address <= 7'b0;

                if (sclk_rise) begin
                    if (bit_count < 6'd41)
                        bit_count <= bit_count + 1'b1;
                    if (bit_count == 6'd0)
                        read_mode <= mosi_sync;
                    if (bit_count == 6'd7) begin
                        header_done <= 1'b1;
                        data_phase <= 1'b1;
                        first_read <= read_mode;
                    end
                    if (bit_count == 6'd39) begin
                        data_phase <= 1'b0;
                        complete <= 1'b1;
                    end
                    if (bit_count == 6'd40) begin
                        data_phase <= 1'b0;
                        overflow <= 1'b1;
                    end
                    if (!header_done)
                        reg_address <= {reg_address[5:0], mosi_sync};
                end

                if (sclk_fall && read_mode && header_done) begin
                    if (first_read) begin
                        miso <= read_data[31];
                        first_read <= 1'b0;
                    end else if ((data_phase || complete) && !overflow) begin
                        miso <= data_shift[30];
                    end
                end
            end
        end
    end

    // Every valid write overwrites all 32 bits; every read loads the response.
    // Reset only transaction control, not this unobservable staging word.
    // A shift completes one reference cycle after its edge; CS hold time
    // guarantees completion before write_strobe, without delaying MISO.
    // Follow the response through the read-header tail. Its final capture is
    // the same falling edge as MISO[31], without SCLK on the wide word enable.
    // An aborted read may change only this private, uncommitted staging word.
    always @(posedge clk) begin
        if (first_read)
            data_shift <= read_data;
        else if (shift_pending)
            data_shift <= {data_shift[30:0], shift_bit};
    end

endmodule

