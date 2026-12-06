# SPDX-License-Identifier: Apache-2.0
# Reserve the DDR well tap before placement, and retain the final-fill check.
# tap_fill.sdc loads the same PNR constraints as every other step.
set pwm_sdc_dir [file dirname [info script]]
# Retain extracted slew headroom while limiting late capacitance-driven growth.
# These are repair targets; the extracted signoff limits remain unchanged.
if {[info exists ::env(STEP_DIR)] &&
    [regexp -- {-openroad-repairdesignpostgrt-([6-9]|10)$} [file tail $::env(STEP_DIR)]]} {
    set ::env(GRT_DESIGN_REPAIR_MAX_SLEW_PCT) 10
    set ::env(GRT_DESIGN_REPAIR_MAX_CAP_PCT) 3
}
if {[info exists ::env(STEP_DIR)] &&
    [regexp -- {-openroad-(globalplacement(skipio)?|fillinsertion-11)$} [file tail $::env(STEP_DIR)]]} {
    source [file join $pwm_sdc_dir tap_fill.sdc]
} else {
    source [file join $pwm_sdc_dir pnr.sdc]
}
unset pwm_sdc_dir
