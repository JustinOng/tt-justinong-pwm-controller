![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# PLL-clocked PWM controller

The controller implements one channel. The default 1×1 profile uses a 16-bit
counter and four fractional bits, without the optional tick divider:
one selected-clock cycle is one PWM tick.

SPI and supervision use external `clk`. An integrated experimental GF180
all-digital PLL supplies ×2/×4/×8 PWM clocks. Reset selects reference-clock
bypass. Hardware bypass and PLL faults stop PWM, cancel transfers, and recover
without waiting for an oscillator edge. `CAPABILITIES` reports one channel,
PLL hardware, maximum multiplier exponent, and tick divider.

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

External `clk` is limited to **4 MHz (250 ns)**. PLL multiplication is at most
**×8**, giving a maximum selected PWM clock of **32 MHz (31.25 ns)**.
Reference bypass is limited to 4 MHz. Oscillator acquisition can run faster
than the selected operating target, so STA retains faster free-running bounds.

## Physical implementation

The 1×1 tile is 346.64 × 160.72 µm. Timing constraints cover all nine PVT/RC
corners. CDC budgets follow the minimum oscillator period at each corner:

| PVT | DCO/guard period | Gray/tuning bound | Bundled-shadow bound |
|---|---:|---:|---:|
| FF / −40°C / 3.6 V | 9 ns | 4 ns | 18 ns |
| TT / 25°C / 3.3 V | 17 ns | 8 ns | 34 ns |
| SS / 125°C / 3.0 V | 31.25 ns | 15.125 ns | 62.5 ns |

The CTS representative PWM clock uses 31.25 ns. The reference and generated
bypass clocks use 250 ns. Extracted timing signoff is required before claiming
timing closure.

These bounds are not PLL lock-range guarantees. The present open-loop Liberty
estimates have no common FF/SS tuning range. The PLL remains experimental;
software must check lock/fault and support reference bypass.

Electrical limits are 3 ns transition, 0.2 pF capacitance, fanout 10, 4 ns I/O delays,
72.91 fF output loads, 0.25 ns uncertainty, and 5% timing derates. Oscillator
roots use the full 3 ns transition bound. Exceptions cover first synchronizer
stages, local PFD/reset initialization, isolated clock-selection control, and
the intentional ring feedback arc. Gray/tuning crossings are bounded to
`T/2 − 0.5 ns`; disabled multiplier decode remains bounded to 16 ns.
Bundled shadows have a `2T` data-plus-setup bound. Core capture requires three
PWM clock intervals after first-stage request sampling. Extracted checks
account for source, request-sampler and capture clock insertion.
Asynchronous output isolation has an 8 ns physical-response bound; ordinary
PWM output data has clock-relative 4 ns I/O constraints.
The diagnostic clock monitor uses the same 4 ns budget, with rising and falling
transitions timed to their matching source-clock edges.
CTS builds the shared PWM tree once; timing repair and signoff restore both
generated-clock source relationships. The one-load feedback-divider clock is omitted only
from CTS to avoid OpenROAD's recursive gater-cloning traversal of its data loop.

Final extracted STA also runs an independent physical proof at every corner:
Gray launch skew, bundled-data clock-latency reserve, both oscillator
half-cycles at all 16 taps, reset recovery before the earliest startup edge,
all 30 directed adjacent-tap switching windows, tuning-update separation,
source-slew envelopes, and PFD reset-pulse width including assertion skew.
The PFD uses four preserved `dlyc` reset-delay cells. Proofs use 0–3 ns input
slews, 5% early/late derates, and at least 0.25 ns margin. Recovery requirements
use the complete Liberty table envelope, including zero-slew extrapolation,
because the GF180 recovery tables are not monotonic in either slew.
A missing path or failed proof aborts signoff.
The proof runs in a separate STA process, without modifying ordinary signoff
clocks, case analysis, exceptions, or extracted topology.

Pre-silicon timing does not establish optical performance, silicon oscillator
range, acquisition robustness, jitter or synchronizer metastability MTBF.
I/O closure assumes the SDC's ideal-input `inv_4` clock and `inv_1` data
driving-cell models, not arbitrary pad/board waveforms. Clock-selection and
bundled-data exceptions require the datasheet's stopped-PWM, `CLOCK_BUSY` and
pending-transfer protocols.
Gate regression uses the PDK's uniform 1 ns specify model, not extracted SDF.
Icarus does not implement cell timing checks or some edge-sensitive `ifnone`
arcs; this simulation demonstrates behavior, not timing signoff.
Magic DRC, LVS and routing antenna checks run; KLayout DRC/XOR and formal EQY
do not. Full-chip IR-drop signoff requires actual supply-source locations
(`VSRC_LOC_FILES`), which this macro build does not provide.

Build with LibreLane **3.0.14** (container
`ghcr.io/librelane/librelane:3.0.14`, image digest
`sha256:f91b21d75f79871f9ccf37451020b5d2f7b3236881a997ff709c561e8280a30f`)
and the GF180MCU `gf180mcuD` PDK, Ciel revision
`54435919abffb937387ec956209f9cf5fd2dfbee`.
Set `PDK_ROOT` to the directory containing `gf180mcuD`, then run:

```sh
python3 tt/tt_tool.py --pdk gf180mcuD --create-user-config
python3 -m librelane --manual-pdk --pdk-root "$PDK_ROOT" \
    --pdk gf180mcuD src/config_merged.json
```

The flow performs two extracted-RC timing ECOs followed by four electrical ECOs,
rerouting and re-extracting after each. Optimization uses SS/max-RC with a
0.6 ns hold reserve in timing ECOs and 10% slew headroom throughout.
Electrical-only ECOs use incremental placement to redistribute neighboring
cells around widened gates before legalization.
All nine corners, including FF/min-RC, must independently pass final signoff;
fast-corner hold is never assumed from SS optimization. Final checks use the
last extraction, not placement estimates.

OpenROAD
[`checkDriverArcSlew`](https://github.com/The-OpenROAD-Project/OpenROAD/blob/dcf36133a369abc8f3c5e5738cd4d82e4903c0e0/src/rsz/src/RepairDesign.cc#L871-L898)
evaluates the link-cell timing model directly. LibreLane's Tcl-array library
loading does not preserve requested corner order; the repair hook therefore
verifies that actual link cells use SS models and fails otherwise. A successful
repair command is not closure.



### Measured signoff

Fresh RTL-to-GDS run `src/runs/pll-final-four-fresh` closes the default 16+4-bit
1×1 profile. Worst slack across the three extracted RC corners for each PVT:

| PVT | Setup slack (ns) | Hold slack (ns) |
|---|---:|---:|
| FF | +1.9381 | +0.1193 |
| TT | +4.7188 | +0.4158 |
| SS | +1.6166 | +0.5744 |

All nine corners have zero setup, hold, transition and capacitance violations.
All 81 independent physical proofs pass; the smallest reported margin is
1.004055 ns for next-rise tap switching at FF/max-RC, above the 0.25 ns requirement.
Magic DRC, LVS and routing antenna checks pass. Reports are in
`106-openroad-stapostpnr/summary.rpt` and its per-corner
`pll_physical_checks.rpt` files; implementation outputs are under `final/`.
These results retain the clock, I/O, protocol and physical-model limits above;
changing the profile or frequency requires a new complete signoff.
RTL regression passes 13/13 tests; Liberty-envelope regression passes 4/4.
Gate regression on this exact final routed netlist passes 6/6, including
actual synthesized PLL acquisition, PWM/bypass operation and out-of-range fault
fallback. Its results are in `runs/toolchain/rigorous-gates-final-results.xml`;
the netlist SHA-256 is
`3e40c76823d289da11020996cd845c25048971d061c2ab5064acb6c7c1090fa4`.
