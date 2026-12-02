# SPDX-License-Identifier: Apache-2.0
# Independent OpenSTA process: measure the physical assumptions behind the
# intentional oscillator/PFD exceptions without changing ordinary signoff STA.
# LibreLane 3.0.14 supplies the same netlist, Liberty corner and extracted SPEF.
# Early/late probes use 0/3 ns launch slews. Keep real downstream Liberty/SPEF
# propagation: no net disconnects or driver-output slew annotations.

proc pwm_pin {name} {
    set pins [get_pins -quiet $name]
    if {[llength $pins] != 1} {error "Expected one physical pin: $name"}
    return $pins
}

# Input/output delays on internal pins make explicit, zero-origin data probes.
# A clock probe includes the real Liberty clock-to-Q arc from an ideal clock
# directly at CLK. Internal load-pin slew annotations retain native downstream
# driver/RC calculation; annotating output drivers would bypass load-slew RC.
proc pwm_physical_path {source target mode from_edge to_edge {clock_probe 0} {through {}} {through_edge {}}} {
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
    if {$through ne {}} {
        set flag [expr {$through_edge eq {} ? "-through" : "-${through_edge}_through"}]
        lappend args $flag $through
    }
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
    set vertices [sta::Pin_vertices $target]
    if {[llength $vertices] != 1} {error "No unique physical vertex at [get_full_name $target]"}
    set delay [pwm_physical_number [get_property [lindex $points end] arrival]]
    set slew [pwm_physical_number [expr {1e9 * [sta::Vertex_slew_corner \
        [lindex $vertices 0] $to_edge [sta::cmd_corner] $mode]}]]
    if {$slew < 0} {error "Negative physical slew at [get_full_name $target]"}
    set result [dict create delay $delay slew $slew]
    unset_output_delay -clock physical_virtual $target
    if {$clock_probe} {
        delete_clock [get_clocks physical_launch]
    } else {
        unset_input_delay -clock physical_virtual $source
        sta::remove_delay_slew_annotations
    }
    return $result
}

proc pwm_physical_number {value} {
    if {![string is double -strict $value] || ![expr {abs($value) < 1e6}]} {
        error "Invalid physical proof value: $value"
    }
    return $value
}

proc pwm_opposite_edge {edge} {
    return [expr {$edge eq "rise" ? "fall" : "rise"}]
}

proc pwm_lib_key {pin} {
    set cell [get_property [get_cells -of_objects $pin] ref_name]
    return "$cell/[file tail [get_full_name $pin]]"
}

# Related and constrained slew are independently worst-cased in the Liberty
# envelopes; a late reset is never credited with an optimistic associated slew.
proc pwm_reset_recovery {source reset first_clock recovery} {
    set release [pwm_physical_path $source $reset max rise rise 1]
    pwm_physical_slew $release
    pwm_physical_margin reset_recovery [expr {$first_clock - [dict get $release delay] - max(0, $recovery)}]
}
proc pwm_physical_delay {source target mode from_edge to_edge {clock_probe 0} {through {}}} {
    return [dict get [pwm_physical_path $source $target $mode $from_edge $to_edge $clock_probe $through] delay]
}

proc pwm_physical_margin {name margin {context {}}} {
    pwm_physical_number $margin
    global pwm_physical_margins
    if {![dict exists $pwm_physical_margins $name] ||
        $margin < [dict get $pwm_physical_margins $name]} {
        dict set pwm_physical_margins $name $margin
    }
    # 250 ps guardband is in addition to the 5% early/late delay derates.
    if {$margin < 0.250} {
        set suffix [expr {$context eq {} ? "" : " $context"}]
        error "PLL physical $name margin $margin ns < 0.250 ns$suffix"
    }
}

proc pwm_physical_slew {result} {
    pwm_physical_margin source_slew [expr {3.000 - [dict get $result slew]}]
}

# Lower bounds on rise->fall and fall->rise separations at the launch point.
# With extracted path bounds for both edges, conservatively subtract the
# latest leading edge and add the earliest trailing edge at the real receiver.
proc pwm_check_clock {source sink inverted rise_gap fall_gap limits {period 0} {clock_probe 0}} {
    foreach edge {rise fall} other {fall rise} {
        set from [expr {$clock_probe ? "rise" : ($inverted ? $other : $edge)}]
        set early($edge) [pwm_physical_delay $source $sink min $from $edge $clock_probe]
        set result [pwm_physical_path $source $sink max $from $edge $clock_probe]
        pwm_physical_slew $result
        set late($edge) [dict get $result delay]
    }
    if {$inverted} {
        lassign [list $fall_gap $rise_gap] rise_gap fall_gap
    }
    if {$limits ne {}} {
        set high [expr {$rise_gap + $early(fall) - $late(rise)}]
        set low [expr {$fall_gap + $early(rise) - $late(fall)}]
        pwm_physical_margin clock_pulse [expr {$high - [dict get $limits high]}]
        pwm_physical_margin clock_pulse [expr {$low - [dict get $limits low]}]
        set period [expr {max($period, [dict get $limits period])}]
    }
    foreach edge {rise fall} {
        pwm_physical_margin clock_period [expr {$rise_gap + $fall_gap + $early($edge) - $late($edge) - $period}]
    }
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
    # Launch the real manager CLK->Q before every cloned reset branch.
    set reset_source [pwm_reg_pins {^pll[.]enable$} CLK 1]
    set guard_root [pwm_pin pll.dco.tuning_guard/Z]
    set dco_root [pwm_pin pll.dco.clock_driver/Z]
    set dco_launch [pwm_pin pll.dco.clock_driver/I]
    set pwm_tune_q [pwm_reg_pins {^pll[.]dco[.]tune_active\[[0-3]\]$} Q 4]
    set tune_clk [pwm_reg_pins {^pll[.]dco[.]tune_active\[[0-3]\]$} CLK 4]
    set dco_regs {^pll[.](dco_binary_count\[[0-6]\]|dco_gray_count\[[0-5]\]|feedback_div_count\[[01]\]|feedback_clk)$}
    set tune_regs {^pll[.]dco[.]tune_(meta|active)\[[0-3]\]$}
    set dco_clks [pwm_reg_pins $dco_regs CLK 16]
    set guard_clks [pwm_reg_pins $tune_regs CLK 8]
    set dco_resets [pwm_reg_pins $dco_regs RN 16]
    set guard_resets [pwm_reg_pins $tune_regs R 8]
    set pfd_ref_clk [pwm_pin pll.pfd_reference/CLK]
    set pfd_fb_clk [pwm_pin pll.pfd_feedback/CLK]
    set fb_div_clk [pwm_reg_pins {^pll[.]feedback_clk$} CLK 1]
    set phase_data [pwm_reg_pins {^pll[.]phase_sample\[[01]\]$} D 2]
    set phase_clk [pwm_reg_pins {^pll[.]phase_sample\[[01]\]$} CLKN 2]
    set pfd_rn [list [pwm_pin pll.pfd_reference/RN] [pwm_pin pll.pfd_feedback/RN]]
    set reset_pins [concat $dco_resets $guard_resets $pfd_rn]
    set pwm_select [pwm_pin clock_source_mux/S]
    create_clock -name physical_pwm -period 1000 [pwm_pin clock_source_mux/Z]
    set capture_clk [all_registers -clock_pins -clock physical_pwm]
    delete_clock [get_clocks physical_pwm]
    set sample_clk [pwm_reg_pins {^req_sync\[0\]$} CLK 1]
    foreach pin $capture_clk {
        if {[file tail [get_full_name $pin]] ne "CLK"} {
            error "PWM clock proof assumes only rising-edge sinks: [get_full_name $pin]"
        }
    }
    if {[get_full_name $sample_clk] ni [lmap pin $capture_clk {get_full_name $pin}]} {
        error "PWM request sampler missing from physical capture tree"
    }
    set ref_period [pwm_physical_number $env(PWM_PROOF_REF_PERIOD)]
    if {$ref_period <= 0} {error "Invalid reference waveform period"}
    set lib_keys [lmap pin [concat $reset_pins $dco_clks $guard_clks $capture_clk $phase_data \
        $phase_clk [list $pfd_ref_clk $pfd_fb_clk]] {pwm_lib_key $pin}]
    set lib_args {}
    foreach lib $env(_CURRENT_CORNER_LIBS) {lappend lib_args --lib $lib}
    set limits [exec python3 [file join [file dirname [info script]] pll_liberty_limits.py] \
        {*}$lib_args --slew 3.000 {*}[lsort -unique $lib_keys]]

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
    foreach {selected source period} [list 0 $reference $ref_period 1 $dco_launch $oscillator_period] {
        set_case_analysis $selected $pwm_select
        set capture_early 1e30
        foreach pin $capture_clk {
            set delay [pwm_physical_delay $source $pin min rise rise]
            set capture_early [expr {min($capture_early, $delay)}]
        }
        set sample_late [pwm_physical_delay $source $sample_clk max rise rise]
        set prefix_spread 0
        if {$selected} {
            set prefix_min [pwm_physical_delay $dco_launch $dco_root min rise rise]
            set prefix_max [pwm_physical_delay $dco_launch $dco_root max rise rise]
            set prefix_spread [expr {max(0, $prefix_max - $prefix_min)}]
        }
        # Three intervals separate request sampling and capture. The DCO
        # period is defined at its driver output: remove the prefix with
        # opposite bounds for the early capture and late sampling offsets.
        set data_bound [expr {2.0 * min($oscillator_period, $ref_period)}]
        pwm_physical_margin bundled_capture [expr {3.0 * $period - $data_bound + \
            $capture_early - $sample_late - $shadow_late - $prefix_spread}]
    }
    unset_case_analysis $pwm_select
    set_case_analysis 1 $enable

    # Even omitting the last inverter's positive delay, both half-cycles must
    # exceed the primary-clock waveform bound at every tap. Safe switching is
    # checked below, so changing tap cannot bypass the four fixed delay cells.
    set min_half_prefix(rise) 1e30
    set min_half_prefix(fall) 1e30
    set max_half_prefix 0
    for {set code 0} {$code < 16} {incr code} {
        pwm_tune_case $code
        foreach edge {rise fall} {
            set delay [pwm_physical_delay $ring_root $ring_end min $edge $edge]
            set min_half_prefix($edge) [expr {min($min_half_prefix($edge), $delay)}]
            pwm_physical_margin half_cycle [expr {$delay - $half_period}]
            set result [pwm_physical_path $ring_root $ring_end max $edge $edge]
            set max_half_prefix [expr {max($max_half_prefix, [dict get $result delay])}]
            pwm_physical_slew $result
        }
    }

    # Startup: four fixed delays must elapse before the first DCO rise.
    # Guard starts high, so its first rise uses the following ring transition.
    set ring_inv2 [get_cells pll.dco.ring_inv2]
    set feedback_gate [get_cells pll.dco.feedback_enable]
    set feedback_input [pwm_pin pll.dco.feedback_enable/A2]
    set fixed_input [pwm_pin {pll.dco.g_fixed_delay[0].delay_cell/I}]
    set pfd_delayed_output [pwm_pin pll.pfd_reset_delay3/Z]
    unset_disable_timing $ring_cell -from I -to ZN
    set_disable_timing $ring_inv2 -from I -to ZN
    unset_case_analysis $enable
    set_case_analysis 1 $feedback_input
    # Both PFD outputs and their delayed AND are low after the reset drain.
    set_case_analysis 0 $pfd_delayed_output
    pwm_tune_case 8
    set first_ring [pwm_physical_delay $reset_source $ring_end min rise fall 1 $fixed_input]
    set first_dco 1e30
    foreach pin $dco_clks {
        set delay [pwm_physical_delay $reset_source $pin min rise rise 1 $fixed_input]
        set first_dco [expr {min($first_dco, $delay)}]
        if {[get_full_name $pin] eq [get_full_name $fb_div_clk]} {set first_div $delay}
    }
    foreach pin $dco_resets {
        pwm_reset_recovery $reset_source $pin $first_dco [dict get $limits [pwm_lib_key $pin] recovery]
    }
    set first_feedback [expr {$first_div + [pwm_physical_delay $fb_div_clk $pfd_fb_clk min rise rise 1]}]
    lassign $pfd_rn pfd_ref_rn pfd_fb_rn
    pwm_reset_recovery $reset_source $pfd_fb_rn $first_feedback \
        [dict get $limits [pwm_lib_key $pfd_fb_rn] recovery]
    set manager_early [pwm_physical_delay $reference $reset_source min rise rise]
    set manager_result [pwm_physical_path $reference $reset_source max rise rise]
    pwm_physical_slew $manager_result
    set manager_late [dict get $manager_result delay]
    set pfd_ref_early [pwm_physical_delay $reference $pfd_ref_clk min rise rise]
    set pfd_ref_late [pwm_physical_delay $reference $pfd_ref_clk max rise rise]
    pwm_reset_recovery $reset_source $pfd_ref_rn [expr {$ref_period + $pfd_ref_early - $manager_late}] \
        [dict get $limits [pwm_lib_key $pfd_ref_rn] recovery]
    set pfd_release_early [pwm_physical_delay $reset_source $pfd_ref_rn min rise rise 1]
    pwm_physical_margin reset_removal [expr {$manager_early + $pfd_release_early - $pfd_ref_late - \
        max(0, [dict get $limits [pwm_lib_key $pfd_ref_rn] removal])}]

    set drain [expr {8.0 * $ref_period + $manager_early - $manager_late}]
    set pfd_assert_late 0
    set removal_wait 0
    foreach pin $reset_pins {
        set asserted [pwm_physical_path $reset_source $pin max rise fall 1]
        pwm_physical_slew $asserted
        set assert_delay [dict get $asserted delay]
        dict set assertion_delay [get_full_name $pin] $assert_delay
        set released [pwm_physical_delay $reset_source $pin min rise rise 1]
        set reset_limits [dict get $limits [pwm_lib_key $pin]]
        pwm_physical_margin reset_pulse [expr {$drain + $released - $assert_delay - [dict get $reset_limits low]}]
        set removal_wait [expr {max($removal_wait, [dict get $reset_limits removal] - $released)}]
        if {[get_full_name $pin] in [list [get_full_name $pfd_ref_rn] [get_full_name $pfd_fb_rn]]} {
            set pfd_assert_late [expr {max($pfd_assert_late, $assert_delay)}]
        }
    }
    set gate_off [pwm_physical_path $reset_source $fixed_input max rise fall 1]
    pwm_physical_slew $gate_off

    # Disabling presets/clears the active code asynchronously. The resulting
    # non-adjacent select changes are allowed only here, under held reset.
    # Bound their settling before crediting the startup drain.
    set select_reset_late 0
    sta::set_preset_clr_arcs_enabled 1
    for {set bit 0} {$bit < 4} {incr bit} {
        set reset [pwm_reg_pins [format {^pll[.]dco[.]tune_active\[%d\]$} $bit] R 1]
        unset_case_analysis [lindex $pwm_tune_q $bit]
        set edge [expr {$bit < 2 ? "fall" : "rise"}]
        for {set index 0} {$index < (8 >> $bit)} {incr index} {
            set mux pll.dco.g_mux_l4_select
            if {$bit < 3} {
                set mux [format {pll.dco.g_mux_l%d[%d].select} [expr {$bit + 1}] $index]
            }
            set result [pwm_physical_path $reset [pwm_pin $mux/S] max fall $edge]
            set select_reset_late [expr {max($select_reset_late, \
                [dict get $assertion_delay [get_full_name $reset]] + [dict get $result delay] + \
                [dict get $result slew])}]
        }
        pwm_tune_case 8
    }
    sta::set_preset_clr_arcs_enabled 0
    unset_case_analysis $feedback_input
    unset_case_analysis $pfd_delayed_output
    unset_disable_timing $ring_inv2 -from I -to ZN
    set_disable_timing $feedback_gate -from A2 -to Z
    # The disable edge has to drain the entire longest selected branch. An
    # immediately preceding in-flight edge is bounded by the same worst path.
    set tail_off 0
    for {set code 0} {$code < 16} {incr code} {
        pwm_tune_case $code
        foreach edge {rise fall} {
            set delay [pwm_physical_delay $fixed_input $ring_end max $edge [pwm_opposite_edge $edge]]
            set tail_off [expr {max($tail_off, $delay)}]
        }
    }
    set guard_drain 0
    set guard_gap [expr {[pwm_physical_delay $ring_end $ring_root min fall rise] + $min_half_prefix(rise)}]
    set first_guard 1e30
    foreach pin $guard_clks {
        set delay [pwm_physical_delay $ring_end $pin min rise rise]
        set first_guard [expr {min($first_guard, $first_ring + $guard_gap + $delay)}]
        foreach edge {rise fall} {
            set delay [pwm_physical_delay $ring_end $pin max $edge $edge]
            set guard_drain [expr {max($guard_drain, $delay)}]
        }
    }
    set clock_drain $guard_drain
    foreach pin $dco_clks {
        set delay [pwm_physical_delay $ring_end $pin max fall rise]
        set clock_drain [expr {max($clock_drain, $delay)}]
    }
    set fb_clock_drain [expr {[pwm_physical_delay $ring_end $fb_div_clk max fall rise] + \
        [pwm_physical_delay $fb_div_clk $pfd_fb_clk max rise rise 1]}]
    set ring_stopped [expr {max([dict get $gate_off delay], $select_reset_late) + \
        $tail_off + max($clock_drain, $fb_clock_drain)}]
    pwm_physical_margin reset_drain [expr {$drain - $ring_stopped}]
    pwm_physical_margin reset_removal [expr {$drain - $ring_stopped - $removal_wait}]
    foreach pin $guard_resets {
        pwm_reset_recovery $reset_source $pin $first_guard [dict get $limits [pwm_lib_key $pin] recovery]
    }
    unset_disable_timing $feedback_gate -from A2 -to Z
    set_disable_timing $ring_cell -from I -to ZN
    set_case_analysis 1 $enable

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
            set_disable_timing $feedback_gate -from A2 -to Z
            set guard_early [pwm_physical_delay [pwm_tap_pin $old] $clk min fall rise]
            set previous_late 0
            foreach input {I0 I1} {
                # Start at the lesser tap's preceding input; it falls no
                # later than the old tap's preceding input.
                set result [pwm_physical_path [pwm_tap_pin [expr {min($old, $next)}]] \
                    [pwm_pin $mux/$input] max fall fall]
                set previous_late [expr {max($previous_late, [dict get $result delay] + [dict get $result slew])}]
            }
            # The guard feedback through CLK->Q is another timing-graph
            # cycle even with the data loop broken at the enable gate.
            # Isolate the mux select arc from both loops for this probe.
            set_disable_timing $ring_cell -from I -to ZN
            # The guard CLK is driven from ring_root falling regardless of
            # tap. Close its receiver slew separately from the CLK->Q probe.
            set guard [pwm_physical_path $ring_root $clk max fall rise]
            pwm_physical_slew $guard
            unset_case_analysis $q
            set cq_early [pwm_physical_delay $clk $select min rise $select_edge 1]
            set select_result [pwm_physical_path $clk $select max rise $select_edge 1]
            pwm_physical_slew $select_result
            set select_slew [dict get $select_result slew]
            set cq_late [expr {[dict get $select_result delay] + $select_slew}]
            # GF180 models unconditional positive and negative S->Z arcs.
            # Worst-case both actual output edges, without clamping either
            # chained data input and propagating a spurious constant.
            foreach edge {rise fall} {
                set result [pwm_physical_path $clk [pwm_pin $mux/Z] max rise $edge 1 $select $select_edge]
                set cq_late [expr {max($cq_late, [dict get $result delay] + [dict get $result slew])}]
            }
            set max_select_delay [expr {max($max_select_delay, $cq_late)}]
            pwm_tune_case $old
            pwm_physical_margin tune_previous_fall [expr {$guard_early + $cq_early - $select_slew - $previous_late}] \
                "at tap $old->$next ($mux/S $select_edge)"

            # The next wavefront starts at ring_stage2 after the previous
            # one completed the ring. Both old and new mux inputs must be
            # safe even before their next nominal threshold crossing.
            unset_disable_timing $feedback_gate -from A2 -to Z
            set guard_late [dict get $guard delay]
            set next_early 1e30
            foreach input {I0 I1} {
                set pin [pwm_pin $mux/$input]
                set early [pwm_physical_delay $ring_root $pin min fall rise]
                set result [pwm_physical_path $ring_root $pin max fall rise]
                set next_early [expr {min($next_early, $early - [dict get $result slew])}]
            }
            pwm_physical_margin tune_next_rise [expr {$next_early - $guard_late - $cq_late}] \
                "at tap $old->$next ($mux/S $select_edge)"
        }
    }

    # Close every assumed internal input-slew envelope with native driver/RC
    # calculation. The loop segment already bounded ring_inv1/I for every tap.
    # It also drives all tap inputs; their load is independent of selected tap.
    pwm_tune_case 0
    for {set code 0} {$code < 16} {incr code} {
        foreach edge {rise fall} {
            set result [pwm_physical_path $ring_root [pwm_tap_pin $code] max $edge [pwm_opposite_edge $edge]]
            pwm_physical_slew $result
        }
    }
    unset_disable_timing $ring_cell -from I -to ZN
    set_disable_timing $feedback_gate -from A2 -to Z
    set max_half_suffix 0
    foreach edge {rise fall} {
        set opposite [pwm_opposite_edge $edge]
        set min_suffix [pwm_physical_delay $ring_end $ring_root min $edge $opposite]
        set gap($edge) [expr {$min_suffix + $min_half_prefix($opposite)}]
        set result [pwm_physical_path $ring_end $ring_root max $edge $opposite]
        set max_half_suffix [expr {max($max_half_suffix, [dict get $result delay])}]
        pwm_physical_slew $result
        pwm_physical_slew [pwm_physical_path $ring_end $dco_launch max $edge $opposite]
    }

    # Prove actual clock-pin high/low widths rather than trusting the ideal
    # 50% duty in the SDC. A valid steady tap or a safe adjacent switch both
    # traverse the fixed chain between opposite wavefronts.
    pwm_check_clock $ring_end $dco_root 1 $gap(rise) $gap(fall) {} $oscillator_period
    pwm_check_clock $ring_end $guard_root 0 $gap(rise) $gap(fall) {} $oscillator_period
    foreach pin $dco_clks {
        pwm_check_clock $ring_end $pin 1 $gap(rise) $gap(fall) \
            [dict get $limits [pwm_lib_key $pin]] $oscillator_period
    }
    foreach pin $guard_clks {
        pwm_check_clock $ring_end $pin 0 $gap(rise) $gap(fall) \
            [dict get $limits [pwm_lib_key $pin]] $oscillator_period
    }
    foreach {selected source inverted rise_gap fall_gap period} [list \
            0 $reference 0 [expr {$ref_period / 2.0}] [expr {$ref_period / 2.0}] 0 \
            1 $ring_end 1 $gap(rise) $gap(fall) $oscillator_period] {
        set_case_analysis $selected $pwm_select
        foreach pin $capture_clk {
            pwm_check_clock $source $pin $inverted $rise_gap $fall_gap \
                [dict get $limits [pwm_lib_key $pin]] $period
        }
    }
    unset_case_analysis $pwm_select
    # The feedback divider can toggle on every DCO rise (x2 mode) but never
    # on a falling edge. Translate consecutive launch rises into Q high/low
    # widths with the actual CLK->Q and extracted load.
    set fb_early [pwm_physical_delay $ring_end $fb_div_clk min fall rise]
    set fb_late [pwm_physical_delay $ring_end $fb_div_clk max fall rise]
    set fb_gap [expr {$gap(rise) + $gap(fall) + $fb_early - $fb_late}]
    pwm_check_clock $fb_div_clk $pfd_fb_clk 0 $fb_gap $fb_gap \
        [dict get $limits [pwm_lib_key $pfd_fb_clk]] [expr {2.0 * $oscillator_period}] 1
    pwm_check_clock $reference $pfd_ref_clk 0 [expr {$ref_period / 2.0}] \
        [expr {$ref_period / 2.0}] [dict get $limits [pwm_lib_key $pfd_ref_clk]]
    set phase_capture_early 1e30
    foreach pin $phase_clk {
        set early [pwm_physical_delay $reference $pin min fall fall]
        set phase_capture_early [expr {min($phase_capture_early, $early)}]
        pwm_check_clock $reference $pin 0 [expr {$ref_period / 2.0}] \
            [expr {$ref_period / 2.0}] [dict get $limits [pwm_lib_key $pin]]
    }
    set guard_late 0
    foreach clk $guard_clks {
        set delay [pwm_physical_delay $ring_root $clk max fall rise]
        set guard_late [expr {max($guard_late, $delay)}]
    }
    set max_guard_period [expr {2.0 * ($max_half_prefix + $max_half_suffix) + $guard_late}]
    set tune_launch_late 0
    foreach clk [pwm_reg_pins {^pll[.]dco[.]tune_word\[[0-3]\]$} CLK 4] {
        set delay [pwm_physical_delay $reference $clk max rise rise]
        set tune_launch_late [expr {max($tune_launch_late, $delay)}]
    }
    # Source changes at most once every eight reference cycles. Check room
    # for nominal two-stage transfer and one extra missed sampling edge. This
    # is not a deterministic metastability-resolution bound.
    pwm_physical_margin tune_update_spacing [expr {8.0 * $ref_period - \
        $tune_launch_late - ($half_period - 0.500) - 3.0 * $max_guard_period - $max_select_delay}]

    # The PFD's self-clearing loop guarantees an RN-low pulse, not the phase
    # of its release relative to either independent input clock. These
    # measurements do not waive the underlying recovery/removal aperture.
    set first [pwm_pin pll.pfd_reset_delay0/I]
    set delayed [pwm_pin pll.pfd_reset_delay3/I]
    set assert_early 1e30
    set assert_late 0
    set assert_full_late 0
    foreach pin $pfd_rn {
        set early [pwm_physical_delay $delayed $pin min rise fall]
        set late [pwm_physical_delay $delayed $pin max rise fall]
        set assert_early [expr {min($assert_early, $early)}]
        set assert_late [expr {max($assert_late, $late)}]
        foreach edge {rise fall} {
            set result [pwm_physical_path $first $pin max $edge [pwm_opposite_edge $edge]]
            pwm_physical_slew $result
            if {$edge eq "rise"} {
                set assert_full_late [expr {max($assert_full_late, [dict get $result delay])}]
            }
        }
    }
    foreach edge {rise fall} {
        pwm_physical_slew [pwm_physical_path $first $delayed max $edge $edge]
    }
    # Close the first-input waveform envelope for both ways Q can change:
    # normal rising CLK->Q and asynchronous falling RN->Q. Cut the delay chain
    # during these probes, retaining each actual PFD output net and AND gate.
    set delay_cell [get_cells pll.pfd_reset_delay0]
    set_disable_timing $delay_cell -from I -to Z
    set pfd_cells [list [get_cells pll.pfd_reference] [get_cells pll.pfd_feedback]]
    set both_late 0
    set phase_data_late 0
    set clear_early 1e30
    set clear_late 0
    for {set i 0} {$i < 2} {incr i} {
        set cell [lindex $pfd_cells $i]
        set other [lindex $pfd_cells [expr {1 - $i}]]
        set_case_analysis 1 [pwm_pin [get_full_name $other]/Q]
        set result [pwm_physical_path [pwm_pin [get_full_name $cell]/CLK] $first max rise rise 1]
        pwm_physical_slew $result
        set both_late [expr {max($both_late, [dict get $result delay])}]
        unset_disable_timing $cell -from RN -to Q
        # OpenSTA disables preset/clear propagation globally by default,
        # independently of per-cell disabled timing. Enable it only here.
        sta::set_preset_clr_arcs_enabled 1
        set rn [pwm_pin [get_full_name $cell]/RN]
        set result [pwm_physical_path $rn $first max fall fall]
        pwm_physical_slew $result
        set clear_late [expr {max($clear_late, [dict get $result delay])}]
        set clear_early [expr {min($clear_early, [pwm_physical_delay $rn $first min fall fall])}]
        # RTL packs {pfd_up, pfd_down}; include Q routing to the raw sample.
        set sample [pwm_reg_pins [format {^pll[.]phase_sample\[%d\]$} [expr {1 - $i}]] D 1]
        set result [pwm_physical_path $rn $sample max fall fall]
        pwm_physical_slew $result
        set setup [dict get $limits [pwm_lib_key $sample] setup]
        set phase_data_late [expr {max($phase_data_late, [dict get $result delay] + max(0, $setup))}]
        set_disable_timing $cell -from RN -to Q
        sta::set_preset_clr_arcs_enabled 0
        unset_case_analysis [pwm_pin [get_full_name $other]/Q]
    }
    unset_disable_timing $delay_cell -from I -to Z
    set drain_tail [pwm_physical_delay $first $pfd_delayed_output max fall fall]
    pwm_physical_margin reset_drain [expr {$drain - $pfd_assert_late - $clear_late - $drain_tail}]
    # The slower clear must have reached both sample D pins in time for setup
    # at the following midpoint when the reference rising edge completes the
    # pair. A feedback edge may complete the pair at any phase; this bounds
    # its overlap duration, not its aperture against the falling ref edge.
    set half_ref_window [expr {$ref_period / 2.0 + min(0, $phase_capture_early - $pfd_ref_late)}]
    pwm_physical_margin pfd_clear [expr {$half_ref_window - $both_late - $assert_full_late - $phase_data_late}]
    foreach pin $pfd_rn {
        set required [expr {max(2.000, [dict get $limits [pwm_lib_key $pin] low])}]
        set delay [pwm_physical_delay $first $pin min fall rise]
        pwm_physical_margin pfd_reset_pulse [expr {$clear_early + $delay - \
            ($assert_late - $assert_early) - $required}]
    }
    dict for {name margin} $pwm_physical_margins {
        puts [format "PWM_PROOF_MARGIN %s %.6f" $name $margin]
    }
}

if {[catch {pwm_run_physical_checks} message options]} {
    puts stderr "PLL PHYSICAL PROOF FAILED: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
