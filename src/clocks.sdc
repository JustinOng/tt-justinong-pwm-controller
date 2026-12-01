# SPDX-License-Identifier: Apache-2.0
# Self-contained LibreLane/OpenSTA constraints for reference and selected PWM clocks.
# Keep this file synchronized with src/project.v and the explicit DCO hierarchy.
source [file join [file dirname [info script]] pll_sta.tcl]
create_clock -name ref_clk -period 20.000 [get_ports clk]
# Slow-corner implementation bound. clock_corners.tcl tightens the oscillator
# bound independently for each signoff PVT; no PWM frequency reduction is used.
create_clock -name dco_clk -period 35.000 [get_pins pll.dco.clock_driver/Z]
create_clock -name guard_clk -period 35.000 [get_pins pll.dco.tuning_guard/Z]
# This divider clocks only one PFD flop, so it needs no CTS tree. OpenROAD's
# gater-cloning traversal follows its data feedback when it is a CTS root.
# Keep the clock in every timing-analysis step, including full signoff.
if {![info exists ::env(STEP_ID)] || $::env(STEP_ID) ne "OpenROAD.CTS"} {
    create_generated_clock -name feedback_clk -master_clock dco_clk \
        -source [get_pins pll.dco.clock_driver/Z] -divide_by 2 \
        [pwm_reg_pins {^pll[.]feedback_clk$} Q 1]
}
if {[info exists pwm_implementation_mode]} {
    # A primary representative clock lets CTS build the shared tree once.
    # Signoff below restores the actual generated-clock source relationships.
    create_clock -name pwm_ref_clk -period 20.000 [get_pins clock_source_mux/Z]
    set_case_analysis 0 [pwm_reg_pins {^pll_selected$} Q 1]
} else {
    unset_case_analysis [pwm_reg_pins {^pll_selected$} Q 1]
    create_generated_clock -name pwm_ref_clk -master_clock ref_clk \
        -source [get_ports clk] -divide_by 1 [get_pins clock_source_mux/Z]
    create_generated_clock -name pwm_dco_clk -master_clock dco_clk \
        -source [get_pins pll.dco.clock_driver/Z] -divide_by 1 -add \
        [get_pins clock_source_mux/Z]
}
set_clock_transition 0.150 [all_clocks]
# Bound the uncharacterized oscillator-root slew by the electrical limit.
set_clock_transition 3.000 [get_clocks -quiet {dco_clk guard_clk feedback_clk pwm_dco_clk}]
set_clock_uncertainty 0.250 [all_clocks]
if {![info exists pwm_implementation_mode]} {
    set_clock_groups -logically_exclusive \
        -group [get_clocks pwm_ref_clk] -group [get_clocks pwm_dco_clk]
}
set_propagated_clock [all_clocks]

# Preserve the established interface timing model (4 ns I/O budget, 72.91 fF
# loads, and the original GF180 input drivers). SPI data remains timed to clk.
foreach port [get_ports {ena rst_n ui_in[*] uio_in[*]}] {
    set_input_delay 4.000 -clock [get_clocks ref_clk] -add_delay $port
}
foreach port [get_ports {uio_oe[*] uio_out[0] uio_out[1] uio_out[3] uio_out[4] uio_out[5] uio_out[6] uio_out[7]}] {
    set_output_delay 4.000 -clock [get_clocks ref_clk] -add_delay $port
}
# PWM data can change on either output transition after a rising PWM edge.
foreach port [get_ports {uo_out[*]}] {
    set_output_delay 4.000 -clock [get_clocks pwm_ref_clk] -add_delay $port
    if {![info exists pwm_implementation_mode]} {
        set_output_delay 4.000 -clock [get_clocks pwm_dco_clk] -add_delay $port
    }
}
# The monitor forwards both clock edges. Time each polarity to the matching
# source edge, not falling-edge clock forwarding as rising-edge data.
foreach clock [get_clocks -quiet {pwm_ref_clk pwm_dco_clk}] {
    set_output_delay 4.000 -clock $clock -rise -add_delay [get_ports {uio_out[2]}]
    set_output_delay 4.000 -clock $clock -clock_fall -fall -add_delay [get_ports {uio_out[2]}]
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
