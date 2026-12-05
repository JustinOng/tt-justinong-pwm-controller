# SPDX-License-Identifier: Apache-2.0
# OpenSTA experiment: $PROBE_LIB is a GF180D 7t5v0 Liberty corner; run in an
# empty work directory. This is a loaded cell-chain estimate, not routed STA.
# Disconnect the feedback wire after the last inverter, retaining its fanout.
# PROBE_FIXED_CASES (Tcl dict of names and cell lists) overrides the fixed list.
# PROBE_PROFILE (Tcl dict of local wire names and fF) supplies one load profile.
# PROBE_WIRE_FF (Tcl list, default 0 3 6) overrides uniform wire loads in fF.
# PROBE_SLEW_NS (early/late, default 0 3) allows a measured feedback slew bound.
set lib gf180mcu_fd_sc_mcu7t5v0
set variants {
    fixed-b {dlyb_1}
    fixed-ba {dlyb_1 dlya_1}
    fixed-c {dlyc_1}
}
if {[info exists ::env(PROBE_FIXED_CASES)]} {
    set variants $::env(PROBE_FIXED_CASES)
}
set wire_cases {0 3 6}
if {[info exists ::env(PROBE_WIRE_FF)]} {
    set wire_cases $::env(PROBE_WIRE_FF)
}
if {[info exists ::env(PROBE_PROFILE)]} {
    set wire_cases {profile}
}
set probe_slew {0 3}
if {[info exists ::env(PROBE_SLEW_NS)]} {
    set probe_slew $::env(PROBE_SLEW_NS)
}
lassign $probe_slew early_slew late_slew
proc cell {out type name pins} {
    puts $out "  ${::lib}__${type} $name ([join $pins {, }]);"
}
read_liberty $::env(PROBE_LIB)
set f [open ring_probes.v w]
foreach {name chain} $variants {
    set module [string map {- _} $name]
    puts $f "module $module (input en, input start, output finish);"
    set nodes {tap0 inv0 inv1 out_gated out_padded clk_leaf clk_regs feedback_load}
    for {set i 1} {$i <= [llength $chain]} {incr i} {
        lappend nodes tap$i
    }
    puts $f "  wire [join $nodes {, }];"
    cell $f and2_1 feedback {.A1(en) .A2(start) .Z(tap0)}
    set index 0
    foreach type $chain {
        set next [expr {$index + 1}]
        cell $f $type delay_$index [list .I(tap$index) .Z(tap$next)]
        set index $next
    }
    cell $f inv_1 ring_inv0 [list .I(tap$index) .ZN(inv0)]
    cell $f inv_1 ring_inv1 {.I(inv0) .ZN(inv1)}
    cell $f inv_1 ring_inv2 {.I(inv1) .ZN(finish)}
    cell $f and2_1 keep_feedback_cap {.A1(en) .A2(finish) .Z(feedback_load)}
    cell $f and2_1 output_gate {.A1(inv1) .A2(en) .Z(out_gated)}
    cell $f buf_2 output_driver {.I(out_gated) .Z(out_padded)}
    cell $f clkbuf_4 clkroot {.I(out_padded) .Z(clk_leaf)}
    cell $f clkbuf_4 clkregs {.I(out_padded) .Z(clk_regs)}
    puts $f "endmodule"
}
close $f
puts "DCO_STA topology wire_ff fast_period_ns slow_period_ns min_MHz max_MHz"
foreach {name chain} $variants {
    read_verilog ring_probes.v
    link_design [string map {- _} $name]
    set_timing_derate -early 0.95
    set_timing_derate -late 1.05
    create_clock -name probe -period 1000
    set_case_analysis 1 [get_ports en]
    set_input_delay -clock probe 0 [get_ports start]
    set_output_delay -clock probe 0 [get_ports finish]
    foreach wire $wire_cases {
        if {$wire eq "profile"} {
            dict for {net ff} $::env(PROBE_PROFILE) {
                set objects [get_nets -quiet $net]
                if {[llength $objects]} {
                    set_load [expr {$ff / 1000.0}] $objects
                }
            }
        } else {
            set shunt [expr {$wire / 1000.0}]
            set_load $shunt [get_nets {finish tap* inv* out_gated}]
            set_load 0.01023 [get_nets out_padded]
        }
        set delays {}
        foreach {slew mode} [list $early_slew min_rise $early_slew min_fall \
                                 $late_slew max_rise $late_slew max_fall] {
            set_input_transition $slew [get_ports start]
            set paths [find_timing_paths -from [get_ports start] -to [get_ports finish] -path_delay $mode]
            if {[llength $paths] != 1} {error "missing $name $mode path"}
            lappend delays [get_property [lindex $paths 0] slack]
        }
        lassign $delays early_rise early_fall late_rise late_fall
        set fast [expr {$early_rise + $early_fall}]
        set slow [expr {2000.0 - $late_rise - $late_fall}]
        puts [format {DCO_STA %s %s %.4f %.4f %.3f %.3f} \
            $name $wire $fast $slow [expr {1000 / $slow}] [expr {1000 / $fast}]]
    }
}
exit
