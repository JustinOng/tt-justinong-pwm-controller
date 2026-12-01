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
