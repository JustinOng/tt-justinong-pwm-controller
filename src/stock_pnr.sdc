# SPDX-License-Identifier: Apache-2.0
# Add the DDR well tap after the last native reroute, while filler sites are
# still free. tap_fill.sdc loads the same PNR constraints as every other step.
set pwm_sdc_dir [file dirname [info script]]
if {[info exists ::env(STEP_DIR)] &&
    [string match *-openroad-fillinsertion-6 [file tail $::env(STEP_DIR)]]} {
    source [file join $pwm_sdc_dir tap_fill.sdc]
} else {
    source [file join $pwm_sdc_dir pnr.sdc]
}
unset pwm_sdc_dir
