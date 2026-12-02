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
    # Reserve modest rerouting headroom without upsizing clean paths until
    # the 1x1 tile becomes unroutable. Final extracted checkers remain strict.
    if {$::env(STEP_ID) eq "OpenROAD.ResizerTimingPostGRT"} {
        set ::env(GRT_RESIZER_SETUP_SLACK_MARGIN) 0.3
        set ::env(GRT_RESIZER_HOLD_SLACK_MARGIN) 0.6
        set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 10
        set ::env(PL_MAX_DISPLACEMENT_X) 500
        set ::env(PL_MAX_DISPLACEMENT_Y) 200
    } else {
        # Modest reserve prevents small rerouting changes from reopening slew.
        set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 10
        # Reflow enlarged cells before legalization in the densely packed tile.
        set ::env(PL_MAX_DISPLACEMENT_X) 500
        set ::env(PL_MAX_DISPLACEMENT_Y) 200
    }
    if {$::env(STEP_ID) eq "OpenROAD.RepairDesignPostGRT"} {
        proc pwm_finish_extracted_repair {command op} {
            trace remove execution detailed_placement enter pwm_finish_extracted_repair
            repair_design -slew_margin $::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) -cap_margin 5 -verbose
            puts "Before ECO legalization: setup [sta::worst_slack -max], slew violations [sta::max_slew_violation_count]"
            global_placement -incremental -density 0.95 -skip_io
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
