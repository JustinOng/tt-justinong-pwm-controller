# SPDX-License-Identifier: Apache-2.0
# Add the DDR well tap after the last native reroute, while filler sites are
# still free. tap_fill.sdc loads the same PNR constraints as every other step.
set pwm_sdc_dir [file dirname [info script]]
# Use smaller late sizing margins to avoid unnecessary cell growth in 1x1.
# These are repair targets; the extracted signoff limits remain unchanged.
if {[info exists ::env(STEP_DIR)] &&
    [regexp -- {-openroad-repairdesignpostgrt-[6-8]$} [file tail $::env(STEP_DIR)]]} {
    set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 3
    set ::env(GRT_DESIGN_REPAIR_MAX_CAP_PCT) 3
}
if {[info exists ::env(STEP_DIR)] &&
    [string match *-openroad-fillinsertion-9 [file tail $::env(STEP_DIR)]]} {
    source [file join $pwm_sdc_dir tap_fill.sdc]
} else {
    source [file join $pwm_sdc_dir pnr.sdc]
}
unset pwm_sdc_dir
