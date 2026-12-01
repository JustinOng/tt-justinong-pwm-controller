# SPDX-License-Identifier: Apache-2.0
# Four fixed dlyc cells alone bound each ring half-cycle. These conservative
# periods include early derating; the mux, ring inverters and routing only add
# delay. Tighten every oscillator-driven clock, including acquisition logic.
if {[string match *_ff_* $corner_name]} {
    set oscillator_period 9.000
} elseif {[string match *_tt_* $corner_name]} {
    set oscillator_period 17.000
} elseif {[string match *_ss_* $corner_name]} {
    set oscillator_period 35.000
} else {
    error "Unknown oscillator timing corner $corner_name"
}
create_clock -name dco_clk -period $oscillator_period [get_pins pll.dco.clock_driver/Z]
create_clock -name guard_clk -period $oscillator_period [get_pins pll.dco.tuning_guard/Z]
set_clock_transition 3.000 [get_clocks -quiet {dco_clk guard_clk feedback_clk pwm_dco_clk}]
set_clock_uncertainty 0.250 [get_clocks {dco_clk guard_clk}]
set_propagated_clock [all_clocks]
