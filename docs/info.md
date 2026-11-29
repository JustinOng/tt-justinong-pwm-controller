## How it works

Eight edge-aligned, registered PWM channels share a reference-clock counter.
The default implementation has a 16-bit integer duty and four fractional bits.
One shared bit-reversed dither phase distributes fractional extra ticks across
periods. Depth zero ignores the fractional bits; reduced depths use their most
significant bits. Gamma correction belongs on the host.

`PERIOD_TOP + 1` ticks form a period. A tick lasts `2^TICK_DIV_EXP`
reference-clock cycles. Duty values are fixed-point tick counts, not fractions
of the period. They saturate at the period; a separate full-duty mask forces
continuous high output. Zero duty never emits pulses.

Duty, period, full-duty mask and dither depth are shadowed. START loads all
shadows and starts at counter/dither phase zero. COMMIT applies them together
at the next rollover, preserving dither phase. The first new period uses the
new configuration. STOP cancels pending work and clears the outputs/timebase,
but retains shadows. Reset or `ena=0` clears all configuration.

This build uses `clk` directly throughout; no PLL is implemented. PLL lock and
fault read zero, bypass reads one. The only legal CLOCK_CONFIG values are
`0x01` (monitor off) and `0x11` (monitor on), written while stopped.
A new FORCE_BYPASS assertion stops PWM, cancels a transfer, and retains
shadows. After recovery, START works even while FORCE_BYPASS remains high.
The monitor exposes raw `clk` when enabled and is low during reset/recovery.
It is diagnostic, not a glitch-free clock output.

### Pins

| Pins | Function |
|---|---|
| `clk`, `rst_n`, `ena` | Reference clock, active-low reset, project enable |
| `ui_in[0:3]` | SPI SCLK, MOSI, CS_N, FORCE_BYPASS |
| `ui_in[7:4]` | Reserved; tie low |
| `uo_out[7:0]` | PWM channels 7 through 0 |
| `uio[0]` | MISO; high-impedance when deselected/reset/disabled |
| `uio[1]` | PLL locked (zero) |
| `uio[2]` | Clock monitor |
| `uio[3]` | Configuration transfer pending |
| `uio[4]` | PLL fault (zero) |
| `uio[7:5]` | Unused inputs |

## How to test

SPI is mode 0, MSB first: one command byte (`bit7=read`, `bits6:0=address`)
followed by 32 data bits. Writes take effect only on CS_N deassertion after
exactly 40 rising SCLK edges; short/overlong writes are discarded. Read data
is captured after the header and sent during the data portion.

Use SCLK at most `f_REF/16`, with each high/low interval at least eight
reference cycles. MOSI changes on falling SCLK edges, with four-cycle
setup/hold around rising edges. CS_N setup, hold after the final falling
edge, and inactive time must each be at least four cycles. Hold CS_N high
during reset/disable and for at least four cycles after release.

The register map and host validity rules are in SPEC.md, Sections 13–14.
DEVICE_ID is `0x50574D38`. CAPABILITIES reports the compiled widths, eight
channels, optional tick division, and no PLL or channel offsets.
Undefined and write-only registers read zero; upper unused duty bits are
ignored on writes and read zero. Host software must enforce all other
value ranges, reserved bits and command sequencing.

Example startup (addresses and data in hexadecimal):

1. Release reset with `ena=1`, CS_N high; wait at least four reference cycles.
2. Read `00` and `06` to identify the device and capabilities.
3. Write `04=00001387` for 5,000 ticks per period, `07=00000004`
   for four dither bits, and `10=00009C40` for channel 0 at 50% duty.
4. Write COMMAND `02=00000001` (START); wait for STATUS pending=0, running=1.
5. Write new shadows, then COMMAND `02=00000004` (COMMIT).
   Do not modify shadows until pending clears.
6. COMMAND `02=00000002` stops; wait four reference cycles before
   reconfiguring or restarting. Change tick division/clock monitoring only
   while stopped with no pending transfer or clock recovery.

At 20 MHz, the example produces 4 kHz PWM with a 50 ns minimum tick.
These are arithmetic settings, not characterised silicon limits.

Run `make -C test` after installing `test/requirements.txt` and Icarus Verilog.
No physical timing, tile-fit or post-silicon optical claims are made.

## External hardware

Provide a reference clock, an SPI host and external LED current drivers.
Do not drive LEDs directly from the PWM pins. Driver response determines the
usable minimum pulse width; increase the tick-divider exponent if necessary.
