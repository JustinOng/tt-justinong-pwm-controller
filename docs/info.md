## How it works

The controller implements one PWM channel. The default physical-build profile
for the 1×1 tile has a 12-bit counter and three fractional duty bits.
A bit-reversed dither phase distributes
fractional extra ticks across periods. Depth zero ignores
the fractional bits; reduced depths use their most significant bits. Gamma
correction belongs on the host.

`PERIOD_TOP + 1` selected PWM-clock cycles form a period; there is no tick
divider. PLL ×2/×4/×8 and clock monitoring remain available. Duty values are
fixed-point tick counts, not fractions of the period. They saturate at the
period. All ones across the implemented duty bits (`0x00007FFF` in the 12+3
profile) is a full-on sentinel, independent of dither depth, including depth
zero. Zero duty never emits pulses.

Duty, period and dither depth are shadowed. A rising edge of `CONFIG.EN`
loads all shadows and starts at counter/dither phase zero. `CMD.COMMIT`
applies them together at the next rollover, preserving dither phase. The
first new period uses the new configuration. Shadow writes alone do not
apply changes, and rewriting EN=1 neither restarts PWM nor loads shadows.
A falling EN edge cancels pending work, forces output low, and retains
shadows; the next rising EN edge reinitializes all private timebase state.
Reset or `ena=0` clears all configuration.
Hold `rst_n=0` or `ena=0` for at least four full reference-clock periods.
The reference clock must run during reset release; arbitrary runt reset pulses
are outside the timing model.

The reciprocal digital PLL targets a 1–4 MHz external reference and ×2/×4/×8
multiplication. At ×8 and 4 MHz the target is **32 MHz on average**. The
fractional divider places each output edge on a raw oscillator edge; successive
periods need not be 31.25 ns. The timing and sampling models assume a 50% duty
reference. Bypass does not require oscillator lock.
SPI and supervision always use external `clk`; the PLL cannot stall SPI.
Reset selects reference-clock bypass with `CONFIG=0`. `CONFIG` (address
`0x03`) stores requested PWM enable in bit 0, clock-monitor enable in bit 1,
and clock selection in bits 3:2: `00` bypass, `01` ×2, `10` ×4, `11` ×8.
To select a clock while stopped, write `0x00`, `0x04`, `0x08`, or `0x0C`;
add `0x02` for monitoring. Clock/monitor changes require an already stopped,
settled controller with EN=0, RUNNING=0, no pending transfer and CLOCK_BUSY=0;
keep EN=0 in that write. Clear EN first, preserving clock/monitor fields,
then wait at least four reference cycles before changing them. A combined
stop/reconfigure or reconfigure/start write is not legal. Illegal combined,
running or busy clock/monitor-change writes are ignored. Unchanged clock
and monitor fields are legal in a running CONFIG write and do not reacquire
the PLL.
Wait for CLOCK_BUSY to clear, then check PLL_LOCKED/BYPASS_ACTIVE and PLL_FAULT
before setting EN. PLL oscillator range and lock behavior require
characterization, not just digital STA.
A new `PLL_FORCE_BYPASS` assertion or detected PLL failure stops PWM, cancels
transfers, retains shadows, clears stored EN and selects stored bypass while
preserving monitor enable. Neither recovery nor clearing EN waits for a PWM
edge. After recovery, a fresh EN rising edge works even while
`PLL_FORCE_BYPASS` remains high. Deasserting `PLL_FORCE_BYPASS` never
automatically retries the PLL.
`CMD.CLEAR_ERRORS` clears the sticky fault without retrying acquisition.
The monitor exposes the selected PWM clock when enabled and is low during
reset/recovery. It is diagnostic, not a glitch-free clock output.

A fixed ring oscillator measures complete reference periods in local ticks.
The controller adjusts the measured frame by up to one tick using output phase
feedback. The fractional divider schedules high and low intervals on either
edge of the raw oscillator. Two registered data values feed a clock selector;
the circuit does not switch between ring taps. The relative timing of those
data values and the selector must be checked after routing.

An independent counter measures output edges over eight reference periods.
Lock requires 32 consecutive phase-qualified cycles with the eight-reference
count within one edge of `8 × multiplier`. After lock only, adjacent counts
exactly two edges high and two low (in either order) qualify on the second
window: their 16-reference total is exact. A bad phase invalidates the pair;
a window cannot be reused. Two empty windows declare clock loss, and 16
consecutive unqualified cycles declare loss of lock. Acquisition times out
after 4096 reference cycles.
The host must handle faults and support bypass. A lock indication does not
measure instantaneous pulse width, jitter, or metastability rate. The
[README](../README.md#physical-implementation) records extracted stock-flow
results for the redesigned interface and current pinout. Measured silicon
lock range and jitter are not available.

### Pins

| Pins | Function |
|---|---|
| `clk`, `rst_n`, `ena` | Reference clock, active-low reset, project enable |
| `ui_in[0]` | `PLL_FORCE_BYPASS`, active-high hardware bypass override |
| `ui_in[7:1]` | Unused; ignored |
| `uo_out[0]` | `PWM0`, PWM channel 0 |
| `uo_out[1]` | `PLL_LOCKED`, PLL lock qualified |
| `uo_out[2]` | `PLL_FAULT`, sticky PLL fault |
| `uo_out[3]` | `CLK_MON`, selected PWM clock monitor |
| `uo_out[7:4]` | Unused; always zero |
| `uio[0]` | `SPI_CS_N`, active-low chip-select input |
| `uio[1]` | `SPI_MOSI`, controller data input |
| `uio[2]` | `SPI_MISO`, controller data output |
| `uio[3]` | `SPI_SCLK`, serial clock input |
| `uio[7:4]` | Unused; inputs ignored |

Only `uio_oe[2]` can assert, with CS_N low, `ena=1`, and reset released.
MISO is high-impedance otherwise; the host must not drive `uio[2]`.
Read `COMMIT_PENDING` over SPI in `STATUS[3]`; there is no pending pin.

## How to test

SPI is mode 0, MSB first: one command byte (`bit7=read`, `bits6:0=address`)
followed by 32 data bits. Writes take effect only on CS_N deassertion after
exactly 40 rising SCLK edges; short/overlong writes are discarded. Read data
is captured after the header and sent during the data portion.

Use SCLK at most `f_REF/16` (250 kHz at the 4 MHz reference limit), with each
high/low interval at least eight reference cycles. MOSI changes on falling SCLK edges, with four-cycle
setup/hold around rising edges. CS_N setup, hold after the final falling
edge, and inactive time must each be at least four cycles. Hold SCLK low
outside transactions. Hold CS_N high during reset/disable and for at least
four cycles after release.

The register map and host validity rules are in SPEC.md, Sections 13–14.
`DEVICE_ID` (`0x00`) is `0x50574D38`; there is no capability-discovery register.
The host must know its build's widths. The other implemented registers are
`STATUS` (`0x01`), `CMD` (`0x02`), `CONFIG` (`0x03`), `PERIOD_SHADOW` (`0x04`),
`DITHER_CONFIG_SHADOW` (`0x07`) and `DUTY_SHADOW_0` (`0x10`).
Addresses `0x05`, `0x06`, `0x08` and `0x11–0x17` are unimplemented and read
zero. `CMD` bit 0 is COMMIT and bit 1 is CLEAR_ERRORS; these write-one actions
read zero, and other bits must be zero. COMMIT while stopped does not start
PWM or apply shadows. Only duty address `0x10` is implemented;
`0x11–0x17` ignore writes. Upper unused duty bits are ignored on writes and
read zero. Host software must enforce all other value ranges, reserved bits
and access sequencing.

An EN rising edge and COMMIT use a bundled-data request/acknowledgement
handshake across the two clock domains. Poll `STATUS[3]` and keep all shadows
stable until `COMMIT_PENDING` reads zero; after startup also wait for
`STATUS.RUNNING=1`. CONFIG.EN reads the requested state, whereas
STATUS.RUNNING reports acknowledged PWM operation: EN may already be one
while RUNNING is still zero. Acknowledgement follows application in the PWM
domain; reading pending clear does not timestamp that boundary.

Example startup (addresses and data in hexadecimal):

1. Hold `PLL_FORCE_BYPASS` low for software clock selection. With the
   reference clock running, release reset with `ena=1` and CS_N high;
   wait at least four reference cycles before accessing SPI.
2. Read `00` to identify the device; use the known 12+3 build profile.
3. Write `04=000007CF` for 2,000 ticks per period, `07=00000003`
   for three dither bits, and `10=00001F40` for channel 0 at 50% duty.
4. Write CONFIG `03=00000001` (EN rising edge in reset-default bypass);
   poll STATUS (`01`) until `COMMIT_PENDING` (bit 3) is zero and
   `RUNNING` (bit 0) is one.
5. Write new shadows, then CMD `02=00000001` (COMMIT).
   Poll `STATUS[3]`; do not modify shadows until it reads zero.
6. Write CONFIG `03=00000000` to clear EN, retaining this example's bypass
   and disabled monitor. Wait at least four reference cycles and for
   CLOCK_BUSY=0 before reconfiguring or re-enabling. For another configuration,
   preserve its clock and monitor bits when clearing EN.

At a 4 MHz reference in reset-default bypass, the example produces 2 kHz PWM
with a 250 ns tick. At 32 MHz the 12-bit period register permits a minimum
carrier of 7.8125 kHz. Select a lower multiplier or bypass for slower PWM.

Run `make -C test` after installing `test/requirements.txt` and Icarus Verilog.
See the README physical-implementation section for timing constraints, build
instructions, and oscillator limitations.

For silicon bring-up, start in bypass and verify the SPI ID on the new bus
pins above. With PWM already stopped and settled, request `CONFIG=0x06`,
`0x0A`, or `0x0E` (×2/×4/×8 with monitor on and EN=0).
Capture `clk`, `PLL_LOCKED` (`uo_out[1]`), `PLL_FAULT` (`uo_out[2]`) and
`CLK_MON` (`uo_out[3]`) together. After CLOCK_BUSY clears, check lock,
edge counts over long windows, and the
shortest and longest high, low, rising-to-rising and falling-to-falling
intervals. Counts alone miss a bad individual pulse. Repeat across supply
and temperature, including repeated cold starts, interior reference
frequencies and slow sweeps through divider boundaries. Assert
`PLL_FORCE_BYPASS` (`ui_in[0]`) to recover; deassert it before requesting
PLL operation again. Pad, probe and board delays affect observed duty cycle;
this measurement is not internal sink STA.
Post-silicon optical performance remains uncharacterized.

## External hardware

Provide a reference clock, an SPI host and external LED current drivers.
Do not drive LEDs directly from the PWM pins. Driver response determines the
usable minimum pulse width. Lower the selected-clock frequency if necessary;
each selected-clock cycle is one PWM tick.
