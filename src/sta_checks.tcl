# SPDX-License-Identifier: Apache-2.0
# LibreLane sources this after loading each corner's constraints and parasitics.
source [file join [file dirname [info script]] clock_corners.tcl]
puts "%OL_CREATE_REPORT clock_checks.rpt"
report_pulse_width_checks -corner $corner_name
set checks {-min_pulse_width min_pulse_width -min_period min_period}
# Fanout is repaired during implementation; enforce it on extracted signoff.
if {[info exists ::env(_CURRENT_SPEF_BY_CORNER)]} {
    lappend checks -max_fanout max_fanout
}
foreach {check metric} $checks {
    set channel [file tempfile report_path]
    close $channel
    report_check_types $check -violators -corner $corner_name > $report_path
    set channel [open $report_path r]
    set report [read $channel]
    close $channel
    file delete $report_path
    puts $report
    set violations [regexp -all -- {VIOLATED} $report]
    write_metric_int "timing__${metric}_vio__count__corner:$corner_name" $violations
    if {$violations != 0} {
        error "Clock/electrical $metric violations in $corner_name"
    }
}
puts "%OL_END_REPORT"

# Prove the assumptions waived by the ordinary periodic-clock model on the
# exact same extracted state. A separate STA process keeps all exploratory
# loop cuts, case analysis and source-slew annotations out of signoff STA.
if {[info exists ::env(_CURRENT_SPEF_BY_CORNER)] && ![namespace exists ::ord]} {
    puts "%OL_CREATE_REPORT pll_physical_checks.rpt"
    set proof_script [file join [file dirname [info script]] pll_physical_checks.tcl]
    set ::env(PWM_PROOF_REF_PERIOD) [get_property [get_clocks ref_clk] period]
    if {[catch {exec [info nameofexecutable] -no_splash -exit $proof_script 2>@1} proof_output]} {
        puts $proof_output
        error "Extracted PLL physical proof failed in $corner_name"
    }
    puts $proof_output
    set proof_metrics {}
    foreach line [split $proof_output "\n"] {
        if {[regexp {^PWM_PROOF_MARGIN ([a-z_]+) ([0-9.]+)$} $line -> name margin]} {
            dict set proof_metrics $name $margin
            write_metric_num "timing__pll_${name}_margin__corner:$corner_name" $margin
        }
    }
    foreach name {gray_launch bundled_capture half_cycle reset_recovery tune_previous_fall tune_next_rise source_slew tune_update_spacing pfd_reset_pulse} {
        if {![dict exists $proof_metrics $name]} {error "Missing PLL physical proof: $name"}
    }
    puts "%OL_END_REPORT"
}
