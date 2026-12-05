# SPDX-License-Identifier: Apache-2.0
# Run Magic >= 8.3.597 in an empty work directory, using the GF180D magicrc.
# Example: magic -dnull -noconsole -rcfile "$PDK_ROOT/gf180mcuD/libs.tech/magic/gf180mcuD.magicrc" /path/to/this/script
# The PDK's full .mag layouts are copied before extraction; no PDK files change.
# Optional DCO_PEX_CELLS overrides the cell list; DCO_PEX_STYLE overrides nominal ngspice().
set lib gf180mcu_fd_sc_mcu7t5v0
set source_dir [file join $::env(PDK_ROOT) gf180mcuD libs.ref $lib mag]
set cells {and2_1 inv_1 mux2_1 mux2_2 dffsnq_1}
foreach family {dffq dffnq dffrnq sdffq icgtp} {
    foreach drive {1 2 4} {
        lappend cells ${family}_${drive}
    }
}
foreach family {buf dlya dlyb dlyc dlyd} {
    foreach drive {1 2 4} {
        lappend cells ${family}_${drive}
    }
}
foreach drive {1 2 3 4 8 16} {
    lappend cells clkbuf_$drive
}
lappend cells buf_8 buf_16
if {[info exists ::env(DCO_PEX_CELLS)]} {
    set cells $::env(DCO_PEX_CELLS)
}
file mkdir cap rc
set style ngspice()
if {[info exists ::env(DCO_PEX_STYLE)]} {
    set style $::env(DCO_PEX_STYLE)
}
extract style $style
extract do capacitance
extract do coupling
extract do resistance
extresist threshold 0
extresist silent on
ext2spice format ngspice
ext2spice scale off
ext2spice hierarchy on
ext2spice global off
ext2spice subcircuit top on
ext2spice short resistor
ext2spice cthresh 0
ext2spice rthresh 0
foreach cell $cells {
    set name ${lib}__${cell}
    file copy [file join $source_dir $name.mag] $name.mag
    load $name
    extract all
    ext2spice extresist off
    ext2spice -d -o [file join cap $name.spice]
    ext2spice extresist on
    ext2spice -d -o [file join rc $name.spice]
}
quit -noprompt
