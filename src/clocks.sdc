# SPDX-License-Identifier: Apache-2.0
# Self-contained LibreLane/OpenSTA constraints for reference and selected PWM clocks.
# Keep this file synchronized with src/project.v and the explicit DCO hierarchy.
source [file join [file dirname [info script]] pll_sta.tcl]
create_clock -name ref_clk -period 250.000 [get_ports clk]
# Initial slow-corner bounds, replaced per extracted corner in clock_corners.
# The raw ring clocks the reciprocal loop; only the registered divider output
# reaches the shared PWM clock mux. It is not a uniform generated waveform.
create_clock -name raw_clk -period 9.030 [get_pins pll.dco.clock_driver/Z]
create_clock -name dco_clk -period 17.500 [pwm_pll_root]
if {[info exists pwm_implementation_mode]} {
    # A primary representative clock lets CTS build the shared tree once.
    # Signoff below restores the actual generated-clock source relationships.
    create_clock -name pwm_ref_clk -period 17.500 [get_pins clock_source_mux/Z]
    set_case_analysis 0 [pwm_reg_pins {^pll_selected$} Q 1]
} else {
    unset_case_analysis [pwm_reg_pins {^pll_selected$} Q 1]
    create_generated_clock -name pwm_ref_clk -master_clock ref_clk \
        -source [get_ports clk] -divide_by 1 [get_pins clock_source_mux/Z]
    create_generated_clock -name pwm_dco_clk -master_clock dco_clk \
        -source [pwm_pll_root] -divide_by 1 -add \
        [get_pins clock_source_mux/Z]
}
set_clock_transition 0.150 [all_clocks]
# All oscillator-derived primary root slews are independently bounded.
set_clock_transition 3.000 [get_clocks -quiet {raw_clk dco_clk pwm_dco_clk}]
set_clock_uncertainty 0.250 [all_clocks]
if {![info exists pwm_implementation_mode]} {
    set_clock_groups -logically_exclusive \
        -group [get_clocks pwm_ref_clk] -group [get_clocks pwm_dco_clk]
}
set_propagated_clock [all_clocks]

# Interface timing model: 4 ns I/O budget, 72.91 fF loads, and GF180 input
# drivers. ref_clk covers FORCE_BYPASS (ui_in[0]), SPI inputs (uio_in[0,1,3]),
# and MISO data and output enable (uio_out[2], uio_oe[2]). SCLK is sampled
# by the reference clock, not used as a separate timing clock.
foreach port [get_ports {ena rst_n ui_in[*] uio_in[*]}] {
    set_input_delay 4.000 -clock [get_clocks ref_clk] -add_delay $port
}
foreach port [get_ports {uio_oe[*] uio_out[*] uo_out[1] uo_out[2] uo_out[4] uo_out[5] uo_out[6] uo_out[7]}] {
    set_output_delay 4.000 -clock [get_clocks ref_clk] -add_delay $port
}
# PWM data can change on either output transition after a rising PWM edge.
foreach port [get_ports {uo_out[0]}] {
    set_output_delay 4.000 -clock [get_clocks pwm_ref_clk] -add_delay $port
    if {![info exists pwm_implementation_mode]} {
        set_output_delay 4.000 -clock [get_clocks pwm_dco_clk] -add_delay $port
    }
}
# CLK_MON (uo_out[3]) forwards both edges. Time each polarity to the matching
# source edge, not falling-edge clock forwarding as rising-edge data.
foreach clock [get_clocks -quiet {pwm_ref_clk pwm_dco_clk}] {
    set_output_delay 4.000 -clock $clock -rise -add_delay [get_ports {uo_out[3]}]
    set_output_delay 4.000 -clock $clock -clock_fall -fall -add_delay [get_ports {uo_out[3]}]
}
foreach port [get_ports {uo_out[*] uio_out[*] uio_oe[*]}] {
    set_load -pin_load 0.07291 $port
}
set_driving_cell -lib_cell gf180mcu_fd_sc_mcu7t5v0__inv_4 -pin ZN \
    -input_transition_rise 0.000 -input_transition_fall 0.000 [get_ports clk]
foreach port [get_ports {ena rst_n ui_in[*] uio_in[*]}] {
    set_driving_cell -lib_cell gf180mcu_fd_sc_mcu7t5v0__inv_1 -pin ZN \
        -input_transition_rise 0.000 -input_transition_fall 0.000 $port
}
set_timing_derate -early 0.950
set_timing_derate -late 1.050
set_max_transition 3.000 [current_design]
set_max_capacitance 0.200 [current_design]
set_max_fanout 10.000 [current_design]

pwm_apply_clock_exceptions
