![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# PLL-clocked PWM controller

The default 1×1 profile implements one PWM channel with a 12-bit counter and
three fractional duty bits. One selected-clock cycle is one PWM tick.

SPI and supervision use external `clk`. An integrated experimental GF180
all-digital PLL supplies ×2/×4/×8 PWM clocks. Reset selects reference-clock
bypass. Hardware bypass and PLL faults stop PWM, cancel transfers, and recover
without waiting for an oscillator edge. `CAPABILITIES` reports one channel,
PLL hardware, maximum multiplier exponent, and tick divider.

Wire `uio[0]` through `uio[3]` to **CS_N, MOSI, MISO, SCLK**, respectively.
Only MISO is driven by the project, when selected, enabled and out of reset.
The active-high `PLL_FORCE_BYPASS` override is on `ui_in[0]`; `ui_in[7:1]`
are ignored. `uo_out[0]` through `uo_out[3]` carry `PWM0`, `PLL_LOCKED`,
`PLL_FAULT` and `CLK_MON`, respectively; `uo_out[7:4]` are low. Poll SPI
`STATUS[3]` for `COMMIT_PENDING`; it no longer has an output pin. The SPI
register map is unchanged.

See [the datasheet](docs/info.md) for pin assignments, SPI timing and startup.
Run the pin-level cocotb regression with:

```sh
python3 -m pip install -r test/requirements.txt
make -C test
```

RTL parameters support `1 <= PWM_WIDTH <= 32`, `0 <= FRAC_WIDTH <= 8`,
`PWM_WIDTH + FRAC_WIDTH <= 32`, and `ENABLE_TICK_DIV` zero or one (default zero).
Other supported widths can be selected, for example:
`make -C test -B PWM_WIDTH=4 FRAC_WIDTH=0 ENABLE_TICK_DIV=0`.

## Timing requirements

The PLL targets a **1–4 MHz** reference and ×2/×4/×8 multiplication: 2–32 MHz
average output. Individual high and low intervals vary by raw oscillator ticks.
For the compact profile, 4 MHz ×4 and 4,000 ticks give a 4 kHz PWM carrier;
at that same reference, ×8 cannot produce 4 kHz without a wider counter or a tick divider.

## Physical implementation

The current layout passes a clean local build using the standard Tiny Tapeout
CI commands below, without a manually resumed ECO. All nine generated
Liberty/RC corners pass: worst setup **+0.1839 ns**, worst hold **+0.1378 ns**,
zero setup/hold TNS and zero slew/capacitance violations. Routing antenna,
Magic DRC and LVS pass. Reports are in `runs/wokwi/`.

Packaged GDS SHA-256:
`50c8167871a17d6b292ea54f7dd7658e523b7ddcf5fe710a22ccd53076c19094`.
Historical runs and their layout-specific qualification claims have been removed.

A read-only 15-corner replay of the same extracted layout also passes, with
the same worst setup/hold values and all 345 PLL physical margins above
0.25 ns (minimum **0.273238 ns**). All **13 Tiny Tapeout prechecks** pass
on the packaged GDS. See `runs/signoff15/` and `tt/precheck/reports/`.
All **23 RTL scenarios** and **eight packaged-netlist scenarios** pass.
The latter results are retained in `runs/ci-gates-results.xml`.

The macro is 346.64 × 160.72 µm. Electrical budgets are 3 ns transition,
0.2 pF capacitance, fanout 10, 4 ns I/O delay, 72.91 fF output load,
0.25 ns clock uncertainty and 5% timing derates. Physical proofs require
at least 0.25 ns reserve. Silicon jitter, oscillator noise, synchronizer
MTBF and optical performance are not established by these analyses.
I/O closure assumes the SDC's ideal-input `inv_4` clock and `inv_1` data
driving-cell models, not arbitrary pad/board waveforms. Clock-selection and
bundled-data exceptions require the datasheet's stopped-PWM, `CLOCK_BUSY` and
pending-transfer protocols.
The reference waveform assumes 50% duty. Hold external reset/disable for at
least four reference periods; internal drain proofs do not validate runt
external reset pulses.
Gate regression uses the PDK's uniform 1 ns specify model, not extracted SDF.
Icarus does not implement cell timing checks or some edge-sensitive `ifnone`
arcs; this simulation demonstrates behavior, not timing signoff.

### Reproducing the standard CI build

The release workflow uses
[`TinyTapeout/tt-gds-action@ttgf26c`](https://github.com/TinyTapeout/tt-gds-action/tree/ttgf26c)
with LibreLane **3.0.14** and the GF180MCU `gf180mcuD` PDK, Ciel revision
`54435919abffb937387ec956209f9cf5fd2dfbee`. With the action's support tools
and toolchain installed, run:

```sh
python3 tt/tt_tool.py --create-user-config --pdk gf180mcuD
python3 tt/tt_tool.py --harden --pdk gf180mcuD
python3 tt/tt_tool.py --create-tt-submission --pdk gf180mcuD
```

No manual resume, custom workflow command or `src/harden.sh` invocation is
needed. `src/config.json` includes the native extracted repair/reroute passes.
The final electrical passes legalize locally rather than spreading the
whole design again; each is followed by routing, antenna checks and fresh
extraction. The final fill step places the DDR well tap.

The PLL predecodes the timer's high-pair predicate alongside the timer
increment. Reference-event capture therefore avoids the low-bit decode
chain without changing the captured predicate or adding protocol latency.
The SS hold-repair target is 0.35 ns to leave placement space for extracted
electrical repairs; actual hold slack is still checked at every signoff corner.
Signoff clock periods, uncertainty, derates and physical-proof limits remain
unchanged. The generated Tiny Tapeout configuration checks nine Liberty/RC
corners; `src/pll_corners.json` supplies the optional 15-corner signoff set.

Timing and waveform results belong to the layout that produced them.
Repeat [the PVT replay and pulse envelope checks](test/README.md) on the
final signal netlist and extracted parasitics before claiming transistor-level
qualification of a new route. Gate regression is functional, not SDF signoff.
Formal EQY is not run. Macro DRC does not establish full-chip density closure;
full-chip IR-drop signoff requires actual supply-source locations.

