# SPDX-License-Identifier: Apache-2.0
# Independent OpenSTA process: measure the physical assumptions behind the
# intentional oscillator/PFD exceptions without changing ordinary signoff STA.
# LibreLane 3.0.14 supplies the same netlist, Liberty corner and extracted SPEF.
# Delays are early/late derated; real cell INPUT slews span 0..3 ns. No net is
# disconnected, and no driver-output slew is annotated: native Liberty/SPEF
# calculations propagate each real driver waveform through its extracted net.

proc pwm_pin {name} {
    set pins [get_pins -quiet $name]
    if {[llength $pins] != 1} {error "Expected one physical pin: $name"}
    return $pins
}

# Input/output delays on internal pins make explicit, zero-origin data probes.
# A clock probe includes the real Liberty clock-to-Q arc from an ideal clock
# directly at CLK. Internal load-pin slew annotations retain native downstream
# driver/RC calculation; annotating output drivers would bypass load-slew RC.
proc pwm_physical_path {source target mode from_edge to_edge {clock_probe 0} {through {}}} {
    if {$clock_probe} {
        create_clock -name physical_launch -period 1000 $source
        set_clock_transition -min 0 [get_clocks physical_launch]
        set_clock_transition -max 3 [get_clocks physical_launch]
    } else {
        if {[get_property $source direction] ne "input"} {
            error "Physical waveform injection requires a real cell input"
        }
        set_input_delay 0 -clock physical_virtual $source
        if {[sta::Pin_is_top_level_port $source]} {
            set port [get_ports [get_full_name $source]]
            set_input_transition -min 0 $port
            set_input_transition -max 3 $port
        } else {
            foreach vertex [sta::Pin_vertices $source] {
                foreach rf {rise fall} {
                    sta::set_annotated_slew $vertex [sta::cmd_corner] min $rf 0
                    sta::set_annotated_slew $vertex [sta::cmd_corner] max $rf 3e-9
                }
            }
        }
    }
    set_output_delay 0 -clock physical_virtual $target
    set args [list -${from_edge}_from $source -${to_edge}_to $target \
        -path_delay $mode -unconstrained]
    if {$through ne {}} {lappend args -through $through}
    set paths [find_timing_paths {*}$args]
    if {[llength $paths] != 1} {
        error "Missing/ambiguous $mode $from_edge->$to_edge physical path: [get_full_name $source] -> [get_full_name $target]"
    }
    set path [lindex $paths 0]
    set expected_start $source
    if {$clock_probe} {
        set cell [get_cells -of_objects $source]
        set expected_start [pwm_pin [get_full_name $cell]/Q]
    }
    if {[get_full_name [get_property $path startpoint]] ne [get_full_name $expected_start] ||
        [get_full_name [get_property $path endpoint]] ne [get_full_name $target]} {
        error "Physical probe endpoints: [get_full_name [get_property $path startpoint]] -> [get_full_name [get_property $path endpoint]], expected [get_full_name $expected_start] -> [get_full_name $target]"
    }
    set points [get_property $path points]
    # Every launch is at zero, including the rising edge of physical_launch.
    # Do not subtract the Q arrival: it contains the required clock-to-Q delay.
    set result [dict create delay [get_property [lindex $points end] arrival] \
        slew [expr {1e9 * [sta::Vertex_slew_corner \
            [lindex [sta::Pin_vertices $target] 0] $to_edge [sta::cmd_corner] $mode]}]]
    unset_output_delay -clock physical_virtual $target
    if {$clock_probe} {
        delete_clock [get_clocks physical_launch]
    } else {
        unset_input_delay -clock physical_virtual $source
        sta::remove_delay_slew_annotations
    }
    return $result
}

# Recovery tables are nonmonotonic in both slews. Combine maximum release
# arrival with the characterized full-table recovery envelope, including the
# zero-slew boundary, rather than crediting an optimistic associated slew.
proc pwm_reset_recovery {source reset first_clock recovery} {
    set release [pwm_physical_delay $source $reset max rise rise 1]
    return [expr {$first_clock - $release - $recovery}]
}

proc pwm_physical_delay {source target mode from_edge to_edge {clock_probe 0} {through {}}} {
    return [dict get [pwm_physical_path $source $target $mode $from_edge $to_edge $clock_probe $through] delay]
}

proc pwm_physical_margin {name margin} {
    global pwm_physical_margins
    if {![dict exists $pwm_physical_margins $name] ||
        $margin < [dict get $pwm_physical_margins $name]} {
        dict set pwm_physical_margins $name $margin
    }
    # 250 ps guardband is in addition to the 5% early/late delay derates.
    if {$margin < 0.250} {error "PLL physical $name margin $margin ns < 0.250 ns"}
}

proc pwm_tap_pin {code} {
    if {$code == 0} {
        return [pwm_pin {pll.dco.g_fixed_delay[3].delay_cell/I}]
    }
    return [pwm_pin [format {pll.dco.g_tunable_delay[%d].delay_cell/I} [expr {$code + 3}]]]
}

proc pwm_tune_case {code} {
    global pwm_tune_q
    set gray [expr {$code ^ ($code >> 1)}]
    for {set bit 0} {$bit < 4} {incr bit} {
        set_case_analysis [expr {($gray >> $bit) & 1}] [lindex $pwm_tune_q $bit]
    }
}

proc pwm_run_physical_checks {} {
    global env corner_name pwm_tune_q pwm_physical_margins
    set corner_name $env(_CURRENT_CORNER_NAME)
    if {![info exists env(_CURRENT_SPEF_BY_CORNER)]} {
        error "PLL physical proof requires extracted parasitics"
    }
    define_corners $corner_name
    foreach lib $env(_CURRENT_CORNER_LIBS) {read_liberty -corner $corner_name $lib}
    read_verilog $env(CURRENT_NL)
    link_design $env(DESIGN_NAME)
    read_spef -corner $corner_name $env(_CURRENT_SPEF_BY_CORNER)
    set_cmd_units -time ns -capacitance pF
    set sta_report_default_digits 6
    source [file join [file dirname [info script]] pll_sta.tcl]
    source [file join [file dirname [info script]] clock_corners.tcl]
    set half_period [expr {$oscillator_period / 2.0}]
    delete_clock -all
    create_clock -name physical_virtual -period 1000
    set_timing_derate -early 0.950
    set_timing_derate -late 1.050
    set pwm_physical_margins {}

    # Break each deliberate feedback loop only in this independent proof graph.
    # Each measured loop segment remains intact and retains its extracted nets.
    set ring_cell [get_cells pll.dco.ring_inv1]
    set_disable_timing $ring_cell -from I -to ZN
    foreach cell [get_cells {pll.pfd_reference pll.pfd_feedback}] {
        set_disable_timing $cell -from RN -to Q
    }
    set ring_root [pwm_pin pll.dco.ring_inv2/I]
    set ring_end [pwm_pin pll.dco.ring_inv1/I]
    set enable [pwm_pin pll.dco.enable_driver/Z]
    # Include real manager CLK->Q and its output SPEF before every cloned reset
    # branch. Its ideal local launch clock spans the actual 0..3 ns CLK slew.
    set reset_source [pwm_reg_pins {^pll[.]enable$} CLK 1]
    set guard_root [pwm_pin pll.dco.tuning_guard/Z]
    set dco_root [pwm_pin pll.dco.clock_driver/Z]
    set dco_launch [pwm_pin pll.dco.clock_driver/I]
    set pwm_tune_q [pwm_reg_pins {^pll[.]dco[.]tune_active\[[0-3]\]$} Q 4]
    set tune_clk [pwm_reg_pins {^pll[.]dco[.]tune_active\[[0-3]\]$} CLK 4]
    set reset_pins [pwm_reg_pins {^pll[.](dco_binary_count\[[0-6]\]|dco_gray_count\[[0-5]\]|feedback_div_count\[[01]\]|feedback_clk)$} RN 16]
    lappend reset_pins {*}[pwm_reg_pins {^pll[.]dco[.]tune_(meta|active)\[[0-3]\]$} R 8]
    set pfd_rn [list [pwm_pin pll.pfd_reference/RN] [pwm_pin pll.pfd_feedback/RN]]
    set reset_cells {}
    foreach pin [concat $reset_pins $pfd_rn] {
        lappend reset_cells [get_property [get_cells -of_objects $pin] ref_name]
    }
    set lib_args {}
    foreach lib $env(_CURRENT_CORNER_LIBS) {lappend lib_args --lib $lib}
    set limits [exec python3 [file join [file dirname [info script]] pll_liberty_limits.py] \
        {*}$lib_args {*}[lsort -unique $reset_cells]]
    set recovery_limits {}
    set pulse_limits {}
    foreach {cell recovery pulse} $limits {
        dict set recovery_limits $cell $recovery
        dict set pulse_limits $cell $pulse
    }

    # These orderings are physical bit identities, not assumptions about the
    # order in which a netlist traversal happened to enumerate registers.
    for {set bit 0} {$bit < 4} {incr bit} {
        lset pwm_tune_q $bit [pwm_reg_pins [format {^pll[.]dco[.]tune_active\[%d\]$} $bit] Q 1]
        lset tune_clk $bit [pwm_reg_pins [format {^pll[.]dco[.]tune_active\[%d\]$} $bit] CLK 1]
    }

    # Check the clock-latency reserves in the corner-relative CDC budgets.
    # The max-delay constraints already include clock-to-Q, data and setup;
    # launch-clock skew must fit in the unused part of one Gray source period.
    set gray_clk [pwm_reg_pins {^pll[.](dco_gray_count\[[0-5]\]|dco_binary_count\[6\])$} CLK 7]
    set launch_early 1e30
    set launch_late 0
    foreach pin $gray_clk {
        set early [pwm_physical_delay $dco_launch $pin min rise rise]
        set late [pwm_physical_delay $dco_launch $pin max rise rise]
        set launch_early [expr {min($launch_early, $early)}]
        set launch_late [expr {max($launch_late, $late)}]
    }
    pwm_physical_margin gray_launch [expr {$half_period + 0.500 - ($launch_late - $launch_early)}]
    set reference [sta::get_port_pin [get_ports clk]]
    set shadows [pwm_reg_pins {^(core[.])?(period_shadow|duty_shadow.*|full_shadow|depth_shadow|tick_exp)(\[.*)?$} CLK -1]
    if {[llength $shadows] == 0} {error "No physical bundled-data launch clocks"}
    set shadow_late 0
    foreach pin $shadows {
        set delay [pwm_physical_delay $reference $pin max rise rise]
        set shadow_late [expr {max($shadow_late, $delay)}]
    }
    create_clock -name physical_pwm -period 1000 [pwm_pin clock_source_mux/Z]
    set capture_clk [all_registers -clock_pins -clock physical_pwm]
    delete_clock [get_clocks physical_pwm]
    if {[llength $capture_clk] == 0} {error "No physical bundled-data capture clocks"}
    set capture_early 1e30
    # A positively credited latency must exclude the newly included real
    # clock-driver prefix. Subtract its MAX from each full-path MIN.
    set dco_prefix [pwm_physical_delay $dco_launch $dco_root max rise rise]
    foreach pin $capture_clk {
        set delay [pwm_physical_delay $dco_launch $pin min rise rise]
        set capture_early [expr {min($capture_early, $delay)}]
    }
    set sample_late [pwm_physical_delay $dco_launch [pwm_reg_pins {^req_sync\[0\]$} CLK 1] max rise rise]
    # Three periods separate first-stage request sampling and active capture.
    # Request CQ/launch latency is nonnegative and may safely be discarded;
    # subtract the sampling-tree insertion as well as shadow launch insertion.
    pwm_physical_margin bundled_capture [expr {2.0 * $half_period + $capture_early - $dco_prefix - $sample_late - $shadow_late}]
    set_case_analysis 1 $enable

    # Even omitting the last inverter's positive delay, both half-cycles must
    # exceed the primary-clock waveform bound at every tap. Safe switching is
    # checked below, so changing tap cannot bypass the four fixed delay cells.
    set max_half_prefix 0
    for {set code 0} {$code < 16} {incr code} {
        pwm_tune_case $code
        foreach edge {rise fall} {
            set delay [pwm_physical_delay $ring_root $ring_end min $edge $edge]
            pwm_physical_margin half_cycle [expr {$delay - $half_period}]
            set result [pwm_physical_path $ring_root $ring_end max $edge $edge]
            set max_half_prefix [expr {max($max_half_prefix, [dict get $result delay])}]
            pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        }
    }

    # Reset release: the disabled ring has stage1=0 and stage2=1. The direct
    # enable gate therefore cannot create a clock edge. Require the complete
    # fixed-delay path for the first DCO edge, then include the real CTS tree.
    # Guard starts high while disabled; its first rising edge is later still.
    unset_disable_timing $ring_cell -from I -to ZN
    set_disable_timing [get_cells pll.dco.ring_inv2] -from I -to ZN
    unset_case_analysis $enable
    set_case_analysis 1 [pwm_pin pll.dco.feedback_enable/A2]
    pwm_tune_case 8
    set first_clock 1e30
    foreach pin [pwm_reg_pins {^pll[.](dco_binary_count\[[0-6]\]|dco_gray_count\[[0-5]\]|feedback_div_count\[[01]\]|feedback_clk)$} CLK 16] {
        set delay [pwm_physical_delay $reset_source $pin min rise rise 1 \
            [pwm_pin {pll.dco.g_fixed_delay[0].delay_cell/I}]]
        set first_clock [expr {min($first_clock, $delay)}]
    }
    foreach pin $reset_pins {
        set cell [get_property [get_cells -of_objects $pin] ref_name]
        pwm_physical_margin reset_recovery [pwm_reset_recovery $reset_source $pin $first_clock \
            [dict get $recovery_limits $cell]]
    }
    unset_case_analysis [pwm_pin pll.dco.feedback_enable/A2]
    set_case_analysis 1 $enable
    unset_disable_timing [get_cells pll.dco.ring_inv2] -from I -to ZN
    set_disable_timing $ring_cell -from I -to ZN

    # Adjacent binary taps differ in exactly one Gray select bit. At that mux,
    # both inputs must have completed the previous FALL before select changes,
    # and select must settle before either input's next RISE. Checking actual
    # mux input/S pins includes the CTS branches, clock-to-Q and select routing.
    set max_select_delay 0
    for {set old 0} {$old < 16} {incr old} {
        foreach step {-1 1} {
            set next [expr {$old + $step}]
            if {$next < 0 || $next > 15} {continue}
            pwm_tune_case $old
            set old_gray [expr {$old ^ ($old >> 1)}]
            set next_gray [expr {$next ^ ($next >> 1)}]
            set changed [expr {$old_gray ^ $next_gray}]
            set bit 0
            while {$changed != (1 << $bit)} {incr bit}
            if {$bit == 3} {
                set mux pll.dco.g_mux_l4_select
            } else {
                set mux [format {pll.dco.g_mux_l%d[%d].select} \
                    [expr {$bit + 1}] [expr {$old_gray >> ($bit + 1)}]]
            }
            set select [pwm_pin $mux/S]
            set clk [lindex $tune_clk $bit]
            set q [lindex $pwm_tune_q $bit]
            set select_edge [expr {($next_gray & (1 << $bit)) ? "rise" : "fall"}]

            # For the previous wavefront, split the loop at the enable gate so
            # the old tap -> mux -> inverter -> guard -> CLK segment is intact.
            unset_disable_timing $ring_cell -from I -to ZN
            set_disable_timing [get_cells pll.dco.feedback_enable] -from A2 -to Z
            set guard_early [pwm_physical_delay [pwm_tap_pin $old] $clk min fall rise]
            set previous_late 0
            foreach input {I0 I1} {
                # The lower tap's old FALL is no later than the old tap's FALL;
                # anchoring both at zero conservatively overestimates lateness.
                set delay [pwm_physical_delay [pwm_tap_pin [expr {min($old, $next)}]] \
                    [pwm_pin $mux/$input] max fall fall]
                set previous_late [expr {max($previous_late, $delay)}]
            }
            unset_case_analysis $q
            set cq_early [pwm_physical_delay $clk $select min rise $select_edge 1]
            set cq_late [pwm_physical_delay $clk $select max rise $select_edge 1]
            set max_select_delay [expr {max($max_select_delay, $cq_late)}]
            pwm_tune_case $old
            pwm_physical_margin tune_previous_fall [expr {$guard_early + $cq_early - $previous_late}]

            # The next wavefront starts at ring_stage2, after the previous one
            # completed the ring. Split at the ring inverter for this segment.
            unset_disable_timing [get_cells pll.dco.feedback_enable] -from A2 -to Z
            set_disable_timing $ring_cell -from I -to ZN
            set guard_late [pwm_physical_delay $ring_root $clk max fall rise]
            set next_early 1e30
            foreach input {I0 I1} {
                set delay [pwm_physical_delay $ring_root [pwm_pin $mux/$input] min fall rise]
                set next_early [expr {min($next_early, $delay)}]
            }
            pwm_physical_margin tune_next_rise [expr {$next_early - $guard_late - $cq_late}]
        }
    }

    # Close every assumed internal input-slew envelope with native driver/RC
    # calculation. The loop segment already bounded ring_inv1/I for every tap.
    # It also drives all tap inputs; their load is independent of selected tap.
    pwm_tune_case 0
    for {set code 0} {$code < 16} {incr code} {
        foreach edge {rise fall} {
            set opposite [expr {$edge eq "rise" ? "fall" : "rise"}]
            set result [pwm_physical_path $ring_root [pwm_tap_pin $code] max $edge $opposite]
            pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        }
    }
    unset_disable_timing $ring_cell -from I -to ZN
    set_disable_timing [get_cells pll.dco.feedback_enable] -from A2 -to Z
    set max_half_suffix 0
    foreach edge {rise fall} {
        set opposite [expr {$edge eq "rise" ? "fall" : "rise"}]
        set result [pwm_physical_path $ring_end $ring_root max $edge $opposite]
        set max_half_suffix [expr {max($max_half_suffix, [dict get $result delay])}]
        pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        foreach target [list $dco_launch $dco_root] {
            set result [pwm_physical_path $ring_end $target max $edge $opposite]
            pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        }
        set result [pwm_physical_path $ring_root $guard_root max $edge $opposite]
        pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
    }
    set guard_late 0
    foreach clk $tune_clk {
        set delay [pwm_physical_delay $ring_root $clk max fall rise]
        set guard_late [expr {max($guard_late, $delay)}]
    }
    set max_guard_period [expr {2.0 * ($max_half_prefix + $max_half_suffix) + $guard_late}]
    set tune_launch_late 0
    foreach clk [pwm_reg_pins {^pll[.]dco[.]tune_word\[[0-3]\]$} CLK 4] {
        set delay [pwm_physical_delay $reference $clk max rise rise]
        set tune_launch_late [expr {max($tune_launch_late, $delay)}]
    }
    # Source changes only once per eight reference cycles. The entire previous
    # Gray word must reach the active mux before the earliest next source word,
    # so the two-stage crossing cannot skip into a non-adjacent tap.
    pwm_physical_margin tune_update_spacing [expr {8.0 * $env(PWM_PROOF_REF_PERIOD) - \
        $tune_launch_late - ($half_period - 0.500) - 2.0 * $max_guard_period - $max_select_delay}]

    # The first delay input cannot FALL before a PFD Q clears, and Q cannot
    # clear before RN asserts. Omitting those positive delays is conservative.
    # Include real dlyc drive/SPEF, and subtract worst common-assertion skew.
    set first [pwm_pin pll.pfd_reset_delay0/I]
    set delayed [pwm_pin pll.pfd_reset_delay3/I]
    set assert_early 1e30
    set assert_late 0
    foreach pin $pfd_rn {
        set early [pwm_physical_delay $delayed $pin min rise fall]
        set late [pwm_physical_delay $delayed $pin max rise fall]
        set assert_early [expr {min($assert_early, $early)}]
        set assert_late [expr {max($assert_late, $late)}]
        foreach edge {rise fall} {
            set opposite [expr {$edge eq "rise" ? "fall" : "rise"}]
            set result [pwm_physical_path $first $pin max $edge $opposite]
            pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        }
    }
    foreach pin $pfd_rn {
        set cell [get_property [get_cells -of_objects $pin] ref_name]
        set required [expr {max(2.000, [dict get $pulse_limits $cell])}]
        set delay [pwm_physical_delay $first $pin min fall rise]
        pwm_physical_margin pfd_reset_pulse [expr {$delay - ($assert_late - $assert_early) - $required}]
    }
    foreach edge {rise fall} {
        set result [pwm_physical_path $first $delayed max $edge $edge]
        pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
    }
    # Close the first-input waveform envelope for both ways Q can change:
    # normal rising CLK->Q and asynchronous falling RN->Q. Cut the delay chain
    # during these probes, retaining each actual PFD output net and AND gate.
    set delay_cell [get_cells pll.pfd_reset_delay0]
    set_disable_timing $delay_cell -from I -to Z
    set pfd_cells [get_cells {pll.pfd_reference pll.pfd_feedback}]
    for {set i 0} {$i < 2} {incr i} {
        set cell [lindex $pfd_cells $i]
        set other [lindex $pfd_cells [expr {1 - $i}]]
        set_case_analysis 1 [pwm_pin [get_full_name $other]/Q]
        set result [pwm_physical_path [pwm_pin [get_full_name $cell]/CLK] $first max rise rise 1]
        pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        unset_disable_timing $cell -from RN -to Q
        # OpenSTA disables preset/clear propagation globally by default,
        # independently of per-cell disabled timing. Enable it only here.
        sta::set_preset_clr_arcs_enabled 1
        set result [pwm_physical_path [pwm_pin [get_full_name $cell]/RN] $first max fall fall]
        pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
        set_disable_timing $cell -from RN -to Q
        sta::set_preset_clr_arcs_enabled 0
        unset_case_analysis [pwm_pin [get_full_name $other]/Q]
    }
    unset_disable_timing $delay_cell -from I -to Z
    dict for {name margin} $pwm_physical_margins {
        puts [format "PWM_PROOF_MARGIN %s %.6f" $name $margin]
    }
}

if {[catch {pwm_run_physical_checks} message options]} {
    puts stderr "PLL PHYSICAL PROOF FAILED: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
