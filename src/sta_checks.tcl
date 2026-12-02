# SPDX-License-Identifier: Apache-2.0
# LibreLane sources this after loading each corner's constraints and parasitics.
source [file join [file dirname [info script]] clock_corners.tcl]

# A clean slack summary is meaningless if clocks or endpoint constraints went
# missing. Multiple clocks on the shared PWM tree are intentional; no other
# structural warning is waived. Enforce this only after extracted signoff.
if {[info exists ::env(_CURRENT_SPEF_BY_CORNER)] && ![namespace exists ::ord]} {
    puts "%OL_CREATE_REPORT timing_coverage.rpt"
    if {![check_setup -verbose -unconstrained_endpoints -no_clock \
        -no_input_delay -no_output_delay -loops -generated_clocks]} {
        error "Incomplete timing coverage in $corner_name"
    }
    # Every bounded CDC and second synchronizer stage must retain real max
    # and min paths. A broad clock group or false path must not silently
    # override the physical CDC bounds or metastability-resolution intervals.
    # Yosys retains the second-stage Gray MSB under its kept gray_pairs alias.
    foreach {launch capture count} {
        {^req_sync\[0\]$} {^req_sync\[1\]$} 1
        {^ack_sync\[0\]$} {^ack_sync\[1\]$} 1
        {^pll[.](dco_gray_count\[[0-5]\]|dco_binary_count\[6\])$} {^pll[.]gray_sync1\[[0-6]\]$} 7
        {^pll[.]dco[.]tune_word\[[0-3]\]$} {^pll[.]dco[.]tune_meta\[[0-3]\]$} 4
        {^pll[.]gray_sync1\[[0-6]\]$} {^pll[.](gray_sync2\[[0-5]\]|gray_pairs\[6\])$} 7
        {^pll[.]dco[.]tune_meta\[[0-3]\]$} {^pll[.]dco[.]tune_active\[[0-3]\]$} 4
        {^pll[.]phase_sample\[[01]\]$} {^pll[.]phase_sync\[[01]\]$} 2
    } {
        set sources [pwm_reg_pins $launch CLK $count]
        foreach sink [pwm_reg_pins $capture D $count] {
            foreach mode {min max} {
                if {[llength [find_timing_paths -from $sources -to $sink \
                    -path_delay $mode]] == 0} {
                    error "Untimed $mode synchronizer path to [get_full_name $sink]"
                }
            }
        }
    }
    set captures [all_registers -data_pins -clock pwm_dco_clk]
    foreach source [pwm_reg_pins {^(core[.])?(period_shadow|duty_shadow.*|full_shadow|depth_shadow|tick_exp)(\[.*)?$} CLK -1] {
        foreach mode {min max} {
            if {[llength [find_timing_paths -from $source -to $captures \
                -path_delay $mode]] == 0} {
                error "Untimed $mode bundled-data path from [get_full_name $source]"
            }
        }
    }
    # Asynchronous isolation max-delays can make check_setup regard an output
    # as constrained even after its ordinary data output-delay was removed.
    # Require a clock-relative PWM data path in both operating modes.
    foreach clock [get_clocks {pwm_ref_clk pwm_dco_clk}] {
        foreach mode {min max} {
            set paths [find_timing_paths -from $clock -to [get_ports {uo_out[0]}] \
                -path_delay $mode]
            if {[llength $paths] != 1 || ![sta::PathEnd_is_output_delay [lindex $paths 0]]} {
                error "Missing $mode PWM output-delay path for [get_full_name $clock]"
            }
        }
    }
    # LibreLane's OpenROAD.CheckAntennas records a metric but does not reject
    # violations. Require the final routed check; missing evidence is not zero.
    exec python3 -c {
import json, pathlib, sys
state = json.loads((pathlib.Path(sys.argv[1]) / "state_in.json").read_text())
count = state["metrics"].get("route__antenna_violation__count")
if type(count) is not int or count != 0:
    raise ValueError(f"Final routed antenna check missing or violating: {count!r}")
    } $::env(STEP_DIR)
    report_disabled_edges
    puts "%OL_END_REPORT"
}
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
    foreach name {gray_launch bundled_capture half_cycle clock_pulse clock_period reset_recovery reset_pulse reset_removal reset_drain tune_previous_fall tune_next_rise source_slew tune_update_spacing pfd_reset_pulse pfd_clear} {
        if {![dict exists $proof_metrics $name]} {error "Missing PLL physical proof: $name"}
    }
    puts "%OL_END_REPORT"
}
