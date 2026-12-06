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
    foreach {launch capture count} {
        {^req_sync\[0\]$} {^req_sync\[1\]$} 1
        {^ack_sync\[0\]$} {^ack_sync\[1\]$} 1
        {^running_sync\[0\]$} {^running$} 1
        {^pll[.]edge_gray\[[0-6]\]$} {^pll[.]gray_sync1\[[0-6]\]$} 7
        {^pll[.]gray_sync1\[[0-6]\]$} {^pll[.]gray_sync2\[[0-6]\]$} 7
        {^pll[.]ref_sync1$} {^pll[.]ref_sync2$} 1
        {^pll[.]phase_good_sync1$} {^pll[.]phase_good_sync2$} 1
        {^pll[.]raw_reset_pipe\[0\]$} {^pll[.]raw_ready$} 1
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
    # The potentially metastable first reset stage must not release unrelated
    # raw-domain state. Buffers are allowed; only the second DFF may sample it.
    set reset_meta [pwm_reg_pins {^pll[.]raw_reset_pipe\[0\]$} Q 1]
    set reset_capture [pwm_reg_pins {^pll[.]raw_ready$} D 1]
    set reset_sinks [get_fanout -flat -endpoints_only -from $reset_meta]
    if {[llength $reset_sinks] != 1 ||
        [get_full_name [lindex $reset_sinks 0]] ne [get_full_name $reset_capture]} {
        error "Raw reset metastability stage has a load other than its second stage"
    }
    # These integrated gates replace data feedback muxes. Each stored
    # bit must remain a ref_clk endpoint; each E pin must retain both native
    # latch-enable checks, not just appear on a clock fanout list.
    set ref [get_clocks ref_clk]
    set ref_regs [lmap p [all_registers -clock $ref -clock_pins] {get_full_name $p}]
    foreach {gate bits} {period_gate.gate 13 duty_gate.gate 15 transfer_gate.gate 15 spi.data_gate.gate 15} {
        set q [get_pins $gate/Q]
        set e [get_pins $gate/E]
        set sinks [get_fanout -flat -endpoints_only -from $q]
        if {[llength $sinks] != $bits} {error "Wrong reference bank size at $gate"}
        foreach p $sinks {
            if {[get_full_name $p] ni $ref_regs} {error "Untimed reference bank clock: [get_full_name $p]"}
        }
        foreach mode {min max} {
            set path [find_timing_paths -from $ref -to $e -path_delay $mode]
            if {[llength $path] != 1 ||
                !([sta::PathEnd_is_check $path] || [sta::PathEnd_is_gated_clock $path])} {
                error "Missing $mode reference bank enable check: $gate"
            }
            set margin [get_property $path slack]
            puts "REF_BANK $corner_name $gate $bits $mode $margin"
            if {$margin < 0.25} {error "Reference bank enable margin below 0.25 ns: $gate $mode"}
        }
    }
    foreach clock_name {pwm_ref_clk pwm_dco_clk} {
        set clock [get_clocks $clock_name]
        set regs [lmap p [all_registers -clock $clock -clock_pins] {get_full_name $p}]
        foreach {gate bits} {core.receive_gate.gate 16 core.active_gate.gate 16} {
            set sinks [get_fanout -flat -endpoints_only -from [get_pins $gate/Q]]
            if {[llength $sinks] != $bits} {error "Wrong PWM bank size at $gate"}
            foreach p $sinks {
                if {[get_full_name $p] ni $regs} {error "Untimed PWM bank clock: [get_full_name $p]"}
            }
            foreach mode {min max} {
                set path [find_timing_paths -from $clock -to [get_pins $gate/E] -path_delay $mode]
                if {[llength $path] != 1 ||
                    !([sta::PathEnd_is_check $path] || [sta::PathEnd_is_gated_clock $path])} {
                    error "Missing $mode PWM bank enable check: $gate $clock_name"
                }
                set margin [get_property $path slack]
                puts "PWM_BANK $corner_name $clock_name $gate $bits $mode $margin"
                if {$margin < 0.25} {error "PWM bank enable margin below 0.25 ns: $gate $mode"}
            }
        }
    }
    set captures [all_registers -data_pins -clock pwm_dco_clk]
    foreach source [pwm_reg_pins {^((core[.])?period_(limit|zero)|duty_transfer|core[.]duty_value)(\[.*)?$} CLK 28] {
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
    set ::env(PWM_PROOF_RAW_PERIOD) [get_property [get_clocks raw_clk] period]
    set ::env(PWM_PROOF_RAW_HIGH) $raw_high
    set ::env(PWM_PROOF_PLL_PERIOD) [get_property [get_clocks dco_clk] period]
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
    foreach name {
        gray_launch bundled_capture raw_period_max raw_high clock_pulse clock_period
        reset_recovery reset_pulse reset_removal reset_drain source_slew startup_gate
        ref_sampling frame_capacity interp_setup interp_hold oddr_select_deselect
        oddr_select_data gray_guard bank_gate_setup bank_gate_hold bank_gate_pulse bank_gate_period
    } {
        if {![dict exists $proof_metrics $name]} {error "Missing PLL physical proof: $name"}
    }
    puts "%OL_END_REPORT"
}
