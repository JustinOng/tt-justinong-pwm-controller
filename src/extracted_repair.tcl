# SPDX-License-Identifier: Apache-2.0
# LibreLane 3.0.14's native GRT resizer otherwise replaces extracted parasitics
# with wire estimates. Restore the input state's SPEF after its estimate call.
global pwm_extracted_spef
set pwm_extracted_spef [exec python3 -c {
import fnmatch, json, sys
with open(sys.argv[1]) as source:
    spefs = json.load(source).get("spef") or {}
matches = [path for pattern, path in spefs.items()
           if fnmatch.fnmatchcase("max_ss_125C_3v00", pattern)]
if spefs and len(matches) != 1:
    raise ValueError("Expected exactly one max-RC SPEF for extracted repair")
print(matches[0] if matches else "")
} [file join $::env(STEP_DIR) state_in.json]]
if {$pwm_extracted_spef ne ""} {
    if {[lln::get_corner_names] ne {max_ss_125C_3v00}} {
        error "Extracted repair requires the configured max_ss_125C_3v00 corner"
    }
    if {![file isfile $pwm_extracted_spef]} {
        error "Missing extracted repair SPEF: $pwm_extracted_spef"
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
    # Reserve rerouting headroom only in the extracted pass, not in the
    # crowded pre-route optimizer.
    if {$::env(STEP_ID) eq "OpenROAD.ResizerTimingPostGRT"} {
        set ::env(GRT_RESIZER_SETUP_SLACK_MARGIN) 1.0
        set ::env(GRT_RESIZER_HOLD_SLACK_MARGIN) 0.9
        set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 20
    } else {
        # Final electrical-only ECO: repair actual violations without resizing
        # otherwise clean paths merely to add speculative margin.
        set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 0
    }
    # Permit legalization across the full 160.72 um tile height.
    set ::env(PL_MAX_DISPLACEMENT_Y) 200
    proc pwm_finish_extracted_repair {command op} {
        trace remove execution detailed_placement enter pwm_finish_extracted_repair
        # Timing sizing can increase the preceding stage's load.
        repair_design -slew_margin $::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) -cap_margin 5 -verbose
    }
    trace add execution detailed_placement enter pwm_finish_extracted_repair
    proc pwm_repair_extracted_rc {command code result op} {
        trace remove execution estimate_parasitics leave pwm_repair_extracted_rc
        if {$code != 0} {return}
        puts "Repairing with extracted parasitics: $::pwm_extracted_spef"
        # Replace cached estimated pi models, not just full parasitic networks.
        read_spef -reduce -corner max_ss_125C_3v00 $::pwm_extracted_spef
        puts "Extracted repair setup [sta::worst_slack -max], slew violations [sta::max_slew_violation_count]"
        # The caller has already protected the intentional DCO topology.
        repair_design -slew_margin $::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) -cap_margin 5 -verbose
    }
    trace add execution estimate_parasitics leave pwm_repair_extracted_rc
}
