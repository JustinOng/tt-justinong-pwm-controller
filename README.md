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
corners, with these DCO/guard period bounds:

| PVT | DCO/guard period bound |
|---|---:|
| FF / −40°C / 3.6 V | 9 ns |
| TT / 25°C / 3.3 V | 17 ns |
| SS / 125°C / 3.0 V | 31.25 ns |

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
the intentional ring feedback arc. Gray crossings have 4 ns bounds; the
disabled multiplier decode and bundled shadows have 16 ns and 18 ns bounds.
Asynchronous output isolation has an 8 ns physical-response bound; ordinary
PWM output data has clock-relative 4 ns I/O constraints.
The diagnostic clock monitor uses the same 4 ns budget, with rising and falling
transitions timed to their matching source-clock edges.
CTS builds the shared PWM tree once; timing repair and signoff restore both
generated-clock source relationships. The one-load feedback-divider clock is omitted only
from CTS to avoid OpenROAD's recursive gater-cloning traversal of its data loop.

Pre-silicon timing does not establish optical performance, silicon oscillator
range, acquisition robustness or jitter.

Build with LibreLane **3.0.14** (container
`ghcr.io/librelane/librelane:3.0.14`) and the GF180MCU `gf180mcuD` PDK.
Set `PDK_ROOT` to the directory containing `gf180mcuD`, then run:

```sh
python3 tt/tt_tool.py --pdk gf180mcuD --create-user-config
python3 -m librelane --manual-pdk --pdk-root "$PDK_ROOT" \
    --pdk gf180mcuD src/config_merged.json
```

The flow performs two extracted-RC timing ECOs followed by an electrical-only
ECO, rerouting and re-extracting after each. Final timing and electrical
checkers run on the last extraction, not on placement estimates.

