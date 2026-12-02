# SPDX-License-Identifier: Apache-2.0
# Bind public register nets to physical DFF pins after Yosys renames cells.
proc pwm_reg_pins {pattern pin expected} {
    set result {}
    foreach net [get_nets -hierarchical *] {
        if {![regexp -- $pattern [get_full_name $net]]} {continue}
        set drivers [get_pins -of_objects $net -filter {direction == output}]
        foreach cell [get_cells -of_objects $drivers] {
            if {$pin eq "R"} {
                set found [get_pins -quiet [list "[get_full_name $cell]/RN" "[get_full_name $cell]/SETN"]]
            } elseif {$pin eq "CLK"} {
                set found [get_pins -quiet [list "[get_full_name $cell]/CLK" "[get_full_name $cell]/CLKN"]]
            } else {
                set found [get_pins -quiet "[get_full_name $cell]/$pin"]
            }
            if {[llength $found] != 1} {
                error "Register net [get_full_name $net] has no unique $pin pin"
            }
            lappend result {*}$found
        }
    }
    if {$expected >= 0 && [llength $result] != $expected} {
        error "Expected $expected $pin pins for $pattern, found [llength $result]"
    }
    return $result
}

# Reapply after a corner changes the oscillator clock. These are physical CDC
# bounds, not synchronous phase checks. A Gray word must settle in less than
# one source period; reserve half that period plus 0.5 ns for launch-clock skew.
# Bundled shadows reach the active bank no earlier than three PWM intervals
# after first-stage request sampling. Bound data+setup to two periods; the
# extracted proof reserves the remaining period for source/sampler/capture
# clock insertion differences. No ordinary PWM path is cut.
proc pwm_apply_cdc_bounds {} {
    set period [get_property [get_clocks dco_clk] period]
    set gray_bound [expr {$period / 2.0 - 0.500}]
    set gray_q [pwm_reg_pins {^pll[.](dco_gray_count\[[0-5]\]|dco_binary_count\[6\])$} CLK 7]
    set gray_d [pwm_reg_pins {^pll[.]gray_sync1\[[0-6]\]$} D 7]
    set_max_delay $gray_bound -ignore_clock_latency -from $gray_q -to $gray_d
    set_min_delay 0.000 -ignore_clock_latency -from $gray_q -to $gray_d
    set tune_q [pwm_reg_pins {^pll[.]dco[.]tune_word\[[0-3]\]$} CLK 4]
    set tune_d [pwm_reg_pins {^pll[.]dco[.]tune_meta\[[0-3]\]$} D 4]
    set_max_delay $gray_bound -ignore_clock_latency -from $tune_q -to $tune_d
    set_min_delay 0.000 -ignore_clock_latency -from $tune_q -to $tune_d
    set shadows [pwm_reg_pins {^(core[.])?(period_shadow|duty_shadow.*|full_shadow|depth_shadow|tick_exp)(\[.*)?$} CLK -1]
    if {[llength $shadows] == 0} {error "No bundled-data shadow registers found"}
    set capture_clock pwm_ref_clk
    if {[llength [get_clocks -quiet pwm_dco_clk]]} {set capture_clock pwm_dco_clk}
    set captures [all_registers -data_pins -clock $capture_clock]
    if {[llength $captures] == 0} {error "No bundled-data capture registers found"}
    # Generated-clock waveforms are lazy in OpenSTA; query the primary roots.
    set ref_period [get_property [get_clocks ref_clk] period]
    if {$period <= 0 || $ref_period <= 0} {error "Invalid primary CDC clock period"}
    set bundled_period [expr {min($period, $ref_period)}]
    set_max_delay [expr {2.0 * $bundled_period}] -ignore_clock_latency -from $shadows -to $captures
    set_min_delay 0.000 -ignore_clock_latency -from $shadows -to $captures
}

proc pwm_apply_clock_exceptions {} {
    # Only the intentional ring arc and clock-select control arc are cut.
    # Clock source changes occur under held PWM reset and output isolation.
    set_disable_timing [get_cells pll.dco.ring_inv2] -from I -to ZN
    set_disable_timing [get_cells clock_source_mux] -from S -to Z
    set_false_path -from [pwm_reg_pins {^request$} CLK 1] \
        -to [pwm_reg_pins {^req_sync\[0\]$} D 1]
    set_false_path -from [pwm_reg_pins {^acknowledge$} CLK 1] \
        -to [pwm_reg_pins {^ack_sync\[0\]$} D 1]

    pwm_apply_cdc_bounds
    # Multiplier is latched during the manager's eight-reference-cycle drain.
    # Bound its decode below one 250 ns reference cycle; it is already stable
    # long before the oscillator starts, not a live asynchronous control bus.
    set mult_q [pwm_reg_pins {^pll[.]mult_active\[[01]\]$} CLK 2]
    set mult_d [pwm_reg_pins {^pll[.](feedback_div_count\[[01]\]|feedback_clk)$} D 3]
    set_max_delay 16.000 -ignore_clock_latency -from $mult_q -to $mult_d
    set_min_delay 0.000 -ignore_clock_latency -from $mult_q -to $mult_d


    # STOP/reset isolation and diagnostic enable are asynchronous to PWM.
    # Bound their physical response instead of requiring an arbitrary phase
    # relationship between independent clocks. Ordinary PWM data stays timed.
    # OpenSTA includes set_output_delay in max_delay: 12 - 4 leaves an
    # 8 ns asynchronous response, still below one 250 ns reference cycle.
    set isolation [pwm_reg_pins {^pwm_release$} CLK 1]
    set_max_delay 12.000 -ignore_clock_latency -from $isolation -to [get_ports {uo_out[0]}]
    set_min_delay 0.000 -ignore_clock_latency -from $isolation -to [get_ports {uo_out[0]}]
    set monitor [pwm_reg_pins {^monitor_active$} CLK 1]
    set_max_delay 12.000 -ignore_clock_latency -from $monitor -to [get_ports {uo_out[2]}]
    set_min_delay 0.000 -ignore_clock_latency -from $monitor -to [get_ports {uo_out[2]}]
    # Include 4 ns input delay + 8 ns physical response + 4 ns output delay.
    set_max_delay 16.000 -ignore_clock_latency -from [get_ports {rst_n ena}] \
        -to [get_ports {uo_out[*]}]
    set_min_delay 0.000 -ignore_clock_latency -from [get_ports {rst_n ena}] \
        -to [get_ports {uo_out[*]}]
    if {[llength [get_clocks -quiet pwm_dco_clk]]} {
        # Only impossible monitor-forwarding source/capture combinations.
        set_false_path -through [get_pins clock_source_mux/I0] \
            -through [get_ports {uo_out[2]}] -to [get_clocks pwm_dco_clk]
        set_false_path -through [get_pins clock_source_mux/I1] \
            -through [get_ports {uo_out[2]}] -to [get_clocks pwm_ref_clk]
    }

    # Only the first PFD sampling stage is asynchronous. The common UP/DOWN
    # pair crosses a second stage before phase decode; both subsequent stages
    # and the tuning-word saturation logic retain ordinary setup/hold checks.
    set_false_path -from [pwm_reg_pins {^pll[.]pfd_(up|down)$} CLK 2] \
        -to [pwm_reg_pins {^pll[.]phase_sample\[[01]\]$} D 2]
    # The delayed common reset's RN-low duration and skew are independently
    # checked against extracted RC in pll_physical_checks.tcl at every corner.
    set_false_path -to [pwm_reg_pins {^pll[.]pfd_(up|down)$} RN 2]

    # These are asynchronous-reset receivers, not ordinary data paths.
    # DCO reset release is checked against the actual Liberty recovery arcs
    # and the earliest extracted first clock edge in pll_physical_checks.tcl.
    # PWM reset release passes through its two-stage synchronizer.
    set_false_path -to [pwm_reg_pins {^(pwm_reset_sync\[0\]|core[.]rst_n)$} RN 2]
    set_false_path -to [pwm_reg_pins {^pll[.](dco_binary_count\[[0-6]\]|dco_gray_count\[[0-5]\]|feedback_div_count\[[01]\]|feedback_clk)$} RN 16]
    set_false_path -to [pwm_reg_pins {^pll[.]dco[.]tune_(meta|active)\[[0-3]\]$} R 8]
}
