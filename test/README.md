# PWM pin-level regression

Install Icarus Verilog and `pip install -r requirements.txt`, then run `make`
from this directory. `test.py` drives only Tiny Tapeout pins. RTL-only
`test_pll.py` also pauses the PWM clock for CDC/startup overwrite coverage
and forces the oscillator model to test stuck-low/high recovery.
`results.xml` contains results; `tb.fst` contains the waveform.
The ordinary pin tests use the supported 4 MHz reference. Monitor levels are
sampled within each half-cycle; asynchronous reset/disable isolation is
checked against its 8 ns response budget, not zero-delay RTL scheduling.

The pin regression uses mode-0 SPI on `uio[0]` (CS_N), `uio[1]` (MOSI),
`uio[2]` (MISO) and `uio[3]` (SCLK). The project may only drive `uio[2]`
(`uio_oe=0x04`), and only with CS_N low, `ena=1` and reset released.
`PLL_FORCE_BYPASS` is on `ui_in[0]`; the remaining dedicated inputs are
ignored. Observe `PWM0`, `PLL_LOCKED`, `PLL_FAULT` and `CLK_MON` on
`uo_out[0]` through `uo_out[3]`, respectively; `uo_out[7:4]` stay low.
`STATUS[3]` (address `0x01`) is reserved and must always read zero; the
host never waits for a duty-transfer pending flag.

RTL counter and fractional widths can be overridden. Legal widths satisfy
`PWM_WIDTH >= 1`, `FRAC_WIDTH >= 0`, and `PWM_WIDTH + FRAC_WIDTH <= 16`.
CI runs the full PLL/interface suite at 12+3 and the interface suite at
4+0, 1+0 and 12+4 (the 16-bit duty boundary):

```sh
make -B
python -m cocotb_tools.check_results results.xml
for profile in "4 0" "1 0" "12 4"; do
    set -- $profile
    make -B PWM_WIDTH="$1" FRAC_WIDTH="$2" COCOTB_TEST_MODULES=test
    python -m cocotb_tools.check_results results.xml
done
```

The controller implements one channel. The default 1×1 profile uses a
12-bit counter and three fractional duty bits. No optional tick-divider
hardware or divider configuration register is implemented.

### Register and sequencing contract

SPI is mode 0, MSB-first: an eight-bit command (`R/W` in bit 7, seven-bit
address) followed by a 16-bit payload. A write is accepted only after exactly
24 rising SCLK edges and CS_N release. Short, overlong and old 40-edge write
frames must not change registers. `DEVICE_ID` at `0x00` is `0x4D39`.
`STATUS` remains at `0x01`, `CMD` at `0x02`, `CONFIG` at `0x03`,
`PERIOD` at `0x04`, and `DUTY` at `0x10`. Undefined addresses including
removed `DITHER_CONFIG` at `0x07` read zero and ignore writes.

CONFIG bit 0 is requested EN, bit 1 enables monitoring, and bits 3:2 select
bypass/×2/×4/×8. A rising EN edge loads the stopped settings and starts at
counter and dither phase zero. Rewriting EN=1 does not restart PWM.
PERIOD writes are accepted only with EN=0; running and startup writes are
ignored, not deferred. DUTY writes are accepted at any time, including startup
and an outstanding internal transfer. The newest received duty automatically
applies at a safe rollover, without tearing, midperiod pulse changes, or
resetting dither phase. Rapid writes may coalesce; the latest must eventually
apply. Clearing EN stops safely and retains stored settings.

CMD bit 0 is CLEAR_ERRORS; all other bits are ignored and CMD reads zero.
There is no COMMIT command or host-visible pending indication. Clock or monitor
changes require a separate settled stopped write, with EN=0, RUNNING=0 and
CLOCK_BUSY=0. Clearing EN while running must preserve clock/monitor fields,
followed by at least four reference cycles of settling. Unchanged clock/monitor
fields remain legal while running. CONFIG.EN can read one before
STATUS.RUNNING acknowledges startup; duty writes remain legal in this window.

DUTY is always fixed point using every `FRAC_WIDTH` bit. All ones across the
implemented duty width is the full-on sentinel (`0x7FFF` for default 12+3).
Zero remains continuously low; other values are fixed-point pulse widths
saturated at the active period. There is no configurable dither depth.

The pin scoreboard checks every sample of every complete PWM period against
whole received duties and the uninterrupted dither phase. Wide profiles issue
several back-to-back duty writes before one rollover, then demand eventual
application of the latest value. The RTL-only clock-pause case additionally
holds a real CDC transfer outstanding across repeated host writes, both during
startup and after RUNNING. It verifies readback, latest-value delivery, ignored
startup PERIOD writes, and zero reserved STATUS bits. Sticky PLL-fault tests
prove reserved CMD bit 1 and malformed CLEAR_ERRORS frames cannot clear a fault,
while an exact 24-edge CMD bit 0 frame does.

Forced bypass and PLL faults clear requested EN, restore stored bypass and
retain monitoring and stored settings. Recovery leaves PWM stopped; a fresh
EN rising edge restarts in bypass after CLOCK_BUSY clears.

The RTL PLL regression exercises ×2/×4/×8 at 1 MHz, 4 MHz and an off-grid
interior reference. It checks the selected monitor's average edge count,
cumulative phase excursion and bounded high, low and full periods, then checks
PWM clock consumption. Separate cases cover failed startup, post-lock raw or
selected-clock loss, a live out-of-range reference, automatic duty updates,
startup/held-transfer overwrites, and forced bypass. Illegal combined,
running, or busy clock/monitor
changes must not release PWM isolation or replace valid configuration;
an injected fault during a clock change must override host configuration.

The standalone tracking tests (`python -m unittest discover -s test -p
test_pll_tracking.py -v`, from the repository root) exercise a legal slow x8
reference ramp into an exact 17-raw-tick plateau, and inject sustained +2
and −2 edge errors after genuine lock. Acquisition requires 32 consecutive
qualified references with ±1 output edge per 8-reference window and valid
phase. Once locked, two adjacent opposite exact ±2 windows can cancel only
with valid phase throughout. Same-sign errors still fault on the 16th
consecutive unqualified reference; two empty windows independently fault.
The phase-veto regression injects 66/62-edge pairs at the monitor inputs
after genuine ×8 lock. A clean pair preserves lock; repeating the pair with
one bad interior phase sample per 66-edge window faults on the 16th
consecutive unqualified reference.

For gate-level simulation, harden the project with the revised pinout, copy
the final `tt_um_justinong_pwm_controller` powered netlist (`*.pnl.v`) to
`gate_level_netlist.v`, set `PDK_ROOT`, and run `make -B GATES=yes`.
Earlier frozen netlists have the previous pinout; their results do not
verify the remapped design.
The gate regression enables the PDK model's uniform 1 ns specify-path arcs
and runs `test_gate_pll.py`: selected-clock pulse and ratio measurements,
synthesized-PLL PWM, hardware bypass, and out-of-range fault recovery. The
ring's model period is about 10 ns, not the physical period at any PVT corner.
Icarus also reports unsupported edge-sensitive `ifnone` paths; gate simulation
is a functional check, not timing-check coverage.

For closed-loop PVT replay, use `pll_pvt_sweep.py` with one or more raw-ring
characterization CSVs. Run from the repository root, for example:

```sh
python3 test/pll_pvt_sweep.py --topology fixed-c --raw-measure-at pll.raw_clock \
    --probe-half-quota --output runs/pll-pvt-replay/results.csv \
    /path/to/same-checkpoint/summary.csv
```

The runner compiles the PLL and oscillator RTL with `pll_pvt_tb.sv` and supplies
the measured high, low and startup intervals to the oscillator via plusargs.
For multi-node PEX tables, add `--raw-measure-at pll.raw_clock` to select only
the oscillator's RTL output. `--rtl PATH` replays an alternate controller.
It covers all three ratios at endpoint and off-grid references with three
enable phases each. `--bounds` also replays measured period extrema with the
median duty split; `--probe-half-quota` challenges the transitions near two
and three raw ticks per nominal half-cycle, including half-tick resonances.
An optional invalid reference step must fault and then reacquire after disable
and return to the original reference.
Results include lock/fault latency, phase error and pulse extrema.
Replay references have nominal 50% duty. The sampling does not qualify
arbitrarily narrow source pulses or arbitrary abrupt in-range retuning.
The pulse screen uses high/low bounds of 1/4 to 3/4 of nominal output period
and complete-period bounds of 1/2 to 3/2; it is not a low-jitter spec.

An RTL replay driven by measured raw-ring intervals does not prove physical
PLL timing, noise, reference CDC metastability rate or silicon lock range.
Fresh extracted STA and transistor-level pulse checks remain required.

`pll_pulse_envelope.py` complements sampled RTL replay with an analytic
stationary pulse screen. Pair a raw-ring CSV row with a same-corner routed
physical-proof report, as in:

```sh
python3 test/pll_pulse_envelope.py --topology fixed-c --grid half \
    --aligned-hold half --paired-quota --required-reserve-ns 0.25 \
    --capture-extra 1 --observation word_pwm_sinks \
    --raw-measure-at pll.raw_clock --launch-measure-at pll.oddr_word_clock \
    --lane-origin pll.oddr_word_driver/Z \
    --case ss-max /path/to/same-checkpoint/summary.csv ss 3.0 125 /path/to/same-checkpoint/ss-max.rpt \
    --pairs ss-max /path/to/same-checkpoint/ss-max.rpt word_pwm_sinks \
    --edge-offsets ss-max /path/to/same-checkpoint/ss-max-offsets.rpt \
    --output runs/pll-pvt-replay/pulse-envelope.csv
```

Generate the sink offsets first, using the **same** corrected physical proof,
netlist, SPEF, Liberty, transistor model, cell extraction and coupling factor
as the case being screened. Example for SS, 125 °C, 3.0 V, Miller factor 0:

```sh
python3 test/characterize_mux_aperture.py \
    --proof "$REPORT" --netlist "$NL" --spef "$SPEF" --liberty "$LIBERTY" \
    --pdk "$PDK_ROOT/gf180mcuD" --corner ss --temperature-c 125 --voltage-v 3.0 \
    --mux-spice "$PEX/gf180mcu_fd_sc_mcu7t5v0__mux2_1.spice" \
    --driver-spice "$PEX/gf180mcu_fd_sc_mcu7t5v0__clkbuf_2.spice" \
    --tree-spice "$PEX" --miller 0 --work "$NEW_WORK_DIR"
```

Use `$NEW_WORK_DIR/offsets.log` for `--edge-offsets`. A Liberty table slew is
not a measured 30–70% duration: for this library the duration of a linear
0–100% ramp is `table_slew × 0.5 / (0.7 − 0.3)`. The 50% timestamp stays fixed.
For native MOS corners the sink replay requires `ODDR_CLKQ_SWEEP_NS` records
for both launching flops; archived endpoint-only aperture reports are not valid inputs.
Static-data and finite-aperture runs use the same routed cells, shunt coupling
factor and receiver loads. Offsets are rounded outward *after* comparing the
50% crossings at the same PWM clock pin. This is a sampled PVT/aperture result.

The release example uses the paired-timestamp correction. At ×8 the
screen bounds two adjacent reference counts jointly because they share
the middle timestamp. ×2 and ×4 do not use this correction. Omit
`--paired-quota` for older netlists: adding it to their reports would
claim a guard they do not implement. `--required-reserve-ns 0` checks
only the mathematical specification, not the 250 ps release guard.

Set `--grid whole` for a rising-edge-only divider. `--aligned-hold half`
requires the RTL to neutralize the phase correction on measured counts
divisible by the multiplier after acquisition. Use `whole` if the hold is
only at twice the multiplier, or `none` if there is no guaranteed exposed
hold. The tool checks exact raw-count breakpoints and interval limits over
continuous stationary references. It uses the measured raw period spread,
allows one additional captured raw tick of either sign by default, and
allows both correction signs. Lane paths and successive frame updates are
combined conservatively, without canceling same-lane same-polarity path spread.
CSV margins include the raw input row, observation, both launch lanes and
output polarities, and a worst-case reference/frame witness for every bound.
Do not transfer a routed envelope to a different checkpoint or to RTL
with a different hold rule. In particular, replaying a sticky controller
against older non-sticky route data is a prospective screen, not a bound
on either built implementation. ODDR pulse calculations also require a
separate proof of the select/data timing; they cannot detect mux glitches.

Add `--pairs CASE_ID PAIR_REPORT RECEIVER_OR_GROUP` to use signed `ODDR_PAIR_NS`
or `XOR_PAIR` bounds. Pair the paths within each receiver before taking an
envelope across a group; never subtract paths to two different receivers as a
pair. A lane report conservatively supplies any missing full-period pairs.

When same-checkpoint transistor characterization bounds the extra latency
caused by a finite data/select gap, pass `--aperture-ns EARLY LATE`.
The screen charges the full interval `LATE − EARLY` to every width bound,
including periods; opposite edges need not share the same perturbation.
If characterization distinguishes lanes and output polarities, use
`--edge-offsets CASE_ID OFFSET_REPORT` once per case. The report
must give signed intervals in nanoseconds for every lane and output polarity.
Root observations use `ODDR_EDGE_OFFSET_NS`; PWM receiver observations require
`ODDR_PWM_SINK_EDGE_OFFSET_NS`. A driver-only report is rejected for sinks.
With neither option the result assumes stable data at the select edge.

If the lane report is anchored downstream of the capture clock, set both
`--raw-measure-at` and `--launch-measure-at` to corresponding nodes of the
same extracted waveform run. For the local ODDR branch, use
`--launch-measure-at pll.oddr_word_clock --lane-origin pll.oddr_word_driver/Z`
with a report tagged `ODDR_LANE_ORIGIN pll.oddr_word_driver/Z`. Only the
capture node's period sets possible counter words. Widths start at the launch
node, so propagation up to that node is not separately counted as lane skew.
In production `pll_physical_checks.rpt`, the word-origin groups are
`word_root`, `word_mux`, and `word_pwm_sinks`; use the same group for
`--observation` and the final `--pairs` argument.

If the lane report is unavailable, pass `-` as its argument. This reports
the raw-only differential-skew budget and exits with status 2 rather than
claiming routed coverage. A negative margin or missing feasible word exits
with status 1; it is a conservative failure to establish the bound, not
necessarily an observed bad waveform. A conditional pass requires verified
input envelopes and transition logic; it is not silicon qualification.
Run its arithmetic tests with
`python -m unittest discover -s test -p test_pll_pulse_envelope.py -v`.

The Liberty recovery-envelope arithmetic has a separate isolated regression:
`python -m unittest discover -s test -p test_pll_liberty.py -v` from the repository
root. CI runs it alongside the RTL regression.
