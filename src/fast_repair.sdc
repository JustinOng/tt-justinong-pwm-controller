# SPDX-License-Identifier: Apache-2.0
# Extracted FF/max-RC setup and hold repair; not the implementation SDC.
set pwm_sdc_dir [file dirname [info script]]
source [file join $pwm_sdc_dir clocks.sdc]
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) eq "OpenROAD.ResizerTimingPostGRT"} {
    set corner_name max_ff_n40C_3v60
    if {[lln::get_corner_names] ne $corner_name} {error "Fast repair requires $corner_name"}
    source [file join $pwm_sdc_dir clock_corners.tcl]
    set ::pwm_fast_spef [exec python3 -c {
import json, sys
with open(sys.argv[1]) as f:
    print(json.load(f)['spef']['max_*'])
    } [file join $::env(STEP_DIR) state_in.json]]
    if {![file isfile $::pwm_fast_spef]} {error "Missing extracted max-RC timing SPEF"}
    remove_fillers
    foreach net [$::block getNets] {
        set wire [$net getWire]
        if {$wire ne "NULL"} {odb::dbWire_destroy $wire}
    }
    grt::clear_route_guides
    # Native GRT estimates new ECO nets. Restore extracted delays for the
    # input circuit before repair_timing chooses sizes and hold buffers.
    proc pwm_restore_fast_spef {cmd code result op} {
        trace remove execution estimate_parasitics leave pwm_restore_fast_spef
        if {$code != 0} {return}
        read_spef -reduce -corner max_ff_n40C_3v60 $::pwm_fast_spef
        puts "Initial FF setup/hold slack: [sta::worst_slack -max] / [sta::worst_slack -min]"
    }
    trace add execution estimate_parasitics leave pwm_restore_fast_spef
}
