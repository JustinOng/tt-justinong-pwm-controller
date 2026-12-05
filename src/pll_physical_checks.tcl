# SPDX-License-Identifier: Apache-2.0
# Independent OpenSTA process: prove fixed-ring and dual-edge divider
# waveforms behind the periodic STA model without changing signoff STA.
# LibreLane 3.0.14 supplies the same netlist, Liberty corner and extracted SPEF.
# Early/late probes use 0/3 ns launch slews. Keep real downstream Liberty/SPEF
# propagation: no net disconnects or driver-output slew annotations.

proc pwm_pin {name} {
    set pins [get_pins -quiet $name]
    if {[llength $pins] != 1} {error "Expected one physical pin: $name"}
    return $pins
}

# Input/output delays on internal pins make explicit, zero-origin data probes.
# A clock probe starts a zero-insertion propagated clock directly at CLK or
# CLKN. Annotate the input vertex: OpenSTA's ideal clock slew is not used for
# falling-edge CLK->Q arcs. Keep Q and its RC loads unannotated.
proc pwm_physical_path {source target mode from_edge to_edge {clock_probe 0} {through {}} \
        {origin {}} {branch_origin {}} {extra_origin {}} {launch_slew {}}} {
    global pwm_launch_slews
    set max_slew 3.000
    set source_name [get_full_name $source]
    if {[dict exists $pwm_launch_slews $source_name]} {
        set max_slew [dict get $pwm_launch_slews $source_name]
    }
    set min_slew 0.0
    if {$launch_slew ne {}} {
        if {!$clock_probe || $launch_slew < $min_slew || $launch_slew > $max_slew} {
            error "Invalid interior CLK->Q slew at $source_name: $launch_slew ns"
        }
        set min_slew $launch_slew
        set max_slew $launch_slew
    }
    set requested_slew [expr {$mode eq "min" ? $min_slew : $max_slew}]
    if {[get_property $source direction] ne "input"} {
        error "Physical waveform injection requires a real cell input"
    }
    if {$clock_probe} {
        create_clock -name physical_launch -period 1000 $source
        set_propagated_clock [get_clocks physical_launch]
    } else {
        set_input_delay 0 -clock physical_virtual $source
    }
    if {[sta::Pin_is_top_level_port $source]} {
        set port [get_ports $source_name]
        set_input_transition -min 0 $port
        set_input_transition -max $max_slew $port
    } else {
        set source_vertices [sta::Pin_vertices $source]
        foreach vertex $source_vertices {
            foreach rf {rise fall} {
                sta::set_annotated_slew $vertex [sta::cmd_corner] min $rf [expr {$min_slew * 1e-9}]
                sta::set_annotated_slew $vertex [sta::cmd_corner] max $rf [expr {$max_slew * 1e-9}]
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
    if {$clock_probe} {
        if {[llength $source_vertices] != 1} {error "No unique launch vertex at $source_name"}
        set actual [pwm_physical_number [expr {1e9 * [sta::Vertex_slew_corner \
            [lindex $source_vertices 0] $from_edge [sta::cmd_corner] $mode]}]]
        if {abs($actual - $requested_slew) > 1e-6} {
            error "Physical CLK->Q $mode $from_edge slew at $source_name: $actual ns, expected $requested_slew ns"
        }
    }
    # Preserve real CLK->Q latency. An optional origin subtracts the
    # arrival on this same path, not an independently derated probe.
    set vertices [sta::Pin_vertices $target]
    if {[llength $vertices] != 1} {error "No unique physical vertex at [get_full_name $target]"}
    set delay [pwm_physical_number [get_property [lindex $points end] arrival]]
    set result [dict create delay $delay]
    if {$launch_slew ne {}} {
        set q_vertex [sta::Pin_vertices $expected_start]
        if {[llength $q_vertex] != 1} {error "No unique Q vertex at $source_name"}
        set q_arrival [pwm_physical_number [get_property [lindex $points 0] arrival]]
        dict set result clkq [expr {$q_arrival - ($from_edge eq "fall" ? 500.0 : 0.0)}]
        dict set result q_slew [pwm_physical_number [expr {1e9 * [sta::Vertex_slew_corner \
            [lindex $q_vertex 0] $to_edge [sta::cmd_corner] $mode]}]]
    }
    set origins {}
    foreach {key anchor} [list delay $origin branch_delay $branch_origin extra_delay $extra_origin] {
        if {$anchor ne {}} {dict lappend origins [get_full_name $anchor] $key}
    }
    if {[dict size $origins]} {
        set found {}
        foreach point $points {
            set name [get_full_name [get_property $point pin]]
            if {![dict exists $origins $name]} {continue}
            if {[dict exists $found $name]} {error "Ambiguous waveform origin $name"}
            dict set found $name 1
            set delta [expr {$delay - [pwm_physical_number [get_property $point arrival]]}]
            foreach key [dict get $origins $name] {dict set result $key $delta}
        }
        foreach name [dict keys $origins] {
            if {![dict exists $found $name]} {error "Missing waveform origin $name"}
        }
    }
    set slew [pwm_physical_number [expr {1e9 * [sta::Vertex_slew_corner \
        [lindex $vertices 0] $to_edge [sta::cmd_corner] $mode]}]]
    if {$slew < 0} {error "Negative physical slew at [get_full_name $target]"}
    dict set result slew $slew
    unset_output_delay -clock physical_virtual $target
    if {$clock_probe} {
        delete_clock [get_clocks physical_launch]
    } else {
        unset_input_delay -clock physical_virtual $source
    }
    sta::remove_delay_slew_annotations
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

proc pwm_physical_margin {name margin {context {}}} {
    pwm_physical_number $margin
    global pwm_physical_margins
    if {![dict exists $pwm_physical_margins $name] ||
        $margin < [lindex [dict get $pwm_physical_margins $name] 0]} {
        dict set pwm_physical_margins $name [list $margin $context]
    }
}

proc pwm_physical_slew {result pin} {
    global pwm_physical_slews pwm_launch_slews
    # The same envelope is used by the Liberty constraint checks and by
    # split-path launches. Check the actual downstream driver and RC slew.
    set name [get_full_name $pin]
    set slew [dict get $result slew]
    pwm_physical_margin source_slew [expr {3.000 - $slew}] $name
    if {$slew > 2.750} {error "PLL physical slew $slew ns exceeds the guarded envelope at $name"}
    if {[dict exists $pwm_launch_slews $name] && $slew > [dict get $pwm_launch_slews $name]} {
        error "PLL physical launch slew at $name no longer encloses $slew ns"
    }
    if {![dict exists $pwm_physical_slews $name] || $slew > [dict get $pwm_physical_slews $name]} {
        dict set pwm_physical_slews $name $slew
    }
}

proc pwm_close_launch_slew {pin} {
    global pwm_physical_slews pwm_launch_slews
    set name [get_full_name $pin]
    dict set pwm_launch_slews $name [expr {[dict get $pwm_physical_slews $name] + 0.250}]
}

proc pwm_report_root_slew {name pin} {
    global env pwm_physical_slews
    set pin_name [get_full_name $pin]
    set slew [dict get $pwm_physical_slews $pin_name]
    puts [format "PWM_PROOF_%s_SLEW_NS %.6f" $name $slew]
    # If ordinary STA uses tighter root transitions, close those as well
    # as the common 3 ns Liberty constraint domain.
    set limit PWM_PROOF_${name}_SLEW_LIMIT
    if {[info exists env($limit)]} {
        pwm_physical_margin source_slew [expr {[pwm_physical_number $env($limit)] - $slew}] $pin_name
    }
}

proc pwm_delay_window {source target from_edge to_edge {clock_probe 0} {through {}}} {
    set early [pwm_physical_path $source $target min $from_edge $to_edge $clock_probe $through]
    set late [pwm_physical_path $source $target max $from_edge $to_edge $clock_probe $through]
    foreach result [list $early $late] {pwm_physical_slew $result $target}
    set bounds [list [dict get $early delay] [dict get $late delay]]
    if {[lindex $bounds 0] > [lindex $bounds 1]} {
        error "Inverted physical delay bounds at [get_full_name $target]: $bounds"
    }
    return $bounds
}

proc pwm_sum_windows {a b} {
    return [list [expr {[lindex $a 0] + [lindex $b 0]}] [expr {[lindex $a 1] + [lindex $b 1]}]]
}

# Compare the threshold crossings at the receiver, not the nominal duty at
# the source. Independent delay bounds cover polarity asymmetry and skew.
proc pwm_shift_window {interval leading trailing} {
    lassign $interval early late
    return [list \
        [expr {$early + [lindex $trailing 0] - [lindex $leading 1]}] \
        [expr {$late eq {} ? {} : $late + [lindex $trailing 1] - [lindex $leading 0]}]]
}

proc pwm_clock_delays {source sink {inverted 0} {clock_probe 0}} {
    set delays {}
    foreach edge {rise fall} {
        set from [expr {$clock_probe ? "rise" : ($inverted ? [pwm_opposite_edge $edge] : $edge)}]
        dict set delays $edge [pwm_delay_window $source $sink $from $edge $clock_probe]
    }
    return $delays
}

proc pwm_clock_waveform {wave delays {inverted 0}} {
    set rise [dict get $delays rise]
    set fall [dict get $delays fall]
    set src_high [dict get $wave [expr {$inverted ? "low" : "high"}]]
    set src_low [dict get $wave [expr {$inverted ? "high" : "low"}]]
    lassign [pwm_shift_window [dict get $wave period] $rise $rise] rise_early rise_late
    lassign [pwm_shift_window [dict get $wave period] $fall $fall] fall_early fall_late
    return [dict create high [pwm_shift_window $src_high $rise $fall] \
        low [pwm_shift_window $src_low $fall $rise] \
        period [list [expr {min($rise_early, $fall_early)}] \
            [expr {$rise_late eq {} ? {} : max($rise_late, $fall_late)}]]]
}

# Signoff STA uses the primary root interval and carries early/late clock
# insertion (including the generated PWM mux) into launch and capture.
# Require the SDC interval at primary roots, and each actual reconstructed
# period and pulse at the receivers against its own Liberty requirements.
proc pwm_check_clock {pin wave limits period} {
    set context [get_full_name $pin]
    foreach width {high low} {
        set required [expr {$limits eq {} ? 0.0 : [dict get $limits $width]}]
        pwm_physical_margin clock_pulse [expr {[lindex [dict get $wave $width] 0] - $required}] "$context $width"
    }
    if {$limits ne {}} {set period [expr {max($period, [dict get $limits period])}]}
    pwm_physical_margin clock_period [expr {[lindex [dict get $wave period] 0] - $period}] $context
}

proc pwm_report_clock_extrema {name waves} {
    set report {}
    foreach width {high low period} {
        set earliest 1e6
        set latest {}
        dict for {pin wave} $waves {
            lassign [dict get $wave $width] early late
            if {$early < $earliest} {
                set earliest $early
                set limiting_pin $pin
            }
            if {$late ne {} && ($latest eq {} || $late > $latest)} {set latest $late}
        }
        lappend report [format "%.6f" $earliest]
        if {$latest ne {}} {lappend report [format "%.6f" $latest]}
        lappend report $limiting_pin
    }
    puts "PWM_PROOF_${name}_SINK_INTERVAL_NS [join $report]"
}

proc pwm_clock_pins {root} {
    create_clock -name physical_discovery -period 1000 $root
    set pins [all_registers -clock_pins -clock physical_discovery]
    delete_clock [get_clocks physical_discovery]
    if {[llength $pins] == 0} {error "No clock sinks at [get_full_name $root]"}
    foreach pin $pins {
        if {[file tail [get_full_name $pin]] ne "CLK"} {
            error "PLL clock proof assumes only rising-edge sinks: [get_full_name $pin]"
        }
    }
    return $pins
}

proc pwm_period_env {name} {
    global env
    set value [pwm_physical_number $env($name)]
    if {$value <= 0} {error "Nonpositive proof period: $name"}
    return $value
}

proc pwm_ring_waveform {a b gate inv1 fixed_delay} {
    # At B (ring_inv1/I), one half-cycle is B -> inverter 1 -> inverter 2
    # -> A (feedback A2), then A -> AND -> delay -> inverter 0 -> B.
    # Alternate the only disabled arc. Both segments keep real pin loads,
    # branches and extracted nets, including the final inverter's delay.
    set_disable_timing $inv1 -from I -to ZN
    unset_disable_timing $gate -from A2 -to Z
    foreach edge {rise fall} {
        dict set prefix $edge [pwm_delay_window $a $b $edge [pwm_opposite_edge $edge] 0 $fixed_delay]
    }
    set_disable_timing $gate -from A2 -to Z
    unset_disable_timing $inv1 -from I -to ZN
    foreach {edge width} {rise high fall low} {
        set suffix [pwm_delay_window $b $a $edge $edge 0 [pwm_pin pll.dco.ring_inv2/I]]
        dict set ring $width [pwm_sum_windows $suffix [dict get $prefix $edge]]
    }
    dict set ring period [pwm_sum_windows [dict get $ring high] [dict get $ring low]]
    return $ring
}

proc pwm_run_physical_checks {} {
    global env pwm_physical_margins pwm_physical_slews pwm_launch_slews
    set corner $env(_CURRENT_CORNER_NAME)
    if {![info exists env(_CURRENT_SPEF_BY_CORNER)]} {
        error "PLL physical proof requires extracted parasitics"
    }
    define_corners $corner
    foreach lib $env(_CURRENT_CORNER_LIBS) {read_liberty -corner $corner $lib}
    read_verilog $env(CURRENT_NL)
    link_design $env(DESIGN_NAME)
    read_spef -corner $corner $env(_CURRENT_SPEF_BY_CORNER)
    set_cmd_units -time ns -capacitance pF
    set dir [file dirname [info script]]
    source [file join $dir pll_sta.tcl]
    source [file join $dir pll_oddr_checks.tcl]
    set ref_period [pwm_period_env PWM_PROOF_REF_PERIOD]
    if {$ref_period > 250.0} {error "PLL physical proof must cover a 4 MHz reference"}
    set raw_period [pwm_period_env PWM_PROOF_RAW_PERIOD]
    set raw_high [pwm_period_env PWM_PROOF_RAW_HIGH]
    set pll_period [pwm_period_env PWM_PROOF_PLL_PERIOD]
    create_clock -name physical_virtual -period 1000
    set_timing_derate -early 0.950
    set_timing_derate -late 1.050
    set pwm_physical_margins {}
    set pwm_physical_slews {}
    set pwm_launch_slews {}

    set gate [get_cells pll.dco.feedback_enable]
    set enable [pwm_pin pll.dco.enable_driver/Z]
    set fixed_delay [pwm_pin pll.dco.fixed_delay/I]
    set inv1 [get_cells pll.dco.ring_inv1]
    set a [pwm_pin pll.dco.feedback_enable/A2]
    set b [pwm_pin pll.dco.ring_inv1/I]
    set raw [pwm_pin pll.dco.clock_driver/Z]
    set manager [pwm_reg_pins {^pll[.]enable$} CLK 1]
    set reference [sta::get_port_pin [get_ports clk]]
    set_disable_timing $inv1 -from I -to ZN
    pwm_delay_window $reference $manager rise rise
    pwm_close_launch_slew $manager
    set_disable_timing $gate -from A2 -to Z
    unset_disable_timing $inv1 -from I -to ZN
    # After the eight-reference drain, B is high, raw is low and A is
    # high. Launch the actual reconstructed first falling B transition
    # through the fixed delay, with its entire start path intact. Requiring
    # the output gate already enabled makes first and steady pulses use
    # exactly the same path, including the first high and first period.
    set_case_analysis 1 $a
    set output_enable [pwm_pin pll.dco.output_gate/A2]
    set output_data [pwm_pin pll.dco.output_gate/A1]
    set result [pwm_physical_path $manager $output_enable max rise rise 1]
    pwm_physical_slew $result $output_enable
    lassign [pwm_delay_window $manager $output_data rise rise 1 $fixed_delay] first_data first_data_late
    pwm_physical_margin startup_gate [expr {$first_data - [dict get $result delay] - [dict get $result slew]}]
    pwm_delay_window $manager $b rise fall 1 $fixed_delay
    lassign [pwm_delay_window $manager $raw rise rise 1 $fixed_delay] early late
    puts [format "PWM_PROOF_RAW_STARTUP_NS %.6f %.6f" $early $late]
    foreach pin [concat [pwm_reg_pins {^pll[.](raw_ready|datapath_ready)$} CLK 2] \
        [pwm_pin pll.oddr_first_ff/CLK] [pwm_pin pll.oddr_low_ff/CLK] [pwm_pin pll.oddr_high_ff/CLKN]] {
        pwm_delay_window $manager $pin rise rise 1 $fixed_delay
    }
    unset_case_analysis $a

    # First enclose both split launches in the 3 ns Liberty envelope, then
    # tighten to the native incoming slew plus the same 250 ps guard. B's
    # incoming startup edge is included before choosing the tightened bound.
    set_case_analysis 1 $enable
    pwm_ring_waveform $a $b $gate $inv1 $fixed_delay
    pwm_close_launch_slew $a
    pwm_close_launch_slew $b
    set ring [pwm_ring_waveform $a $b $gate $inv1 $fixed_delay]
    set raw_wave [pwm_clock_waveform $ring [pwm_clock_delays $b $raw 1] 1]
    puts [format "PWM_PROOF_RAW_INTERVAL_NS %.6f %.6f %.6f %.6f %.6f %.6f" \
        {*}[dict get $raw_wave high] {*}[dict get $raw_wave low] {*}[dict get $raw_wave period]]
    pwm_check_oddr $a $b $enable $raw $raw_wave $ring $fixed_delay $manager $reference \
        [file join $dir pll_liberty_limits.py] $ref_period $raw_period $raw_high $pll_period
    unset_disable_timing $gate -from A2 -to Z
    # Report all measured margins, but never accept a result without the
    # 250 ps guardband in addition to 5% early/late delay derates.
    set failures {}
    dict for {name bound} $pwm_physical_margins {
        lassign $bound margin context
        puts [format "PWM_PROOF_MARGIN %s %.6f" $name $margin]
        if {$margin < 0.250} {lappend failures [format "%s %.6f ns (%s)" $name $margin $context]}
    }
    if {[llength $failures]} {error "PLL physical margins below 0.250 ns: [join $failures {; }]"}
}

if {[catch {pwm_run_physical_checks} message options]} {
    puts stderr "PLL PHYSICAL PROOF FAILED: $message"
    puts stderr [dict get $options -errorinfo]
    exit 1
}
