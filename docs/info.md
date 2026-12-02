## How it works

The controller implements one PWM channel. The default physical-build profile
for the 1×1 tile has a 16-bit integer duty and four fractional bits.
A bit-reversed dither phase distributes
fractional extra ticks across periods. Depth zero ignores
the fractional bits; reduced depths use their most significant bits. Gamma
correction belongs on the host.

`PERIOD_TOP + 1` selected PWM-clock cycles form a period in the default 1×1
profile, which omits the optional tick divider. `TICK_DIV_CONFIG` reads zero
and ignores writes; CAPABILITIES bit 18 is zero. PLL ×2/×4/×8 and clock monitoring
remain available. Duty values are fixed-point tick counts, not fractions of
the period. They saturate at the period; a separate full-duty mask forces
continuous high output. Zero duty never emits pulses.

Duty, period, full-duty mask and dither depth are shadowed. START loads all
shadows and starts at counter/dither phase zero. COMMIT applies them together
at the next rollover, preserving dither phase. The first new period uses the
new configuration. STOP cancels pending work, forces outputs low, and retains
shadows; the next START reinitializes all private timebase state.
Reset or `ena=0` clears all configuration.
Hold `rst_n=0` or `ena=0` for at least four full reference-clock periods.
The reference clock must run during reset release; arbitrary runt reset pulses
are outside the timing model.

The integrated experimental ADPLL supports ×2/×4/×8 clock multiplication.
External `clk` must not exceed 4 MHz (250 ns minimum period); ×8 gives a maximum
selected PWM clock of 32 MHz (31.25 ns minimum period).
Timing signoff assumes a 50% reference duty cycle; other waveforms need
waveform-aware timing and phase-window characterization.
SPI and supervision always use external `clk`; the PLL cannot stall SPI.
Reset selects reference-clock bypass. Write CLOCK_CONFIG while stopped:
`0x01` selects bypass, `0x02` requests ×2, `0x04` requests ×4, and `0x06`
requests ×8; add `0x10` to enable the selected-clock monitor.
Wait for CLOCK_BUSY to clear, then check PLL_LOCKED/BYPASS_ACTIVE and PLL_FAULT
before START. PLL oscillator range and lock behavior require characterization,
not just digital STA.
A new FORCE_BYPASS assertion or detected PLL failure stops PWM, cancels
transfers, retains shadows, and restores stored CLOCK_CONFIG to bypass while
preserving monitor enable. Neither recovery nor STOP waits for a PWM edge.
After recovery, START works even while FORCE_BYPASS remains high. Deasserting
FORCE_BYPASS never automatically retries the PLL. CLEAR_ERRORS clears the
sticky fault without retrying acquisition.
The monitor exposes the selected raw clock when enabled and is low during
reset/recovery. It is diagnostic, not a glitch-free clock output.

PLL qualification uses eight-reference-cycle frequency windows with a tolerance
of one DCO edge and 32 consecutive qualified cycles. Phase qualification samples
the PFD pair at the reference falling edge: exactly one asserted output is
unqualified; both asserted is a paired-edge reset overlap, with no tuning
direction. Its nominal window is ±half a reference period, not an exact analog
phase-error bound. Extracted checks bound pair-clear latency below the sampling
half-period. The PFD pair passes through two falling-edge
reference-clock sampling stages before phase decode; qualification therefore
uses the preceding cycle's phase sample. Acquisition times out after 4096
reference cycles. Two empty frequency windows detect clock loss within 27
reference cycles including synchronization; 16 consecutive bad cycles lose lock.
These are algorithm constants, not characterized jitter or lock-range limits.
The self-clearing PFD has asynchronous reset release relative to independent
clocks. Digital pulse-width proofs do not establish its metastability rate or
exclude missed phase-detector events; those require transistor-level and silicon
characterization. The second sampling stage isolates its asynchronous outputs
from the digital controller, but is not an MTBF guarantee.
The present open-loop Liberty delay estimates have no common FF/SS tuning
range. All-corner PLL lock is **not guaranteed**; the host must handle a fault
and continue in reference-clock bypass.

### Pins

| Pins | Function |
|---|---|
| `clk`, `rst_n`, `ena` | Reference clock, active-low reset, project enable |
| `ui_in[0:3]` | SPI SCLK, MOSI, CS_N, FORCE_BYPASS |
| `ui_in[7:4]` | Reserved; tie low |
| `uo_out[0]` | PWM channel 0 |
| `uo_out[1]` | PLL locked |
| `uo_out[2]` | Clock monitor |
| `uo_out[3]` | Configuration transfer pending |
| `uo_out[4]` | Sticky PLL fault |
| `uo_out[7:5]` | Unused; always zero |
| `uio[0]` | MISO; high-impedance when deselected/reset/disabled |
| `uio[7:1]` | Unused inputs |

## How to test

SPI is mode 0, MSB first: one command byte (`bit7=read`, `bits6:0=address`)
followed by 32 data bits. Writes take effect only on CS_N deassertion after
exactly 40 rising SCLK edges; short/overlong writes are discarded. Read data
is captured after the header and sent during the data portion.

Use SCLK at most `f_REF/16` (250 kHz at the 4 MHz reference limit), with each
high/low interval at least eight reference cycles. MOSI changes on falling SCLK edges, with four-cycle
setup/hold around rising edges. CS_N setup, hold after the final falling
edge, and inactive time must each be at least four cycles. Hold CS_N high
during reset/disable and for at least four cycles after release.

The register map and host validity rules are in SPEC.md, Sections 13–14.
`DEVICE_ID` is `0x50574D38`. CAPABILITIES reports one channel, widths,
optional tick division, the integrated PLL and its maximum multiplier exponent.
Only duty address `0x10` is implemented; `0x11–0x17` read zero and ignore writes.
Only full-duty mask bit 0 is implemented; upper bits are ignored and read zero.
Unused outputs `uo_out[7:5]` are zero. Upper unused duty bits are ignored on writes
and read zero. Host software must enforce all other
value ranges, reserved bits and command sequencing.

START and COMMIT use a bundled-data request/acknowledgement handshake across
the two clock domains. Keep all shadows stable until pending clears.
Acknowledgement follows application at the PWM boundary; pending's falling
edge is not an exact timestamp of the boundary.

Example startup (addresses and data in hexadecimal):

1. Release reset with `ena=1`, CS_N high; wait at least four reference cycles.
2. Read `00` and `06` to identify the device and capabilities.
3. Write `04=00001387` for 5,000 ticks per period, `07=00000004`
   for four dither bits, and `10=00009C40` for channel 0 at 50% duty.
4. Write COMMAND `02=00000001` (START); wait for STATUS pending=0, running=1.
5. Write new shadows, then COMMAND `02=00000004` (COMMIT).
   Do not modify shadows until pending clears.
6. COMMAND `02=00000002` stops; wait four reference cycles before
   reconfiguring or restarting. Change clock monitoring only while stopped
   with no pending transfer or clock recovery.

At a 4 MHz reference in reset-default bypass, the example produces 800 Hz PWM
with a 250 ns minimum tick. These are arithmetic settings, not characterised
silicon limits.

Run `make -C test` after installing `test/requirements.txt` and Icarus Verilog.
See the README physical-implementation section for timing constraints, build
instructions, and oscillator limitations.
Post-silicon optical performance remains uncharacterized.

## External hardware

Provide a reference clock, an SPI host and external LED current drivers.
Do not drive LEDs directly from the PWM pins. Driver response determines the
usable minimum pulse width. Lower the selected-clock frequency if necessary;
the default profile has no tick prescaler.
