# SPDX-License-Identifier: Apache-2.0
# A late electrical-only repair should not globally spread an already routed design.
set ::pwm_local_eco 1
source [file join [file dirname [info script]] pnr.sdc]
