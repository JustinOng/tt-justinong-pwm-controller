# SPDX-License-Identifier: Apache-2.0
# Reserve the DDR well tap before global placement. A regular 39.2 um tap
# pitch leaves uncovered diffusion next to the wide DDR data flop.
source [file join [file dirname [info script]] pnr.sdc]
if {[info exists ::env(STEP_ID)] &&
    $::env(STEP_ID) in {"OpenROAD.GlobalPlacement" "OpenROAD.GlobalPlacementSkipIO" "OpenROAD.FillInsertion"} &&
    [[ord::get_db_block] findInst pll_word_welltap] eq "NULL"} {
    set block [ord::get_db_block]
    set driver [$block findInst pll.oddr_word_driver]
    set low [$block findInst pll.oddr_low_ff]
    set master [[ord::get_db] findMaster gf180mcu_fd_sc_mcu7t5v0__filltie]
    # The two facing rows share the well. Reserve the nearest unused legal
    # site before movable cells occupy it; later legalization keeps it locked.
    set width [$master getWidth]
    set height [$master getHeight]
    set pitch [ord::microns_to_dbu 0.56]
    set center [expr {[[$driver getBBox] xMax] - $width}]
    set rows [list $driver $low]
    if {[[$driver getBBox] yMin] - [[$low getBBox] yMin] != $height} {error "DDR rows no longer adjacent"}
    foreach row $rows {
        set y [[$row getBBox] yMin]
        set occupied($row) {}
        foreach inst [$block getInsts] {
            set b [$inst getBBox]
            if {[$b yMax] > $y && [$b yMin] < $y + $height} {
                lappend occupied($row) [list [$b xMin] [$b xMax]]
            }
        }
    }
    set placed 0
    for {set n 0} {$n <= 16 && !$placed} {incr n} {
        foreach delta [lsort -unique [list $n [expr {-$n}]]] {
            set x [expr {$center + $delta * $pitch}]
            foreach row $rows {
                set free 1
                foreach interval $occupied($row) {
                    lassign $interval left right
                    if {$right > $x && $left < $x + $width} {set free 0; break}
                }
                if {$free} {set placed 1; break}
            }
            if {$placed} {break}
        }
    }
    if {!$placed} {error "No free DDR well-tap site; change placement and reroute"}
    set y [[$row getBBox] yMin]
    set tap [odb::dbInst_create $block $master pll_word_welltap]
    $tap setOrient [$row getOrient]
    $tap setLocation $x $y
    $tap setPlacementStatus LOCKED
    foreach {pin net} {VDD VPWR VSS VGND} {
        set supply [$block findNet $net]
        if {$supply eq "NULL"} {error "Missing well-tap supply $net"}
        [$tap findITerm $pin] connect $supply
    }
    puts "Reserved DDR well tap at $x $y DBU"
}
