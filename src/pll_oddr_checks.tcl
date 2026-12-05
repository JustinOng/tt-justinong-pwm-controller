# SPDX-License-Identifier: Apache-2.0
# Extracted timing obligations of the dual-edge output word and native bank gate.

proc pwm_flip_wave {wave} {
    return [dict create high [dict get $wave low] low [dict get $wave high] period [dict get $wave period]]
}

proc pwm_clk_to_pin {source sink launch output mode {through {}} {launch_slew {}}} {
    set result [pwm_physical_path $source $sink $mode $launch $output 1 $through {} {} {} $launch_slew]
    # A falling edge of the 1000 ns source clock is at +500 ns. Subtract
    # the launch timestamp, not Q arrival, to retain C->Q and extracted RC.
    if {$launch eq "fall"} {
        dict set result delay [expr {[dict get $result delay] - 500.0}]
    }
    return $result
}

proc pwm_window {source sink launch output {through {}}} {
    set interval {}
    foreach mode {min max} {
        set result [pwm_clk_to_pin $source $sink $launch $output $mode $through]
        pwm_physical_slew $result $sink
        lappend interval [dict get $result delay]
    }
    if {[lindex $interval 1] < [lindex $interval 0]} {error "Inverted dual-edge delay at [get_full_name $sink]"}
    return $interval
}

# Read both the delay and transition grid of the actual CLK->Q arc. The
# native GF180 tables interpolate between slew knots; endpoints alone miss
# non-monotone Q transitions. Take their union before doing loaded probes.
proc pwm_oddr_clkq_axes {lib_path libs pins} {
    set keys [lsort -unique [lmap pin $pins {pwm_lib_key $pin}]]
    return [exec python3 -c {
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).parent))
from pll_liberty_limits import attr, groups, quoted_rows

keys = sys.argv[2].split()
found = {}
for filename in sys.argv[3:]:
    for _, library in groups(Path(filename).read_text(), "library"):
        templates = dict(groups(library, "lu_table_template"))
        for cell, body in groups(library, "cell"):
            for key in keys:
                name, clock = key.split("/")
                if cell != name:
                    continue
                assert key not in found and attr(library, "time_unit") == "1ns", key
                q, = [pin for name, pin in groups(body, "pin") if name == "Q"]
                timing, = [arc for _, arc in groups(q, "timing") if
                           attr(arc, "related_pin") == clock and
                           attr(arc, "timing_type") in ("rising_edge", "falling_edge")]
                knots = set()
                for kind in ("cell_rise", "cell_fall", "rise_transition", "fall_transition"):
                    (template, table), = list(groups(timing, kind))
                    assert attr(templates[template], "variable_1") == "input_net_transition", key
                    axis, = quoted_rows(table, "index_1")
                    assert axis == sorted(set(axis)) and axis[0] >= 0, key
                    knots.update(axis)
                found[key] = sorted(knots)
for key in keys:
    print(key, "{", *found[key], "}")
    } $lib_path $keys {*}$libs]
}

proc pwm_oddr_clkq_envelope {source sink launch edge axes} {
    global pwm_launch_slews
    set cap [dict get $pwm_launch_slews [get_full_name $source]]
    set knots [dict get $axes [pwm_lib_key $source]]
    if {$cap > [lindex $knots end]} {error "ODDR launch exceeds Liberty slew grid at [get_full_name $source]"}
    set inputs {0.0}
    foreach knot $knots {
        if {$knot > 0 && $knot < $cap} {lappend inputs $knot}
    }
    lappend inputs $cap
    set samples {}
    foreach mode {min max} {
        foreach slew $inputs {
            set result [pwm_clk_to_pin $source $sink $launch $edge $mode {} $slew]
            pwm_physical_slew $result $sink
            foreach key {clkq q_slew delay slew} {dict lappend samples $key [dict get $result $key]}
        }
    }
    set bounds {}
    dict for {key values} $samples {
        set values [lsort -real $values]
        dict set bounds $key [list [lindex $values 0] [lindex $values end]]
    }
    puts [format "ODDR_CLKQ_SWEEP_NS %s %s %s %.6f %.6f %.6f %.6f inputs={%s}" \
        [get_full_name $source] $launch $edge {*}[dict get $bounds clkq] \
        {*}[dict get $bounds q_slew] [join $inputs]]
    return $bounds
}

proc pwm_late_sample {ring_b pos_dist neg_clk neg_dist data_windows limits} {
    set raw [pwm_flip_wave $ring_b]
    set launch [dict get $pos_dist rise]
    set capture [dict get $neg_dist fall]
    set high [lindex [pwm_shift_window [dict get $raw high] $launch $capture] 0]
    set low [lindex [pwm_shift_window [dict get $raw low] $capture $launch] 0]
    foreach edge {rise fall} {
        lassign [dict get $data_windows $edge delay] early late
        # POS P_n -> NEG N_n setup, NEG N_n -> next POS P_(n+1) hold.
        # Never substitute half of the nominal raw period for either interval.
        set setup [expr {[dict exists $limits setup_$edge] ? [dict get $limits setup_$edge] : [dict get $limits setup]}]
        set hold [expr {[dict exists $limits hold_$edge] ? [dict get $limits hold_$edge] : [dict get $limits hold]}]
        pwm_physical_margin interp_setup [expr {$high - $late - max(0, $setup)}] $edge
        pwm_physical_margin interp_hold [expr {$low + $early - max(0, $hold)}] $edge
    }
    set wave [pwm_clock_waveform $raw $neg_dist]
    pwm_check_clock $neg_clk $wave $limits 0.0
}


# Choose the smallest slot count matching the known destination polarity.
proc pwm_span_from {ring_b slots a b} {
    set raw [pwm_flip_wave $ring_b]
    if {($slots % 2 != 0) != ($a ne $b)} {incr slots}
    set time [expr {($slots / 2) * [lindex [dict get $raw period] 0]}]
    if {$slots % 2} {
        set width [expr {$a eq "rise" ? "high" : "low"}]
        set time [expr {$time + [lindex [dict get $raw $width] 0]}]
    }
    return $time
}

proc pwm_reconstruct {ring_b half_slots cycle_slots dist} {
    set result {}
    foreach {kind slots leading trailing} [list high $half_slots rise fall low $half_slots fall rise \
            rise_period $cycle_slots rise rise fall_period $cycle_slots fall fall] {
        set earliest 1e6
        foreach a {rise fall} {
            set late [lindex [dict get $dist $a $leading] 1]
            foreach b {rise fall} {
                set early [lindex [dict get $dist $b $trailing] 0]
                set earliest [expr {min($earliest, [pwm_span_from $ring_b $slots $a $b] + $early - $late)}]
            }
        }
        dict set result $kind [list $earliest {}]
    }
    dict set result period [list [expr {min([lindex [dict get $result rise_period] 0], \
        [lindex [dict get $result fall_period] 0])}] {}]
    return $result
}


# Qualification of the isolated, exactly four-load ODDR word clock branch.
proc pwm_oddr_word_exclusive {word} {
    set net [get_nets -of_objects $word]
    set pins [lsort [lmap pin [get_pins -of_objects $net] {get_full_name $pin}]]
    set expected [lsort {pll.oddr_word_driver/Z pll.oddr_first_ff/CLK pll.oddr_low_ff/CLK \
        pll.oddr_high_ff/CLKN pll.pll_phase_mux/S}]
    if {[llength $net] != 1 || $pins ne $expected} {error "ODDR word-clock branch is not exclusive: $pins"}
}

proc pwm_oddr_clock_branch {b origin sink} {
    set result {}
    foreach edge {rise fall} {
        set bounds {}
        set slew {}
        foreach mode {min max} {
            set from [pwm_opposite_edge $edge]
            set path [pwm_physical_path $b $sink $mode $from $edge 0 {} $origin]
            pwm_physical_slew $path $sink
            lappend slew [dict get $path slew]
            lappend bounds [dict get $path delay]
        }
        if {[lindex $bounds 0] > [lindex $bounds 1]} {error "Invalid ODDR branch bounds"}
        dict set result $edge $bounds
        dict set result slew_$edge $slew
    }
    return $result
}

proc pwm_oddr_word_checks {b word ring lib_path libs} {
    global pwm_physical_slews
    pwm_oddr_word_exclusive $word
    set first [pwm_pin pll.oddr_first_ff/CLK]
    set low [pwm_pin pll.oddr_low_ff/CLK]
    set high [pwm_pin pll.oddr_high_ff/CLKN]
    set high_d [pwm_pin pll.oddr_high_ff/D]
    set select [pwm_pin pll.pll_phase_mux/S]
    set i0 [pwm_pin pll.pll_phase_mux/I0]
    set i1 [pwm_pin pll.pll_phase_mux/I1]
    set at_word [pwm_clock_waveform $ring [pwm_clock_delays $b $word 1] 1]
    puts "ODDR_LANE_ORIGIN [get_full_name $word]"
    puts [format "ODDR_WORD_INTERVAL_NS %.6f %.6f %.6f %.6f %.6f %.6f" \
        {*}[dict get $at_word high] {*}[dict get $at_word low] {*}[dict get $at_word period]]
    set word_as_b [pwm_flip_wave $at_word]
    foreach pin [list $first $low $high $select] {
        dict set branch [get_full_name $pin] [pwm_oddr_clock_branch $b $word $pin]
        pwm_close_launch_slew $pin
    }
    set first_dist [dict get $branch [get_full_name $first]]
    set high_dist [dict get $branch [get_full_name $high]]
    set ref [get_property [get_cells -of_objects $high] ref_name]
    set axes [pwm_oddr_clkq_axes $lib_path $libs [list $first $low $high]]
    set lib_args {}
    foreach lib $libs {lappend lib_args --lib $lib}
    set clk_lim [dict get [exec python3 $lib_path {*}$lib_args --slew 3.000 $ref/CLKN] $ref/CLKN]
    foreach edge {rise fall} {
        dict set sample $edge [pwm_oddr_clkq_envelope $first $high_d rise $edge $axes]
    }
    set d_lim [dict get [exec python3 $lib_path {*}$lib_args \
        --slew [expr {[lindex [dict get $sample rise slew] 1] + 0.250}] \
        --fall-slew [expr {[lindex [dict get $sample fall slew] 1] + 0.250}] \
        --related-slew [expr {[dict get $pwm_physical_slews [get_full_name $high]] + 0.250}] $ref/D_fall] $ref/D_fall]
    pwm_late_sample $word_as_b $first_dist $high $high_dist $sample [dict merge $clk_lim $d_lim]
    # Q->data measurements stop at I0/I1. Do not propagate the temporary
    # CLKN test clock back through the side-select mux timing arc.
    set phase_mux [get_cells pll.pll_phase_mux]
    set_disable_timing $phase_mux -from S -to Z
    set s_dist [dict get $branch [get_full_name $select]]
    foreach {lane clk data} [list rise $low $i0 fall $high $i1] {
        lassign [dict get $branch [get_full_name $clk] $lane] clk_early clk_late
        lassign [dict get $s_dist $lane] s_early s_late
        set other [pwm_opposite_edge $lane]
        lassign [dict get $s_dist $other] next_s next_s_late
        lassign [lsort -real [dict get $s_dist slew_$lane]] s_slew_min s_slew_max
        set next_s_slew_max [lindex [lsort -real [dict get $s_dist slew_$other]] end]
        set gap [pwm_span_from $word_as_b 1 $lane $other]
        set level [expr {$lane eq "rise" ? "high" : "low"}]
        set gap_max [lindex [dict get $at_word $level] 1]
        foreach edge {rise fall} {
            set data_bounds [pwm_oddr_clkq_envelope $clk $data $lane $edge $axes]
            lassign [dict get $data_bounds delay] data_early data_late
            lassign [dict get $data_bounds slew] data_slew_min data_slew_max
            set deselect [expr {$clk_early + $data_early - $s_late}]
            set setup [expr {$gap + $next_s - $clk_late - $data_late}]
            # After S($lane) the outgoing data moves; before the next
            # S($other) that same input is incoming. These are signed
            # 50% center separations and native Liberty slew units (ns).
            set deselect_max [expr {$clk_late + $data_late - $s_early}]
            set setup_max [expr {$gap_max + $next_s_late - $clk_early - $data_early}]
            puts [format "ODDR_APERTURE_NS %s %s %.6f %.6f %.6f %.6f %.6f %.6f %.6f %.6f" \
                $lane $edge $deselect $deselect_max $setup $setup_max \
                $s_slew_min $s_slew_max $data_slew_min $data_slew_max]
            pwm_physical_margin oddr_select_deselect [expr {$deselect - $s_slew_max - $data_slew_max}] "$lane/$edge"
            pwm_physical_margin oddr_select_data [expr {$setup - $next_s_slew_max - $data_slew_max}] "$lane/$edge"
        }
    }
    unset_disable_timing $phase_mux -from S -to Z
}

# Three-edge Gray release proof for gray_ready=raw_ready&&datapath_ready.
proc pwm_gray_qualify_gate {ring_b ready_clk ready_dist armed_clk armed_dist} {
    set a1 [pwm_pin pll.gray_release_guard/A1]
    set a2 [pwm_pin pll.gray_release_guard/A2]
    # Armed can park high from the prior run. Its first-edge fall must
    # settle before raw_ready rises from the second edge at the other input.
    set fall [pwm_clk_to_pin $armed_clk $a2 rise fall max]
    pwm_physical_slew $fall $a2
    set rise [pwm_clk_to_pin $ready_clk $a1 rise rise min]
    pwm_physical_slew $rise $a1
    set p [lindex [dict get $ring_b period] 0]
    pwm_physical_margin gray_guard [expr {$p + [lindex $ready_dist 0] + [dict get $rise delay] - \
        [dict get $rise slew] - [lindex $armed_dist 1] - [dict get $fall delay] - [dict get $fall slew]}]
}

proc pwm_gray_release {armed_clk armed_dist reset} {
    # On the third rise, raw_ready was already high. Measure the actual AND
    # and iterated resizer buffers; only its side input is case-constrained.
    set a1 [pwm_pin pll.gray_release_guard/A1]
    set a2 [pwm_pin pll.gray_release_guard/A2]
    set_case_analysis 1 $a1
    set armed [pwm_window $armed_clk $reset rise rise $a2]
    unset_case_analysis $a1
    return [pwm_sum_windows $armed_dist $armed]
}

proc pwm_gray_assert {manager reset} {
    # Worst-case armed remains high throughout the stop transition. Assert
    # must still get to Gray through the raw-ready asynchronous clear.
    set a1 [pwm_pin pll.gray_release_guard/A1]
    set a2 [pwm_pin pll.gray_release_guard/A2]
    set_case_analysis 1 $a2
    sta::set_preset_clr_arcs_enabled 1
    set fall [pwm_window $manager $reset rise fall $a1]
    sta::set_preset_clr_arcs_enabled 0
    unset_case_analysis $a2
    return $fall
}

# Native low-transparent ICG: clock pulses pass or are skipped as full
# periods only after closing the same-domain clock-gating setup/hold checks.
proc pwm_oddr_assert_tied_low {pin} {
    set drivers [get_pins -of_objects [get_nets -of_objects $pin] -filter {direction == output}]
    if {[llength $drivers] != 1 || ![string match *__tiel [get_property [get_cells -of_objects $drivers] ref_name]]} {
        error "Expected unique tied-low clock gate test pin [get_full_name $pin]"
    }
}

proc pwm_oddr_bank_checks {b raw ring raw_period raw_high lib_path libs} {
    global pwm_physical_slews
    set gate [get_cells -quiet pll.pll_bank_gate]
    if {[llength $gate] != 1 || ![string match *__icgtp_4 [get_property $gate ref_name]]} {
        error "Missing native or unexpected PLL bank clock gate"
    }
    set clk [pwm_pin pll.pll_bank_gate/CLK]
    set e [pwm_pin pll.pll_bank_gate/E]
    set te [pwm_pin pll.pll_bank_gate/TE]
    set q [pwm_pin pll.pll_bank_gate/Q]
    pwm_oddr_assert_tied_low $te
    set sinks [pwm_clock_pins $q]
    if {[llength $sinks] != 15} {error "PLL bank clock does not reach exactly 15 expected DFFs"}
    set clk_names [lsort [lmap pin $sinks {get_full_name $pin}]]

    # Real E timing is governed by the actual rising raw launch/capture
    # clocks. Apply the physical guard on slack rather than adding another
    # independent SDC skew penalty; extraction/OCV remain active.
    create_clock -name physical_bank_clk -period $raw_period -waveform [list 0 $raw_high] $raw
    set clk_obj [get_clocks physical_bank_clk]
    # Include the extracted root and startup slew rather than launching
    # the native latch-gating checks with a zero-slew clock in both modes.
    set_clock_transition -min 0.0 $clk_obj
    set_clock_transition -max [expr {[dict get $pwm_physical_slews [get_full_name $raw]] + 0.250}] $clk_obj
    set_propagated_clock $clk_obj
    set raw_clk_names [lmap pin [all_registers -clock physical_bank_clk -clock_pins] {get_full_name $pin}]
    foreach name $clk_names {
        if {$name ni $raw_clk_names} {error "ICG branch not propagated from raw root: $name"}
    }
    foreach {mode metric} {max bank_gate_setup min bank_gate_hold} {
        set paths [find_timing_paths -from $clk_obj -to $e -path_delay $mode]
        if {[llength $paths] != 1} {error "Missing $mode bank gate enable timing path"}
        set path [lindex $paths 0]
        if {[get_full_name [get_property $path endpoint]] ne [get_full_name $e] ||
            ![sta::PathEnd_is_check $path] && ![sta::PathEnd_is_gated_clock $path]} {
            error "Unexpected $mode bank gate enable timing endpoint"
        }
        pwm_physical_margin $metric [get_property $path slack] [get_full_name [get_property $path startpoint]]
    }
    delete_clock $clk_obj

    set args {}
    foreach lib $libs {lappend args --lib $lib}
    set keys [lsort -unique [lmap pin [concat $clk $sinks] {pwm_lib_key $pin}]]
    set bounds [exec python3 $lib_path {*}$args --slew 3.000 {*}$keys]
    set_case_analysis 1 $e
    set bdist [pwm_clock_delays $b $clk 1]
    set wave [pwm_clock_waveform $ring $bdist 1]
    dict for {kind value} [dict get $bounds [pwm_lib_key $clk]] {
        set which [expr {$kind eq "period" ? "bank_gate_period" : "bank_gate_pulse"}]
        pwm_physical_margin $which [expr {[lindex [dict get $wave $kind] 0] - $value}] [get_full_name $clk]
    }
    set bank_waves {}
    set tail 0.0
    foreach sink [concat $q $sinks] {
        set name [get_full_name $sink]
        set delay [pwm_clock_delays $b $sink 1]
        set tail [expr {max($tail, [lindex [dict get $delay rise] 1], [lindex [dict get $delay fall] 1])}]
        set wave [pwm_clock_waveform $ring $delay 1]
        set limit {low 0.0 high 0.0 period 0.0}
        if {$name ne [get_full_name $q]} {
            set limit [dict get $bounds [pwm_lib_key $sink]]
            dict set bank_waves $name $wave
        }
        foreach which {high low period} {
            set margin [expr {[lindex [dict get $wave $which] 0] - [dict get $limit $which]}]
            pwm_physical_margin [expr {$which eq "period" ? "bank_gate_period" : "bank_gate_pulse"}] $margin "$name $which"
        }
    }
    unset_case_analysis $e
    pwm_report_clock_extrema BANK $bank_waves
    return [list $clk_names $tail]
}

proc pwm_oddr_measured_select {b raw s i0 i1 target pll {word {}}} {
    set raw_dist {}
    set pll_dist {}
    set word_dist {}
    foreach lane {rise fall} {
        foreach edge {rise fall} {
            set rising [expr {$edge eq "rise"}]
            set data1 [expr {$lane eq "rise" ? $rising : !$rising}]
            set_case_analysis $data1 $i1
            set_case_analysis [expr {1 - $data1}] $i0
            set raw_window {}
            set pll_window {}
            set word_window {}
            foreach mode {min max} {
                set result [pwm_physical_path $b $target $mode [pwm_opposite_edge $lane] $edge 0 $s $raw $pll $word]
                pwm_physical_slew $result $target
                lappend raw_window [dict get $result delay]
                lappend pll_window [dict get $result branch_delay]
                if {$word ne {}} {lappend word_window [dict get $result extra_delay]}
            }
            foreach window [list $raw_window $pll_window $word_window] {
                if {[llength $window] && [lindex $window 0] > [lindex $window 1]} {
                    error "Inverted selector delay at [get_full_name $target]"
                }
            }
            dict set raw_dist $lane $edge $raw_window
            dict set pll_dist $lane $edge $pll_window
            if {$word ne {}} {dict set word_dist $lane $edge $word_window}
            unset_case_analysis $i0
            unset_case_analysis $i1
        }
    }
    return [list $raw_dist $pll_dist $word_dist]
}

proc pwm_oddr_report_group {group all_paths} {
    if {![dict size $all_paths]} {error "No selector paths for $group"}
    # For each signed pair compute the difference at the same receiver
    # before selecting the worst among receivers. Keep independent OCV of
    # differing S->Z polarity arcs and different clock edge waveforms.
    foreach lane {rise fall} {
        foreach edge {rise fall} {
            set lo 1e6
            set hi -1e6
            dict for {pin path} $all_paths {
                lassign [dict get $path $lane $edge] early late
                set lo [expr {min($lo, $early)}]
                set hi [expr {max($hi, $late)}]
            }
            puts [format "PWM_PROOF_PLL_LANE_NS %s %s %s %.6f %.6f" $group $lane $edge $lo $hi]
        }
    }
    foreach a {rise fall} {
        foreach b {rise fall} {
            foreach from {rise fall} {
                foreach to {rise fall} {
                    set lo 1e6
                    set hi -1e6
                    dict for {pin path} $all_paths {
                        lassign [dict get $path $a $from] a_early a_late
                        lassign [dict get $path $b $to] b_early b_late
                        set dmin [expr {$b_early - $a_late}]
                        set dmax [expr {$b_late - $a_early}]
                        if {$dmin < $lo} {set lo $dmin; set lo_pin $pin}
                        if {$dmax > $hi} {set hi $dmax; set hi_pin $pin}
                    }
                    puts [format "ODDR_PAIR_NS %s %s %s %s %s %.6f %.6f" \
                        $group $a $b $from $to $lo $hi]
                    puts "ODDR_PAIR_LIMIT_NS $group $a $b $from $to $lo_pin $hi_pin"
                }
            }
        }
    }
}

proc pwm_check_oddr {a b enable raw raw_wave ring fixed manager reference lib_path \
        ref_period raw_period raw_high pll_period} {
    set libs $::env(_CURRENT_CORNER_LIBS)
    set lib_args {}
    foreach lib $libs {lappend lib_args --lib $lib}
    set s [pwm_pin pll.pll_phase_mux/S]
    set i0 [pwm_pin pll.pll_phase_mux/I0]
    set i1 [pwm_pin pll.pll_phase_mux/I1]
    set pll [pwm_pll_root]
    set select [pwm_pin clock_source_mux/S]
    set mux [pwm_pin clock_source_mux/Z]
    set word [pwm_pin pll.oddr_word_driver/Z]
    set raw_reset [pwm_reg_pins {^pll[.](raw_ready|raw_reset_pipe\[0\])$} RN 2]
    set ready [pwm_reg_pins {^pll[.]raw_ready$} CLK 1]
    set armed [pwm_reg_pins {^pll[.]datapath_ready$} CLK 1]
    set neg [pwm_reg_pins {^pll[.]oddr_high$} CLK 1]
    set sampler_d [pwm_reg_pins {^pll[.]ref_sync1$} D 1]
    set sampler_clk [pwm_reg_pins {^pll[.]ref_sync1$} CLK 1]
    set phase_gate [get_cells pll.pll_phase_mux]
    set_disable_timing $phase_gate -from S -to Z
    create_clock -name oddr_discovery -period 1000 $raw
    set raw_sinks [all_registers -clock oddr_discovery -clock_pins]
    delete_clock [get_clocks oddr_discovery]
    unset_disable_timing $phase_gate -from S -to Z
    set neg_names {}
    foreach pin $raw_sinks {
        set name [get_full_name $pin]
        switch [file tail $name] {
            CLK {}
            CLKN {lappend neg_names $name}
            default {error "Unexpected raw clock pin: $name"}
        }
    }
    if {[llength $neg_names] != 1 || [lindex $neg_names 0] ne [get_full_name $neg]} {
        error "ODDR raw CLKN qualification does not cover all falling-edge receivers"
    }
    set_case_analysis 0 $select
    set pll_sinks [pwm_clock_pins $pll]
    unset_case_analysis $select
    set pwm_sinks [pwm_clock_pins $mux]
    set gray [pwm_reg_pins {^pll[.](edge_binary\[6\]|edge_gray\[[0-5]\])$} CLK 7]
    set gray_reset [pwm_reg_pins {^pll[.](edge_binary\[[0-6]\]|edge_gray\[[0-5]\])$} RN 13]
    set gray_names [lsort [lmap pin $gray_reset {format "%s/CLK" [file dirname [get_full_name $pin]]}]]
    set gray_launch_names [lmap pin $gray {get_full_name $pin}]
    if {$gray_names ne [lsort [lmap pin $pll_sinks {get_full_name $pin}]]} {
        error "ODDR Gray-counter clocks and reset membership differ"
    }
    set limits [exec python3 $lib_path {*}$lib_args --slew 3.000 \
        {*}[lsort -unique [lmap pin [concat $raw_sinks $pll_sinks $pwm_sinks $raw_reset $gray_reset $sampler_d] {pwm_lib_key $pin}]]]
    set raw_delay [pwm_clock_delays $b $raw 1]
    pwm_physical_margin raw_high [expr {[lindex [dict get $raw_wave high] 0] - $raw_high}]
    pwm_physical_margin raw_period_max [expr {15.625 - [lindex [dict get $raw_wave period] 1]}]
    pwm_check_clock $raw $raw_wave {} $raw_period
    pwm_oddr_word_checks $b $word $ring $lib_path $libs
    lassign [pwm_oddr_bank_checks $b $raw $ring $raw_period $raw_high $lib_path $libs] bank tail
    foreach pin $raw_sinks {
        set name [get_full_name $pin]
        if {$name in $bank} {continue}
        set d [pwm_clock_delays $b $pin 1]
        set tail [expr {max($tail, [lindex [dict get $d rise] 1], [lindex [dict get $d fall] 1])}]
        dict set raw_dist $name $d
        set wave [pwm_clock_waveform $ring $d 1]
        dict set raw_waves $name $wave
        pwm_check_clock $pin $wave [dict get $limits [pwm_lib_key $pin]] 0.0
    }
    pwm_report_clock_extrema RAW $raw_waves
    set od_period [dict get $ring period]
    set steady_min [lindex $od_period 0]
    set steady_max [lindex $od_period 1]
    set ready_dist [dict get $raw_dist [get_full_name $ready] rise]
    set armed_dist [dict get $raw_dist [get_full_name $armed] rise]
    foreach pin [list $ready $armed] {pwm_close_launch_slew $pin}
    pwm_gray_qualify_gate $ring $ready $ready_dist $armed $armed_dist
    set ref_delay [pwm_clock_delays $reference $sampler_d]
    lassign [dict get $ref_delay rise] ref_early ref_late
    set ref_aperture [dict get $limits [pwm_lib_key $sampler_d]]
    set setup_hold [expr {max(0.0, [dict get $ref_aperture setup]) + max(0.0, [dict get $ref_aperture hold])}]
    set spread [expr {$ref_late - $ref_early + $setup_hold}]
    set sample_dist [dict get $raw_dist [get_full_name $sampler_clk] rise]
    lassign $sample_dist sample_early sample_late
    set sample_latency_spread [expr {$sample_late - $sample_early}]
    # When a complete frame spans multiple intervals the same sampler clock
    # insertion only contributes once, between first and last sample edges.
    # Allow two sampler-tick ambiguities plus the one-tick phase correction.
    # The bank rejects N < 16. For the fastest x8 mode, two cumulative-floor
    # boundaries from the half-grid residue give floor(N/8) slots per half
    # and floor(N/4) per whole cycle even when the bank program changes.
    set minimum_ticks [expr {int(floor(($ref_period - $spread - $sample_latency_spread) / $steady_max)) - 3}]
    set min_valid [expr {max(16, $minimum_ticks)}]
    set half_slots [expr {$min_valid / 8}]
    set cycle_slots [expr {$min_valid / 4}]
    puts "PWM_PROOF_FRAME_TICKS $minimum_ticks $half_slots $cycle_slots"
    # Reserve two ticks for late sampling and upward correction at 1 MHz.
    pwm_physical_margin frame_capacity [expr {509.0 * $steady_min - (1000.0 + $spread + $sample_latency_spread)}]
    set half_ref [expr {$ref_period / 2.0}]
    set ref_wave [dict create high [list $half_ref $half_ref] low [list $half_ref $half_ref] period [list $ref_period $ref_period]]
    set sampler_ref [pwm_clock_waveform $ref_wave $ref_delay]
    foreach level {high low} {
        pwm_physical_margin ref_sampling [expr {[lindex [dict get $sampler_ref $level] 0] - $setup_hold - \
            (3.0 * $steady_max + $sample_latency_spread)}] $level
    }
    set primary_as_b [pwm_flip_wave $raw_wave]
    set clock_tail 0.0
    set last_assert 0.0
    set removal_wait 0.0
    set_case_analysis 0 $select
    set rise_variation_lo 1e6
    set rise_variation_hi 0.0
    set pll_name [get_full_name $pll]
    foreach pin [concat $pll $pll_sinks] {
        set key [get_full_name $pin]
        set root [expr {$key eq $pll_name}]
        lassign [pwm_oddr_measured_select $b $raw $s $i0 $i1 $pin $pll [expr {$root ? $word : {}}]] dist insert word_dist
        set wave [pwm_reconstruct $primary_as_b $half_slots $cycle_slots $dist]
        foreach lane {rise fall} {
            foreach edge {rise fall} {set clock_tail [expr {max($clock_tail, [lindex [dict get $dist $lane $edge] 1])}]}
        }
        if {$root} {
            pwm_check_clock $pin $wave {} $pll_period
            puts [format "PWM_PROOF_PLL_MIN_INTERVAL_NS %.6f %.6f %.6f" \
                [lindex [dict get $wave high] 0] [lindex [dict get $wave low] 0] \
                [lindex [dict get $wave period] 0]]
            pwm_oddr_report_group root [dict create $key $dist]
            pwm_oddr_report_group word_root [dict create $key $word_dist]
            continue
        }
        pwm_check_clock $pin $wave [dict get $limits [pwm_lib_key $pin]] 0.0
        dict set pll_waves $key $wave
        if {$key in $gray_launch_names} {
            foreach lane {rise fall} {
                lassign [dict get $insert $lane rise] early late
                set rise_variation_lo [expr {min($rise_variation_lo, $early)}]
                set rise_variation_hi [expr {max($rise_variation_hi, $late)}]
            }
        }
        set rn [pwm_pin [file dirname $key]/RN]
        set reset_limits [dict get $limits [pwm_lib_key $rn]]
        lassign [pwm_gray_release $armed $armed_dist $rn] release_early release_late
        lassign [pwm_gray_assert $manager $rn] assert_early assert_late
        dict set gray_assert $key $assert_late
        set clock_rise [pwm_sum_windows [dict get $raw_delay rise] [dict get $dist rise rise]]
        set clock_fall [pwm_sum_windows [dict get $raw_delay rise] [dict get $dist rise fall]]
        set prev [expr {max([lindex $clock_rise 1], [lindex $clock_fall 1])}]
        # I0 can park high until second raw posedge, so include last possible
        # second-pos S transfer; Gray only releases at the third rising edge.
        pwm_physical_margin reset_removal [expr {$steady_min + $release_early - $prev - \
            max(0.0,[dict get $reset_limits removal])}] $key
        set clock_rise_delayed [pwm_sum_windows [dict get $raw_delay fall] [dict get $dist fall rise]]
        # Even allowing the upward correction, the first valid N >= 16
        # requires two accepted ref tokens separated by at least 15 ticks.
        # Reserve one for the unknown lane; count no other startup pipeline.
        pwm_physical_margin reset_recovery [expr {14.0 * $steady_min + \
            min([lindex $clock_rise 0], [lindex $clock_rise_delayed 0]) - $release_late - \
            max(0.0, [dict get $reset_limits recovery])}] $key
    }
    pwm_report_clock_extrema PLL $pll_waves
    # CDC bounds each C->D span by T/2-0.500. Add the separately measured
    # source insertion variation without consuming a second serial budget.
    pwm_physical_margin gray_launch [expr {$pll_period / 2.0 + 0.500 - ($rise_variation_hi - $rise_variation_lo)}]
    set shadow_late 0.0
    set shadow [pwm_reg_pins {^(core[.])?(period_shadow|duty_shadow.*|full_shadow|depth_shadow|tick_exp)(\[.*)?$} CLK -1]
    if {![llength $shadow]} {error "Missing bundled-data shadow clocks"}
    foreach pin $shadow {
        set late [lindex [pwm_delay_window $reference $pin rise rise] 1]
        set shadow_late [expr {max($shadow_late, $late)}]
    }
    set sampler [pwm_reg_pins {^req_sync\[0\]$} CLK 1]
    foreach selected {0 1} {
        set_case_analysis $selected $select
        set capture_early 1e6
        foreach pin [concat $mux $pwm_sinks] {
            set key [get_full_name $pin]
            set sink [expr {$key ne [get_full_name $mux]}]
            set spec [expr {$sink ? [dict get $limits [pwm_lib_key $pin]] : {}}]
            if {$selected} {
                lassign [pwm_oddr_measured_select $b $raw $s $i0 $i1 $pin $pll $word] dist ins word_dist
                set wave [pwm_reconstruct $primary_as_b $half_slots $cycle_slots $dist]
                if {!$sink} {
                    pwm_oddr_report_group mux [dict create $key $dist]
                    pwm_oddr_report_group word_mux [dict create $key $word_dist]
                } else {
                    dict set pwm_delays $key $dist
                    dict set pwm_word_delays $key $word_dist
                    dict set pwm_waves $key $wave
                    set early [expr {min([lindex [dict get $ins rise rise] 0], [lindex [dict get $ins fall rise] 0])}]
                    set late [expr {max([lindex [dict get $ins rise rise] 1], [lindex [dict get $ins fall rise] 1])}]
                }
            } else {
                set dist [pwm_clock_delays $reference $pin]
                set wave [pwm_clock_waveform $ref_wave $dist]
                lassign [dict get $dist rise] early late
            }
            pwm_check_clock $pin $wave $spec 0.0
            if {$sink} {set capture_early [expr {min($capture_early, $early)}]}
            if {$key eq [get_full_name $sampler]} {set request_late $late}
        }
        set period [expr {$selected ? $pll_period : $ref_period}]
        pwm_physical_margin bundled_capture [expr {3.0 * $period - 2.0 * min($pll_period, $ref_period) + \
            $capture_early - $request_late - $shadow_late}]
    }
    pwm_report_clock_extrema PWM_PLL $pwm_waves
    pwm_oddr_report_group pwm_sinks $pwm_delays
    pwm_oddr_report_group word_pwm_sinks $pwm_word_delays
    unset_case_analysis $select
    unset_case_analysis $enable
    set_case_analysis 1 $a
    set oe [pwm_pin pll.dco.output_gate/A2]
    set od [pwm_pin pll.dco.output_gate/A1]
    set manager_dist [pwm_delay_window $reference $manager rise rise]
    set drain [expr {8.0 * $ref_period + [lindex $manager_dist 0] - [lindex $manager_dist 1]}]
    foreach rn $raw_reset {
        set clk [pwm_pin [file dirname [get_full_name $rn]]/CLK]
        set case_first [lindex [pwm_delay_window $manager $clk rise rise 1 $fixed] 0]
        set rn_spec [dict get $limits [pwm_lib_key $rn]]
        set rn_release [lindex [pwm_delay_window $manager $rn rise rise 1] 1]
        pwm_physical_margin reset_recovery [expr {$case_first - $rn_release - max(0.0, [dict get $rn_spec recovery])}] [get_full_name $rn]
    }
    unset_case_analysis $a
    foreach rn [concat $raw_reset $gray_reset] {
        set key [get_full_name $rn]
        set rn_spec [dict get $limits [pwm_lib_key $rn]]
        set name [format "%s/CLK" [file dirname $key]]
        set asserted [expr {[dict exists $gray_assert $name] ? [dict get $gray_assert $name] : \
            [lindex [pwm_delay_window $manager $rn rise fall 1] 1]}]
        pwm_physical_margin reset_pulse [expr {$drain - $asserted - [dict get $rn_spec low]}] $key
        set last_assert [expr {max($last_assert, $asserted)}]
        set removal_wait [expr {max($removal_wait, [dict get $rn_spec removal])}]
    }
    set stop [pwm_physical_path $manager [pwm_pin pll.dco.feedback_enable/A1] max rise fall 1]
    pwm_physical_slew $stop [pwm_pin pll.dco.feedback_enable/A1]
    set gate_off [expr {[dict get $stop delay] + [dict get $stop slew]}]
    # Independently bound the direct output clamp and a last feedback
    # transition. The latter still sees all routed loads up to raw/PLL
    # receivers. The first can truncate a pulse only in the already
    # deselected clock domain; drain before permitting reset release.
    set_case_analysis 1 $od
    set clamp [pwm_physical_path $manager $raw max rise fall 1 $oe]
    pwm_physical_slew $clamp $raw
    unset_case_analysis $od
    set raw_tail [expr {max([lindex [dict get $raw_delay rise] 1], [lindex [dict get $raw_delay fall] 1])}]
    set settle [expr {max($tail, $raw_tail + $clock_tail)}]
    set clamped [expr {[dict get $clamp delay] + [dict get $clamp slew]}]
    set stopped [expr {max($last_assert, $gate_off + $steady_max + $settle, \
        $clamped + max($tail, $clock_tail)) + 3.0}]
    pwm_physical_margin reset_drain [expr {$drain - $stopped}]
    pwm_physical_margin reset_removal [expr {$drain - $stopped - $removal_wait}] "prior stopped run"
    pwm_report_root_slew RAW $raw
    pwm_report_root_slew PLL $pll
}
