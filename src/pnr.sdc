# SPDX-License-Identifier: Apache-2.0
# Only CTS uses a representative root to build the shared PWM tree once.
# Placement, timing repair and signoff time both real generated-clock sources.
if {[info exists ::env(STEP_ID)] && $::env(STEP_ID) eq "OpenROAD.CTS"} {
    set pwm_implementation_mode 1
}
source [file join [file dirname [info script]] clocks.sdc]
if {[info exists pwm_implementation_mode]} {unset pwm_implementation_mode}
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
    trace add execution cts::run_triton_cts enter \
        {apply {{args} {cts::set_dummy_load false}}}
}
