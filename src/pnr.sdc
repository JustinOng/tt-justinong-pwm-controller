# SPDX-License-Identifier: Apache-2.0
# Only CTS uses a representative root to build the shared PWM tree once.
# Placement, timing repair and signoff time both real generated-clock sources.
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) eq "OpenROAD.CTS"} {
    set pwm_implementation_mode 1
}
source [file join [file dirname [info script]] clocks.sdc]
if {[info exists pwm_implementation_mode]} {unset pwm_implementation_mode}
# The variable-shift bank crosses two raw-clock branches. Preserve drive
# on its worst loaded launch instead of growing the entire timer bank.
if {[info exists ::env(STEP_ID)] &&
    [regexp {^OpenROAD[.](GlobalPlacement|ResizerTimingPost(CTS|GRT)|RepairDesignPostGRT)$} $::env(STEP_ID)]} {
    set launch [get_cells -of_objects [pwm_reg_pins {^pll[.]frame_length\[5\]$} CLK 1]]
    replace_cell $launch [sta::find_liberty_cell gf180mcu_fd_sc_mcu7t5v0__dffq_4]
}
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) eq "OpenROAD.GlobalPlacement"} {
    # Keep critical raw-register feedback local in the 1x1 floorplan. The
    # ring itself is site-constrained and never enters a data-path cluster.
    set used {}
    set raw [get_clocks raw_clk]
    foreach path [find_timing_paths -from $raw -to $raw -path_delay max \
            -sort_by_slack -unique_paths_to_endpoint -group_path_count 60] {
        set cells {}
        foreach point [get_property $path points] {
            set cell [get_cells -of_objects [get_property $point pin]]
            if {![llength $cell]} {continue}
            set name [get_full_name [lindex $cell 0]]
            if {[dict exists $used $name] || $name in $cells || [string match *dco.* $name]} {continue}
            lappend cells $name
        }
        if {[llength $cells] >= 2} {
            set cluster [lrange $cells end-4 end]
            placement_cluster $cluster
            foreach name $cluster {dict set used $name 1}
        }
    }
}
# Require SS link models for native sizing; after extraction, restore SPEF
# before repair instead of silently replacing it with wire estimates.
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) in {
    OpenROAD.ResizerTimingPostGRT OpenROAD.RepairDesignPostGRT
}} {
    source [file join [file dirname [info script]] extracted_repair.tcl]
}
# LibreLane 3.0.14 does not expose OpenROAD's -dont_use_dummy_load option.
# Configure it after the command parser initializes options, before CTS runs.
# Actual skew is repaired and checked; unused load inverters need not fill 1x1.
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) eq "OpenROAD.CTS"} {
    source [file join [file dirname [info script]] pll_word_clock.tcl]
    trace add execution cts::run_triton_cts enter \
        {apply {{args} {cts::set_dummy_load false}}}
}
