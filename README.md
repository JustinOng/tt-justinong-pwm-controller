![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# Reference-clock PWM controller

The implementation supports 1–8 channels. The default 1×1 profile uses two
channels with a 16-bit counter and four fractional bits. Other profiles are
supported by the RTL, but do not inherit this physical-fit result.

All logic uses the external `clk`. There is no PLL, oscillator, generated clock,
or asynchronous configuration-transfer domain. `CAPABILITIES` reports the
compiled channel count and no PLL.

See [the datasheet](docs/info.md) for pin assignments, SPI timing and startup.
Run the pin-level cocotb regression with:

```sh
python3 -m pip install -r test/requirements.txt
make -C test
```

RTL parameters support `1 <= NUM_CHANNELS <= 8`, `1 <= PWM_WIDTH <= 32`,
`0 <= FRAC_WIDTH <= 8`, `PWM_WIDTH + FRAC_WIDTH <= 32`, and
`ENABLE_TICK_DIV` zero or one. For example, test two or eight channels with:

```sh
make -C test -B NUM_CHANNELS=2
make -C test -B NUM_CHANNELS=8
```

Other supported widths can also be selected, for example:
`make -C test -B PWM_WIDTH=4 FRAC_WIDTH=0 ENABLE_TICK_DIV=0`.

## Physical validation

LibreLane 3.0.14 completed Classic with post-timing electrical cleanup using
GF180MCU PDK `54435919abffb937387ec956209f9cf5fd2dfbee`. The two-channel,
16+4-bit design occupies exactly 346.64 × 160.72 µm (1×1), with 85.79%
standard-cell core utilization.

Extracted timing closes at **50 MHz (20 ns)** across all nine combinations of
nominal/minimum/maximum RC and TT/25°C/3.3 V, SS/125°C/3.0 V, FF/−40°C/3.6 V.
Worst setup slack is **+0.915 ns** (maximum-RC SS); worst hold slack is
**+0.187 ns** (minimum-RC FF). Setup, hold, slew, capacitance, fanout, minimum
pulse-width and minimum-period violation counts are all zero.

The original limits remain: 3 ns transition, 0.2 pF capacitance, fanout 10,
4 ns I/O delays, 72.91 fF output loads, 0.25 ns clock uncertainty and 5% timing
derates. No false paths, multicycle exceptions or clock-rate reduction were used.
Routing DRC, Magic DRC, antenna and LVS error counts are zero.
All four external-pin regressions pass at RTL and on the routed gate-level netlist.
The independent Tiny Tapeout precheck passes all 13 checks using PDK
`e8daeda73ca8f5814dbc0b11d1d05802251a3750`; its report is
`tt/precheck/reports/results.md`.
This is pre-silicon signoff, not optical or post-silicon characterization.

Generated GDS:
`runs/gds-1x1-n2-signoff-closed/final/gds/tt_um_justinong_pwm_controller.gds`.
Metrics are in `runs/gds-1x1-n2-signoff-closed/final/metrics.json`;
per-corner timing reports are under its `58-openroad-stapostpnr/` directory.

To regenerate with the CI-matching LibreLane version and its GF180 PDK:

```sh
python tt/tt_tool.py --pdk gf180mcuD --create-user-config
python tt/tt_tool.py --pdk gf180mcuD --harden
```

