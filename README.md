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
roots use the full 3 ns transition bound. Exceptions cover explicitly paired
first-stage request/acknowledgement crossings, first-stage PFD sampling,
local asynchronous resets, isolated clock-selection control, and the intentional
ring feedback arc. Second synchronizer stages and phase decode remain timed.
Gray/tuning crossings are bounded to `T/2 − 0.5 ns`; disabled multiplier decode
remains bounded to 16 ns. Bundled shadows have a `2T` data-plus-setup bound.
Core capture requires three PWM clock intervals after first-stage request
sampling. Extracted checks account for source, request-sampler and capture
clock insertion. Signoff rejects missing clocks, unconstrained endpoints,
missing max/min paths through bounded CDCs and second synchronizer stages,
and missing clock-relative PWM output timing. Asynchronous isolation bounds
cannot substitute for ordinary PWM data timing. `timing_coverage.rpt` records
disabled timing arcs for review.
Asynchronous output isolation has an 8 ns physical-response bound; ordinary
PWM output data has clock-relative 4 ns I/O constraints.
The diagnostic clock monitor uses the same 4 ns budget, with rising and falling
transitions timed to their matching source-clock edges.
CTS builds the shared PWM tree once; timing repair and signoff restore both
generated-clock source relationships. The one-load feedback-divider clock is omitted only
from CTS to avoid OpenROAD's recursive gater-cloning traversal of its data loop.

Final extracted STA also runs an independent physical proof at every corner:
Gray launch skew, bundled-data clock-latency reserve, both oscillator
half-cycles at all 16 taps, clock pulse/period bounds, startup reset recovery
and removal, reset pulse/drain timing, all 30 directed adjacent-tap switching
windows, tuning-update separation, source-slew envelopes, PFD reset-pulse
width including assertion skew, and the pair-clear latency before phase sampling.
The PFD uses four preserved `dlyc` reset-delay cells. Path proofs use 0/3 ns
early/late launch slews, 5% delay derates, and at least 0.25 ns margin.
Liberty constraint envelopes cover 0–3 ns, including zero-slew extrapolation,
because the GF180 recovery tables are not monotonic in either slew.
A missing path or failed proof aborts signoff.
The proof runs in a separate STA process, without modifying ordinary signoff
clocks, case analysis, exceptions, or extracted topology.

Pre-silicon timing does not establish optical performance, silicon oscillator
range, acquisition robustness, jitter or synchronizer metastability MTBF.
The self-clearing PFD's arbitrary-phase recovery/removal cannot be proven by
periodic STA: its pulse-width proof is not proof against metastability or missed
events. Two-stage PFD sampling protects the digital controller; transistor-level
and silicon characterization remain required for PLL acceptance.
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
Magic DRC, LVS and routing antenna checks are enabled. The protected template
defaults leave KLayout DRC and stream-out XOR disabled; the optional invocation
below enables those additional checks without editing the protected section.
Extracted signoff also rejects missing or nonzero final routing-antenna metrics:
LibreLane's antenna-report step alone does not reject violations.
Formal EQY is not run. Macro DRC does not establish full-chip density closure.
Full-chip IR-drop signoff requires actual supply-source locations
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

For additional GF180 FEOL/BEOL/connectivity/off-grid DRC and Magic/KLayout
stream-out XOR validation, replace the LibreLane command above with:

```sh
python3 -m librelane --manual-pdk --pdk-root "$PDK_ROOT" \
    --pdk gf180mcuD \
    --override-config 'RUN_KLAYOUT_XOR=true' \
    --override-config 'RUN_KLAYOUT_DRC=true' \
    --override-config "KLAYOUT_DRC_RUNSET=$PDK_ROOT/gf180mcuD/libs.tech/klayout/tech/drc/gf180mcu.drc" \
    --override-config 'KLAYOUT_DRC_DEFINES=metal_top 11K metal_level 5LM mim_option B feol true beol true conn_drc true offgrid true run_mode deep' \
    src/config_merged.json
```

The flow performs two extracted-RC timing ECOs followed by three electrical ECOs,
rerouting and re-extracting after each. Optimization uses SS/max-RC with a
0.8 ns hold reserve in timing ECOs and 10% slew headroom throughout.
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

### Why five post-extraction passes?

The limiting check was **transition time**, not setup. On the archived
`fabrication-closed` layout, signing off the initial extraction and each
successive repair prefix gave 58, 19, 2, 3, 7 and 0 worst-corner slew violations.
Even the initial extraction passed setup and hold on this layout. Stopping
after pass five passed all nine corners; a sixth reroute was unnecessary.

One timing ECO followed immediately by one electrical ECO also closed that
layout, but left nine slew violations on a fresh build of the same RTL.
With the original pass order the fresh layout first closed after four passes
(`bounded-4-signoff`), but the archived layout still failed at four. Five is
the shortest prefix that passed on both, not a guarantee for other routes.

On the fresh layout, `src/runs/bounded-5-signoff` continued from the fifth
extraction through GDS and signoff. Worst setup/hold slack was +0.8715/+0.1460 ns.
All 135 PLL physical checks passed, as did routing antenna, Magic/KLayout DRC,
stream-out XOR and LVS. Gate regression passed 6/6 on that powered netlist
(`runs/five-pass-gates/results.xml`).

A separate RTL-to-GDS run with the five-pass configuration (`src/runs/five-pass-rtl`)
also passed nine-corner signoff, DRC, XOR and LVS. Worst setup slack was
+1.0056 ns; worst hold slack was only +0.0012 ns. Keep the fast-corner hold check.

### Archived six-pass signoff

Fresh RTL-to-GDS run `src/runs/fabrication-closed` closes the reviewed default
16+4-bit 1×1 profile with the additional KLayout checks enabled. Its archived
configuration predates restoration of the protected defaults; use the optional
invocation above to enable equivalent checks. Worst slack across the three
extracted RC corners per PVT:

| PVT | Setup slack (ns) | Hold slack (ns) |
|---|---:|---:|
| FF | +2.0319 | +0.0023 |
| TT | +4.7904 | +0.2288 |
| SS | +1.7586 | +0.7852 |

All nine corners have zero setup, hold, transition and capacitance violations.
The smallest hold slack is only 2.3 ps **after** the 0.25 ns uncertainty and
5% derates; there is little additional hold headroom.
All 135 independent physical proofs pass. The smallest margin is 0.608169 ns
for previous-fall tap switching at FF/min-RC, above the unchanged 0.25 ns
requirement. The guard now uses `dlyc`, not `dlyd`: charging waveform and mux
settling exposed a 0.228 ns next-rise margin in the former implementation.

Magic and KLayout DRC, stream-out XOR, LVS and routing antenna checks pass.
Tiny Tapeout precheck passes all 13 checks; its report is
`runs/fabrication-closed-precheck/reports/results.md`.
Timing reports are in the run's `106-openroad-stapostpnr/summary.rpt` and
per-corner `pll_physical_checks.rpt`; implementation outputs are under `final/`.
Fault-injection checks rejected cuts to second-stage synchronizers and the Gray
bus, broad asynchronous clock groups, missing PWM output delays, nonzero antenna
violations and missing antenna evidence.

RTL regression passes 15/15 tests; Liberty-envelope regression passes 9/9.
Gate regression on this exact final routed netlist passes 6/6, including actual
synthesized PLL acquisition, PWM/hardware-bypass operation and out-of-range
fault fallback. Results: `runs/toolchain/fabrication-closed-gates-results.xml`.
The powered netlist SHA-256 is
`18ed64cf15188d7f40fe7eb77238f1cc296bf24e59096e5ad2147026add02679`.
These results retain the clock, I/O, protocol and physical-model limits above;
changing RTL, constraints, profile, layout or frequency requires new signoff.
