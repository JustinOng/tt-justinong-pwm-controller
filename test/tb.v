`default_nettype none
`timescale 1ns / 1ps

/* This testbench just instantiates the module and makes some convenient wires
   that can be driven / tested by the cocotb test.py.
*/
module tb #(
    parameter PWM_WIDTH = 12,
    parameter FRAC_WIDTH = 3,
    parameter ENABLE_TICK_DIV = 0
) ();

  // Dump the signals to a FST file. You can view it with gtkwave or surfer.
  initial begin
    $dumpfile("tb.fst");
    $dumpvars(0, tb);
    #1;
  end

  // Wire up the inputs and outputs:
  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  reg [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;

  // Named pin views for the waveform, shared by RTL and gate-level runs.
  wire pll_force_bypass = ui_in[0];
  wire spi_cs_n = uio_in[0];
  wire spi_mosi = uio_in[1];
  wire spi_miso = uio_out[2];
  wire spi_miso_oe = uio_oe[2];
  wire spi_sclk = uio_in[3];
  wire pwm0 = uo_out[0];
  wire pll_locked = uo_out[1];
  wire pll_fault = uo_out[2];
  wire clk_mon = uo_out[3];
`ifdef GL_TEST
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

  tt_um_justinong_pwm_controller
`ifndef GL_TEST
  #(
      .PWM_WIDTH(PWM_WIDTH),
      .FRAC_WIDTH(FRAC_WIDTH),
      .ENABLE_TICK_DIV(ENABLE_TICK_DIV)
  )
`endif
  user_project (

      // Include power ports for the Gate Level test:
`ifdef GL_TEST
      .VPWR(VPWR),
      .VGND(VGND),
`endif

      .ui_in  (ui_in),    // Dedicated inputs
      .uo_out (uo_out),   // Dedicated outputs
      .uio_in (uio_in),   // IOs: Input path
      .uio_out(uio_out),  // IOs: Output path
      .uio_oe (uio_oe),   // IOs: Enable path (active high: 0=input, 1=output)
      .ena    (ena),      // enable - goes high when design is selected
      .clk    (clk),      // clock
      .rst_n  (rst_n)     // not reset
  );

endmodule
