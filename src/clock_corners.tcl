# SPDX-License-Identifier: Apache-2.0
# Both clocks run during acquisition. Extracted proofs must bound the complete
# fixed ring and the shortest divider output interval, not just average rates.
# Minimum raw period and high time (ns). The extracted ring proof must
# independently exceed both by 0.250 ns on this same routed corner. Do not
# use half the nominal period to time the rising-to-falling divider path.
switch -glob -- $corner_name {
    *_ff_n40C_3v60 {set limits {2.960 1.260 15.000}}
    *_ff_125C_3v60 {set limits {4.420 1.940 15.000}}
    *_tt_025C_3v30 {set limits {5.590 2.540 17.500}}
    *_ss_n40C_3v00 {set limits {8.110 3.820 17.500}}
    *_ss_125C_3v00 {set limits {11.900 5.600 17.500}}
    default {error "Unknown oscillator timing corner $corner_name"}
}
lassign $limits raw_period raw_high pll_period
create_clock -name raw_clk -period $raw_period -waveform [list 0 $raw_high] \
    [get_pins pll.dco.clock_driver/Z]
create_clock -name dco_clk -period $pll_period [pwm_pll_root]
set_clock_transition 3.000 [get_clocks -quiet {raw_clk dco_clk pwm_dco_clk}]
set_clock_uncertainty 0.250 [get_clocks {raw_clk dco_clk}]
set_propagated_clock [all_clocks]
# Regenerate CDC budgets from this corner's minimum oscillator period, rather
# than forcing slow-corner cells to meet the fast-corner's absolute delays.
if {[llength [get_clocks -quiet pwm_ref_clk]]} {
    pwm_apply_cdc_bounds
}
