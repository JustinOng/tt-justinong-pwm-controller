# SPDX-License-Identifier: Apache-2.0
# The mux clock pin and the three data-flop clocks must see the same edge.
# TritonCTS's tree balancing can add a private delay chain on the mux select
# even when its input net is excluded. Remove only that chain before routing.
set_cts_config -skip_nets pll.oddr_word_clock
proc pwm_restore_word_clock {command code result op} {
    if {$code != 0} {return}
    set block [ord::get_db_block]
    set word [$block findNet pll.oddr_word_clock]
    set select [[$block findInst pll.pll_phase_mux] findITerm S]
    set load $select
    set chain {}
    while {[$load getNet] ne $word} {
        set net [$load getNet]
        if {$net eq "NULL" || [llength [$net getITerms]] != 2 || [llength [$net getBTerms]]} {
            error "Unexpected DDR selector clock fanout"
        }
        set out {}
        foreach pin [$net getITerms] {if {[$pin getIoType] eq "OUTPUT"} {set out $pin}}
        if {$out eq {}} {error "DDR selector clock missing driver"}
        set buf [$out getInst]
        if {![string match delaybuf_*_raw_clk [$buf getName]] ||
            ![string match *__clkbuf_* [[$buf getMaster] getName]]} {
            error "Unexpected DDR selector buffer [$buf getName]"
        }
        lappend chain [list $buf $net]
        set load [$buf findITerm I]
    }
    if {[llength $chain]} {
        $select disconnect
        $select connect $word
        foreach pair $chain {
            lassign $pair buf net
            odb::dbInst_destroy $buf
            odb::dbNet_destroy $net
        }
    }
    set pins {}
    foreach term [$word getITerms] {
        lappend pins "[[$term getInst] getName]/[[$term getMTerm] getName]"
    }
    if {[lsort $pins] ne [lsort {pll.oddr_word_driver/Z pll.oddr_first_ff/CLK pll.oddr_high_ff/CLKN pll.oddr_low_ff/CLK pll.pll_phase_mux/S}]} {
        error "Unexpected DDR clock island: $pins"
    }
    puts "Matched DDR clock island; removed [llength $chain] private selector delay buffers"
}
trace add execution clock_tree_synthesis leave pwm_restore_word_clock
