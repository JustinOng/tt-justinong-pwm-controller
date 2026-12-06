# SPDX-License-Identifier: Apache-2.0
# LibreLane 3.0.14's native GRT resizer otherwise replaces extracted parasitics
# with wire estimates. Restore the input state's SPEF after its estimate call.

# Driver sizing evaluates link-cell arcs. Reject a fast link library rather
# than silently sizing slow-corner violations with fast-cell models.
set link_cells [get_lib_cells -of_objects [get_cells *]]
if {[llength $link_cells] == 0} {error "Missing repair link cells"}
foreach cell $link_cells {
    set candidate [sta::find_liberty_cell [file tail [get_full_name $cell]]]
    foreach model [list $cell $candidate] {
        if {![string match "*__ss_*/*" [get_full_name $model]]} {
            error "Repair requires SS link models, found [get_full_name $model]"
        }
    }
}
puts "Verified SS link models for native repair"

# SS placement clocks are deliberately conservative, but cannot represent
# the FF oscillator's shorter cycle at the same time. Inspect FF with its
# real signoff waveform, then restore the implementation clocks before
# native repair/legalization. Size one launch/data cell per critical path
# per pass, allowing the next extracted result to justify further growth.
proc pwm_size_fast_paths {} {
    if {"max_ff_n40C_3v60" ni [lln::get_corner_names]} {
        error "Extracted timing repair requires the FF corner"
    }
    set clock_file [file join $::env(DESIGN_DIR) clock_corners.tcl]
    set raw [get_clocks raw_clk]
    set dco [get_clocks dco_clk]
    set raw_period_saved [get_property $raw period]
    set raw_wave_saved [lmap edge [$raw waveform] {sta::time_sta_ui $edge}]
    set dco_period_saved [get_property $dco period]
    set dco_wave_saved [lmap edge [$dco waveform] {sta::time_sta_ui $edge}]
    set replacements {}
    try {
        set corner_name max_ff_n40C_3v60
        source $clock_file
        foreach path [find_timing_paths -corner $corner_name \
                -from [get_clocks raw_clk] -to [get_clocks raw_clk] \
                -path_delay max -sort_by_slack -unique_paths_to_endpoint \
                -group_path_count 10] {
            set slack [get_property $path slack]
            if {$slack >= 0.350} {break}
            puts "FF_HEADROOM critical path slack $slack"
            set data_started 0
            foreach point [get_property $path points] {
                set pin [get_property $point pin]
                set cells [get_cells -of_objects $pin]
                if {[llength $cells] != 1} {continue}
                set cell [lindex $cells 0]
                set master [file tail [get_full_name [get_lib_cells -of_objects $cell]]]
                if {[regexp {__(s?dff)} $master]} {
                    if {[file tail [get_full_name $pin]] ne "Q"} {continue}
                    set data_started 1
                }
                set name [get_full_name $cell]
                if {!$data_started || [dict exists $replacements $name] ||
                    [regexp -- $::env(RSZ_DONT_TOUCH_RX) $name]} {continue}
                if {![regexp {^(.*)_([123])$} $master -> family strength]} {continue}
                set next_strength [expr {$strength == 1 ? 2 : 4}]
                set next [sta::find_liberty_cell ${family}_${next_strength}]
                if {$next ne "NULL"} {
                    dict set replacements $name $next
                    break
                }
            }
        }
    } finally {
        create_clock -name raw_clk -period $raw_period_saved -waveform $raw_wave_saved \
            [get_pins pll.dco.clock_driver/Z]
        create_clock -name dco_clk -period $dco_period_saved -waveform $dco_wave_saved \
            [pwm_pll_root]
        set_clock_transition 3.000 [get_clocks {raw_clk dco_clk pwm_dco_clk}]
        set_clock_uncertainty 0.250 [get_clocks {raw_clk dco_clk}]
        set_propagated_clock [all_clocks]
        pwm_apply_cdc_bounds
    }
    dict for {name master} $replacements {
        puts "FF_HEADROOM sizing $name to [get_full_name $master]"
        replace_cell [get_cells $name] $master
    }
}

global pwm_extracted_spef
set pwm_extracted_spef [exec python3 -c {
import fnmatch, json, sys
with open(sys.argv[1]) as source:
    spefs = json.load(source).get("spef") or {}
if spefs:
    for corner in sys.argv[2].split():
        matches = [path for pattern, path in spefs.items()
                   if fnmatch.fnmatchcase(corner, pattern)]
        if len(matches) != 1:
            raise ValueError(f"Expected exactly one extracted SPEF for {corner}")
        path = matches[0].replace("\\", "\\\\").replace("{", "\\{").replace("}", "\\}")
        print(corner, "{" + path + "}")
} [file join $::env(STEP_DIR) state_in.json] [lln::get_corner_names]]
if {$pwm_extracted_spef ne ""} {
    foreach {corner spef} $pwm_extracted_spef {
        if {![file isfile $spef]} {error "Missing extracted repair SPEF: $corner $spef"}
    }
    # Rebuild all route guides, including clocks, before ECO rebuffering.
    # SPEF times the input netlist; new ECO nets use native incremental estimates.
    remove_fillers
    foreach net [$::block getNets] {
        set wire [$net getWire]
        if {$wire ne "NULL"} {odb::dbWire_destroy $wire}
    }
    # Previous ECO routing may leave guides for old pin locations. Rebuild
    # them before the native resizer attempts any rebuffering.
    grt::clear_route_guides
    # Let widened cells move during ECO legalization in the dense 1x1 tile.
    set ::env(PL_MAX_DISPLACEMENT_X) 500
    set ::env(PL_MAX_DISPLACEMENT_Y) 200
    if {$::env(STEP_ID) eq "OpenROAD.ResizerTimingPostGRT"} {
        # LibreLane does not export the electrical step's margin to this step.
        set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 10
    }
    if {$::env(STEP_ID) in {"OpenROAD.RepairDesignPostGRT" "OpenROAD.ResizerTimingPostGRT"}} {
        proc pwm_finish_extracted_repair {command op} {
            trace remove execution detailed_placement enter pwm_finish_extracted_repair
            # Final electrical-only passes settle loads without further
            # setup-driven resizing of their upstream logic.
            if {![regexp -- {-openroad-repairdesignpostgrt-(9|10)$} [file tail $::env(STEP_DIR)]]} {
                pwm_size_fast_paths
            }
            if {$::env(STEP_ID) eq "OpenROAD.RepairDesignPostGRT"} {
                repair_design -slew_margin $::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) -cap_margin 5 -verbose
                # Late cell movement can consume the earlier I/O hold reserve.
                # Repair it on the extracted state before the final local routes.
                if {[regexp -- {-openroad-repairdesignpostgrt-([6-9]|10)$} [file tail $::env(STEP_DIR)]]} {
                    repair_timing -hold -hold_margin 0.100 -setup_margin 0.300 \
                        -max_buffer_percent 50 -verbose
                }
            }
            puts "Before ECO legalization: setup [sta::worst_slack -max], slew violations [sta::max_slew_violation_count]"
            # Both electrical and timing repair can widen cells beyond local
            # legalization capacity. Spread early ECOs by legal site area,
            # then preserve late placement so extracted RC repair converges.
            # Detailed legalization and fresh routing remain mandatory.
            if {![regexp -- {-openroad-repairdesignpostgrt-(9|10)$} [file tail $::env(STEP_DIR)]]} {
                global_placement -incremental -density 0.98 -overflow 0.01 \
                    -disable_pin_density_adjust -skip_io
            }
        }
        trace add execution detailed_placement enter pwm_finish_extracted_repair
    }
    proc pwm_repair_extracted_rc {command code result op} {
        trace remove execution estimate_parasitics leave pwm_repair_extracted_rc
        if {$code != 0} {return}
        puts "Repairing with extracted parasitics: $::pwm_extracted_spef"
        # Replace cached estimated pi models, not just full parasitic networks.
        foreach {corner spef} $::pwm_extracted_spef {
            read_spef -reduce -corner $corner $spef
        }
        puts "Extracted repair setup [sta::worst_slack -max], slew violations [sta::max_slew_violation_count]"
        # The caller has already protected the intentional DCO topology.
        repair_design -slew_margin $::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) -cap_margin 5 -verbose
    }
    trace add execution estimate_parasitics leave pwm_repair_extracted_rc
}
