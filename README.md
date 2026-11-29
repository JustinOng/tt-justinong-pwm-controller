![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# Reference-clock PWM controller

Eight SPI-controlled LED PWM outputs for Tiny Tapeout GF180. Implements the
reference-only configuration of [SPEC.md](SPEC.md): a shared 16-bit counter,
four fractional bits with bit-reversed temporal dithering, double-buffered
configuration, atomic rollover commits, and a power-of-two tick divider.

All logic uses the external `clk`. There is no PLL, oscillator, generated clock,
or asynchronous configuration-transfer domain. `CAPABILITIES` reports no PLL.
Physical area, timing closure, and optical performance are not yet characterised.

See [the datasheet](docs/info.md) for pin assignments, SPI timing and startup.
Run the pin-level cocotb regression with:

```sh
python3 -m pip install -r test/requirements.txt
make -C test
```

RTL parameters support `1 <= PWM_WIDTH <= 32`, `0 <= FRAC_WIDTH <= 8`,
`PWM_WIDTH + FRAC_WIDTH <= 32`, and `ENABLE_TICK_DIV` zero or one.
There are always eight channels. For example, test an integer-only build with
`make -C test -B PWM_WIDTH=4 FRAC_WIDTH=0 ENABLE_TICK_DIV=0`.
