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

### Revised Pmod pinout: extracted timing

The remapped GDS (SHA-256
`cb8ee13c9a54d6351f1d227156bee50db87099064b66081f1fa8b0cf50d59c01`)
passed all 15 extracted Liberty/RC corners. Worst setup was **+0.1276 ns**
and worst hold **+0.0744 ns**, both at fast silicon, −40 °C, 3.6 V, max RC.
Setup/hold TNS was zero. Slew, capacitance, fanout, minimum pulse width
and minimum period had no violations. All 345 PLL physical checks passed;
the smallest reserve was 0.270263 ns (clock period, fast-cold/min-RC)
against a 0.250 ns requirement. Routing antenna, Magic and KLayout DRC,
stream-out XOR and LVS passed on this layout.

The stock route missed setup by 0.0777 ns. To produce the signed-off route,
resume from `OpenROAD.RCX-5` with `fast_repair.sdc` at `max_ff_n40C_3v60`,
running `OpenROAD.ResizerTimingPostGRT-1` through `OpenROAD.RCX-1` with
setup/hold repair margins of 0.17/0.075 ns. Then run
`OpenROAD.RepairDesignPostGRT-5` through `OpenROAD.RCX-6` with the stock
PnR SDC and 3% slew and capacitance repair margins. Sign off from
`OpenROAD.STAPostPNR` with `pll_corners.json` layered last. No signoff limits
were relaxed. The source snapshot, logs and artifacts are in
`runs/pmod-pinout.x9cP8Y/`; use `eco/final/`, **not** `route/final/`.

The packaged GDS, LEF and powered netlist were byte-compared to `eco/final/`.
All 13 Tiny Tapeout shuttle prechecks passed. See
`runs/pmod-pinout.x9cP8Y/release/checker/precheck/reports/results.md`.
All eight pin-level scenarios passed on the packaged powered netlist,
including ×2/×4/×8 operation, hardware bypass and out-of-range recovery
(`release/test/results.xml`). This is a functional gate simulation, not SDF timing.

On this route the oscillator started in all 135 transistor-level grid cases.
The 34 static full-tree cases gave 75.194–284.645 MHz and 2.068–7.630 ns
raw-clock startup; six additional cases exercised switched loads. At 4 MHz,
all 1,215 closed-loop RTL replays of the measured grid passed 2,048 tracked
reference cycles each. Acquisition took 47–80 references. Raw oscillator
measurements and replay results are in `char-ring/results.txt` under the run.

Across 35 stationary cases over 1–4 MHz, the extracted pulse screen covered
all 62 PWM clock sinks at all 15 native Liberty/RC corners. Minimum margins
to the pulse limits were **19.679 ns (×2), 5.491 ns (×4), and 0.577 ns (×8)**.
The limiting ×8 high pulse was 26.712108 ns at hot SS, 3.0 V, near a
291.085359 ns reference period. It cleared the required 0.250 ns reserve by
0.327144 ns. See `char-pulse/native-summary.json` for the witnesses.
Separate FS/SF transistor checks cover raw/word clocks and sampled selector
behavior, not full sink-aperture or data-path timing: the PDK has no mixed-corner
Liberty libraries. These are modeled results, not measured silicon limits.

Results below apply only to the earlier layouts.

### Previous stock CI GDS

The stock GF180 CI process built and packaged GDS SHA-256
`9e6ace76a0a82797279cdd31949c42c2ace8590b92a0ecca37b16f996065c1bf` locally.
The nine generated timing corners and a 15-corner replay on the same route
passed (+0.0454 ns worst setup, +0.1517 ns worst hold). All 345 PLL physical
checks passed; the smallest reserve was 0.265806 ns against a 0.250 ns
requirement. LVS, all 13 Tiny Tapeout prechecks and all eight packaged-netlist
scenarios passed. This does not transfer the earlier GDS's transistor-level
pulse characterization to this route. The final electrical
repair legalizes resized cells locally, then reroutes and re-extracts. Final
fill places a well tap beside the DDR flops to meet the GF180 well-tap spacing
rule. No timing limit or precheck is waived.

### Earlier characterized GDS

The frozen 1×1 `paired-bank-signoff` GDS has SHA-256
`41421989702d38aa633bc3fd1825f331ad80c5a96517ecbf5754ab7cab402269`.
It passed all 15 extracted timing corners (+0.151 ns setup, +0.131 ns hold),
345 PLL physical checks, DRC, LVS, XOR, antenna, and all 13 Tiny Tapeout
prechecks. All 23 RTL and eight powered-netlist pin scenarios passed.

The new loop measures a full reference interval in raw ticks of a fixed GF180
ring and corrects the frame by up to one tick from output phase. A fractional
divider schedules each of the `2 × multiplier` high/low intervals on either
raw oscillator edge. A local clock selector chooses between two registered
values. A separate Gray counter on the resulting clock lets the reference
domain detect a clock failure even if the raw ring stops.

Qualification requires the **same routed revision** to pass three independent
checks:

- Replay modeled oscillator periods and startup over PVT in closed loop.
  Check acquisition, average edge count, individual high/low widths, full
  periods, cumulative phase excursion, clock loss, and restart. These are
  PWM-clock quality checks, not a low-jitter clock specification.
- Pass extracted setup/hold and electrical checks at all 15 Liberty/RC
  combinations (five supplied operating points, each with min/nom/max RC).
  Additionally prove the fixed ring's minimum and maximum periods,
  high/low pulses at clock sinks, divider output bounds, asynchronous reset
  release, startup, Gray crossings and bundled-data capture. Receiver
  synchronizer stages and ordinary PWM data remain timed.
- Pass post-route functional regression, DRC, LVS, stream-out XOR, routing
  antenna checks and the Tiny Tapeout precheck on the exact release artifacts.

The fixed oscillator started in 135/135 sampled combinations: five MOS models,
3.0/3.3/3.6 V, −40/25/125 °C, and three RC profiles. These runs truncate the
clock load after two receiver stages. Separate full-tree static simulations
gave 75.335–284.001 MHz and 2.195–7.927 ns startup. Six switched clock-gate
load cases checked intervals during load changes. FS/SF have no supplied
timing libraries: hot, low-voltage, max-RC transistor replays checked the local
selector race and downstream clock distortion, not timing of all data paths.

For stationary references throughout 1–4 MHz, the frozen-route screen covered
35 cases at all 15 native Liberty/RC corners. Worst PWM sink margins to the
pulse limits were **19.753 ns (×2), 5.598 ns (×4), and 0.697 ns (×8)**.
The ×8 limit is a **long high pulse**, 26.656112 ns at hot SS, 3.0 V, near a
291.770525 ns reference period (3.42735 MHz). It clears the 0.250 ns release
reserve by 0.447375 ns. Clock-to-Q probes include the guarded launch slews and
interior Liberty table knots. Finite-aperture SPICE uses Liberty-derated ramps
and measures signed crossing shifts at all 62 PWM clock pins through the
extracted tree. The two closest SS/M0 cases include both 28 ps and 14 ps
integration steps. These are sampled model results, not silicon jitter or yield.
Retained witnesses: `runs/paired-bank-clock-replay/native/pwm-sinks.csv`.
At 4 MHz, closed-loop RTL replay of all 135 grid waveforms at all three
multipliers and three enable phases passed **1,215/1,215**. Lock took 47–71
references in that test. These are modeled oscillator inputs to RTL, not
1,215 transistor-level simulations of the complete controller.

The characterized GDS was frozen. A second hardening of the same RTL needed
one extra local slew repair and passed digital signoff with +0.066 ns setup
and +0.127 ns hold. Its pulse characterization does **not** inherit from the
frozen GDS.

Do not submit `bounded-5-signoff`: it passed 13/13 prechecks but its old
selectable taps have no common FF/SS tuning range. `reciprocal-release-15`
also passed digital signoff, but retained only 0.8 ps of ×8 pulse margin.
Under one-tick reference capture variation its RTL lost lock on reference
229. The paired-timestamp RTL stayed locked for all 2,048 references.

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

### Reproducing the stock and extended builds

The stock release build and the extended characterization build are distinct.
Timing and waveform results belong to the GDS that produced them.
Use the matching source revision to reproduce a historical result; these
commands on the current tree build the remapped design.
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
Set `PDK_ROOT` to the directory containing `gf180mcuD`. The release workflow
uses [`TinyTapeout/tt-gds-action@ttgf26c`](https://github.com/TinyTapeout/tt-gds-action/tree/ttgf26c).
Its build and packaging commands, from a clean checkout with the action's
support tools and toolchain installed, are:

```sh
python3 tt/tt_tool.py --create-user-config --pdk gf180mcuD
python3 tt/tt_tool.py --harden --pdk gf180mcuD
python3 tt/tt_tool.py --create-tt-submission --pdk gf180mcuD
```

To reproduce the separate extended build, generate the user config in another
clean checkout, then run:

```sh
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -v "$PDK_ROOT:$PDK_ROOT" \
  -w "$PWD" -e PDK_ROOT --entrypoint bash ghcr.io/librelane/librelane:3.0.14 src/harden.sh
```

`src/harden.sh` requires a new run directory (`runs/wokwi` by default). It
performs five extracted SS/max-RC repairs, then resizes for fast-cold setup
and hold. A slow-corner pass places a well tap near the DDR selector. The
remaining electrical repairs legalize locally rather than spreading the whole
design again. Extracted hot-SS slew is checked at all three RC corners after
each pass; the build stops rather than submitting if it does not close after
four local ECOs. Each ECO is rerouted and re-extracted. The final invocation uses `src/pll_corners.json`
**after** the generated configuration; otherwise the Tiny Tapeout defaults
drop hot-FF and cold-SS from signoff. The stock action does not call this script.

The hardening command does not rerun transistor characterization. Repeat
[the PVT replay and pulse envelope checks](test/README.md) on the final signal
netlist and extracted parasitics whenever placement, routing or cells change.

OpenROAD
[`checkDriverArcSlew`](https://github.com/The-OpenROAD-Project/OpenROAD/blob/dcf36133a369abc8f3c5e5738cd4d82e4903c0e0/src/rsz/src/RepairDesign.cc#L871-L898)
evaluates the link-cell timing model directly. LibreLane's Tcl-array library
loading does not preserve requested corner order; the repair hook therefore
verifies that actual link cells use SS models and fails otherwise. A successful
repair command is not closure.

### Archived selectable-tap implementation (16+4 only)

The limiting check on that previous implementation was **transition time**, not setup. On the archived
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

Those archived results do not qualify any reciprocal-PLL netlist.
