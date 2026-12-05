# SPDX-License-Identifier: Apache-2.0
# Triage the latest native RCX state before another local ECO. Full signoff
# still checks all 15 corners and every timing/electrical requirement.
if {[catch {
    set dir $::env(REPAIR_FINAL)
    set rc $::env(REPAIR_RC)
    set corner_name ${rc}_ss_125C_3v00
    set lib gf180mcu_fd_sc_mcu7t5v0
    set top tt_um_justinong_pwm_controller
    define_corners $corner_name
    read_liberty -corner $corner_name [file join $::env(PDK_ROOT) gf180mcuD libs.ref $lib lib ${lib}__ss_125C_3v00.lib]
    read_verilog [file join $dir nl $top.nl.v]
    link_design $top
    read_spef -corner $corner_name [file join $dir spef $rc $top.$rc.spef]
    source [file join [file dirname [info script]] clocks.sdc]
    source [file join [file dirname [info script]] clock_corners.tcl]
    if {![check_setup -verbose -unconstrained_endpoints -no_clock -no_input_delay -no_output_delay -loops -generated_clocks]} {
        error "Incomplete timing coverage: $corner_name"
    }
    set violations [sta::max_slew_violation_count]
    puts "Extracted slew violations at $corner_name: $violations"
} message]} {puts stderr $message; exit 1}
if {$violations != 0} {exit 10}
exit 0
