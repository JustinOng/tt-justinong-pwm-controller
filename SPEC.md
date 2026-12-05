# Single-Channel High-Resolution LED PWM Controller

## Design Specification

**Revision:** 0.6  
**Process:** GlobalFoundries GF180MCU  
**Platform:** Tiny Tapeout  
**Tile allocation:** 1×1  
**Interface:** Digital-only  
**Module name:** `tt_um_justinong_pwm_controller`

## Current implementation profile

The controller implements one PWM channel. The 1×1 profile uses
`PWM_WIDTH=12` and `FRAC_WIDTH=3`, with one PWM tick per selected-clock cycle.
The wider 16+4 profile remains a parameterization, not the tapeout configuration.

The reciprocal PLL targets a continuous **1–4 MHz** reference with a 50% duty
cycle and ×2/×4/×8 multiplication. Maximum **average** selected frequency is
32 MHz; fractional division means 31.25 ns is not an instantaneous minimum.
Reference bypass is limited to 4 MHz. See README for qualification status.

---

# 1. Project objectives

Design a single-channel, SPI-controlled, high-resolution PWM controller optimised for LED brightness control, with particular emphasis on smooth brightness transitions at very low duty cycles.

The controller shall combine conventional high-speed PWM with fractional duty-cycle dithering to achieve brightness resolution beyond the physical resolution of the PWM counter.

An integrated, bypassable, all-digital phase-locked loop (ADPLL) shall allow the PWM subsystem to operate at a higher frequency than the externally supplied reference clock.

The principal design objectives are:

- Smooth LED fades, particularly at low brightness.
- High effective duty-cycle resolution.
- Low visible flicker and temporal brightness variation.
- One configurable PWM output.
- A single shared global PWM counter.
- Double-buffered duty-cycle registers.
- Atomic configuration updates at PWM period boundaries.
- Fractional PWM using evenly distributed temporal dithering.
- SPI-configurable clock multiplication.
- Reliable operation when the PLL is bypassed or non-functional.
- Compatibility with a single GF180 Tiny Tapeout tile.
- No external analog pins or analog components required by the controller.

The design shall prioritise usable optical brightness resolution over nominal numerical resolution.

# 2. Target specifications

| Parameter | Requirement |
|---|---|
| Technology | GF180MCU |
| Tile allocation | 1×1 |
| PWM channels | 1 |
| Physical counter width | 12 bits in the 1×1 PLL profile |
| Fractional duty width | 3 bits in the 1×1 PLL profile |
| Combined duty register | 15 implemented bits, fixed 32-bit SPI transfer |
| PWM frequency | 2–4 kHz application target |
| PWM alignment | Edge-aligned |
| PWM polarity | Active high |
| Duty-cycle range | 0–100% |
| Reference clock input | 1–4 MHz in PLL mode |
| PWM clock frequency | Up to 32 MHz average after PLL |
| PLL multiplier | ×1 bypass, ×2, ×4, ×8 |
| Dithering | Bit-reversed temporal |
| Dithering depth | SPI configurable |
| Minimum pulse width | One selected-clock cycle in the default profile |
| SPI protocol | Mode 0 |
| SPI register width | 32 bits |
| Gamma correction | External host |
| Hardware PLL bypass | Required |
| PLL fault recovery | Required |
| Analog pins | None |

All clock frequency targets are subject to physical implementation, timing closure and oscillator characterisation.

# 3. System architecture

The controller shall consist of the following functional blocks:

```text
                     EXTERNAL CLK
                          |
                 +--------+--------+
                 |                 |
                 |          +------v------+
                 |          |    ADPLL    |
                 |          | x2/x4/x8    |
                 |          +------+------+
                 |                 |
                 +--------+--------+
                          |
                  +-------v-------+
PLL_FORCE_BYPASS->| Clock Manager |
                  +-------+-------+
                          |
                       CLK_PWM
                          |
                  +-------v-------+
                  | Global PWM    |
                  | Counter       |
                  +-------+-------+
                          |
             +------------+------------+
             |                         |
      +------v------+           +------v------+
      | Period End  |           | Global      |
      | Detection   |---------->| Dither      |
      +------+------+           | Counter     |
             |                  +------+------+
             |                         |
             |                  +------v------+
             |                  | Bit Reverse |
             |                  +------+------+
             |                         |
             +------------+------------+
                          |
                  PWM TIMEBASE BUS
                          |
                  +-------v-------+
                  |   Channel 0   |
                  +-------+-------+
                          |
                         PWM0


 SPI SCLK ----+
 SPI MOSI ----+--> SPI Controller
 SPI CS_N ----+          |
 SPI MISO <---+          |
                         v
                  Shadow Registers
                         |
                  Atomic Commit CDC
                         |
                         v
                  Active Registers
                         |
                    PWM Channel 0
```

The reference clock domain shall contain all configuration and supervisory logic.

The PWM clock domain shall contain the shared counter, dithering logic, active configuration registers and PWM output logic.

The SPI controller shall remain operational independently of the PLL.

# 4. Pin assignment

## 4.1 Dedicated Tiny Tapeout signals

| Signal | Function |
|---|---|
| `clk` | External reference clock |
| `rst_n` | Active-low system reset |
| `ena` | Project enable |

## 4.2 Dedicated digital inputs

| Pin | Signal | Description |
|---|---|---|
| `ui_in[0]` | `PLL_FORCE_BYPASS` | Active-high hardware PLL bypass override |
| `ui_in[7:1]` | Unused | Ignored |

## 4.3 Dedicated digital outputs

| Pin | Signal | Description |
|---|---|---|
| `uo_out[0]` | `PWM0` | PWM channel 0 |
| `uo_out[1]` | `PLL_LOCKED` | PLL lock qualified |
| `uo_out[2]` | `PLL_FAULT` | Sticky PLL fault |
| `uo_out[3]` | `CLK_MON` | Selected PWM clock monitor |
| `uo_out[7:4]` | Unused | Always zero |

`COMMIT_PENDING` has no dedicated pin; the host shall read it from SPI `STATUS[3]`.

## 4.4 Bidirectional pins

| Pin | Direction | Signal |
|---|---|---|
| `uio[0]` | Input | `SPI_CS_N`, active-low SPI chip select |
| `uio[1]` | Input | `SPI_MOSI`, controller data input |
| `uio[2]` | Output when enabled | `SPI_MISO`, controller data output |
| `uio[3]` | Input | `SPI_SCLK`, SPI serial clock |
| `uio[7:4]` | Input | Unused; ignored |

Only `uio_oe[2]` may be asserted, and only while `SPI_CS_N=0`, `ena=1`, `rst_n=1` and reference-domain reset has released. At all other times MISO shall be high-impedance. All other `uio_oe` bits shall remain zero.

The PWM clock monitor shall be disabled by default.

When enabled and the clock manager is idle, the monitor shall expose the selected `CLK_PWM` directly, without a monitor divider. It shall be driven low when disabled, during reset or during clock transitions; it is diagnostic only and need not be glitch-free when enabled or disabled. Monitoring is permitted only within the characterised output-pin frequency limit.

The PWM output shall be forced low during reset, when the project is disabled, or during an unsafe clock transition.

Deasserting `ena` shall assert the same reset as `rst_n=0` throughout the design, including SPI, shadow registers, PLL supervision and both clock domains. No state shall be retained. While disabled, MISO shall be high-impedance and other diagnostic outputs shall be low. Reasserting `ena` shall release reset synchronously in each domain; the host shall reconfigure the device and set `CONFIG.EN` from zero to one. The host shall keep `SPI_CS_N` high during reset/disable and for at least four reference-clock cycles after release.

# 5. PWM timebase

## 5.1 Synthesis parameters

The PWM core shall be parameterised using the following constants:

```verilog
parameter PWM_WIDTH  = 12;
parameter FRAC_WIDTH = 3;
```

The integrated experimental PLL is always present and reports maximum multiplier exponent three, supporting ×2/×4/×8.

The combined integer and fractional duty-cycle width shall not exceed the 32-bit SPI register width.

The implementation shall support reduced counter and fractional widths without changing the external SPI protocol.

Legal synthesis parameters shall be `1 <= PWM_WIDTH <= 32`, `0 <= FRAC_WIDTH <= 8`, and `PWM_WIDTH + FRAC_WIDTH <= 32`. Physical fit and timing closure shall be verified for the selected widths. Production acceptance requires the minimum widths in Section 23.

With `FRAC_WIDTH=0`, the dither counter and fractional logic shall be omitted and only depth zero shall be used. The period reset value shall be `min(255, 2^PWM_WIDTH - 1)`. The single channel has one shadow and one active duty register.

## 5.2 Global counter

A single unsigned global PWM counter shall be shared by all implemented channels.

```verilog
reg [PWM_WIDTH-1:0] pwm_counter;
```

The counter shall increment on each PWM tick.

The counter shall reset to zero after reaching the active period terminal value.

```text
0, 1, 2, ... PERIOD_TOP, 0, 1, 2, ...
```

Define:

\[
P = PERIOD\_TOP + 1
\]

The PWM period therefore consists of \(P\) ticks.

The PWM frequency is:

\[
f_{PWM} = \frac{f_{CLK\_PWM}}{P}
\]

Each selected-clock cycle is one PWM tick; no programmable tick divider is implemented.

The global counter shall be the only full-width incrementing counter in the PWM subsystem.

## 5.3 Programmable period

The global PWM period shall be double-buffered.

```verilog
reg [PWM_WIDTH-1:0] period_shadow;
reg [PWM_WIDTH-1:0] period_active;
```

The active period shall only change at a global counter rollover or when starting PWM generation from the stopped state.

All implemented channels shall share the same PWM frequency.

# 6. Channel architecture

## 6.1 Channel registers

Each channel shall contain an active and shadow duty-cycle register.

```verilog
reg [PWM_WIDTH+FRAC_WIDTH-1:0] duty_shadow;

reg [PWM_WIDTH+FRAC_WIDTH-1:0] duty_active;
```

The shadow register shall contain the next requested brightness value.

The active register shall contain the brightness value currently being generated.

SPI transactions shall modify the shadow registers only.

All active registers shall be copied from the shadow registers simultaneously when `CONFIG.EN` rises to start PWM, or at the next global counter rollover following a `COMMIT` request while running.

Independent incrementing counters for each channel shall not be implemented.

## 6.2 Fixed-point duty-cycle format

The duty-cycle registers shall use an unsigned fixed-point representation.

For the 12+3 physical-build configuration:

```text
 31             15 14                    3 2          0
+-----------------+-----------------------+------------+
| Reserved        | Integer pulse width   | Fractional |
| 17 bits         | 12 bits               | 3 bits     |
+-----------------+-----------------------+------------+
```

The register value represents a pulse width in PWM ticks.

\[
D = I + \frac{F}{2^B}
\]

Where:

- \(I\) is the integer duty count.
- \(F\) is the fractional duty count.
- \(B\) is the implemented fractional width.

For three fractional bits, the smallest programmable increment is \(1/8\) of a PWM tick, averaged over multiple PWM periods.

| Register value | Requested average pulse width |
|---|---:|
| `0x00000000` | 0 ticks |
| `0x00000001` | 0.125 ticks |
| `0x00000002` | 0.25 ticks |
| `0x00000004` | 0.5 ticks |
| `0x00000008` | 1 tick |
| `0x0000000C` | 1.5 ticks |
| `0x00000010` | 2 ticks |
| `0x00000012` | 2.25 ticks |
| `0x00000080` | 16 ticks |

The all-ones value across the implemented `PWM_WIDTH + FRAC_WIDTH` bits is reserved as the full-on sentinel rather than interpreted as a fixed-point pulse width. In the 12+3 profile it is `0x00007FFF`; see Section 8.4.

The fixed-point representation shall remain unchanged when dithering is disabled or reduced.

Unused upper bits shall read as zero and shall be ignored on writes.

# 7. Fractional PWM dithering

## 7.1 Purpose

Fractional PWM shall increase the average brightness resolution without requiring a proportional increase in PWM clock frequency or physical counter width.

For each PWM period, the generated pulse width shall be either:

\[
I
\]

or:

\[
I+1
\]

The ratio of the two pulse widths shall be determined by the fractional duty value.

For example, a requested duty count of 2.25 ticks shall produce a sequence equivalent to:

```text
2, 2, 2, 3, 2, 2, 2, 3, ...
```

The average pulse width shall be 2.25 ticks.

Fractional PWM shall also support average pulse widths below one physical PWM tick by selectively omitting pulses.

## 7.2 Shared global dither counter

A single global dither counter shall be shared by all implemented channels.

```verilog
reg [FRAC_WIDTH-1:0] dither_counter;
```

The dither counter shall increment once per global PWM period.

It shall not increment on every PWM clock cycle.

For four fractional bits, the counter shall repeat every 16 PWM periods.

Bit reversal shall be implemented using wiring rather than a fractional accumulator.

## 7.3 Bit-reversed temporal distribution

The dither threshold shall be generated by reversing the active bits of the global dither counter.

For four fractional bits:

```verilog
assign dither_threshold = {
    dither_counter[0],
    dither_counter[1],
    dither_counter[2],
    dither_counter[3]
};
```

The resulting threshold sequence shall be:

```text
0, 8, 4, 12, 2, 10, 6, 14,
1, 9, 5, 13, 3, 11, 7, 15
```

For channel `i`:

```verilog
extra_tick[i] = fractional_duty[i] > dither_threshold;
```

The effective pulse width shall be:

\[
D_{effective,i} =
I_i + extra\_tick_i
\]

Bit reversal shall be implemented using wiring rather than arithmetic logic.

The purpose of bit reversal is to distribute extra pulses across time rather than clustering them into consecutive periods.

## 7.4 Low-brightness pulse distribution

For the four-bit dither configuration, the following pulse patterns shall be generated over one complete dither sequence, starting at phase zero.

```text
Requested
pulse width      Successive PWM periods

0/16 ticks       0000000000000000
1/16 ticks       1000000000000000
2/16 ticks       1000000010000000
4/16 ticks       1000100010001000
8/16 ticks       1010101010101010
12/16 ticks      1110111011101110
16/16 ticks      1111111111111111
```

A `1` represents one physical PWM tick of high output.

A `0` represents an entirely omitted pulse.

For constant duty-cycle settings other than the all-ones full-on sentinel, the average pulse width over one complete dither sequence shall exactly match the quantised requested fixed-point duty value, except where saturated at full duty.

## 7.5 Configurable dithering depth

The number of enabled fractional bits shall be configurable through SPI.

| Depth | Fractional subdivisions | Dither sequence |
|---:|---:|---:|
| 0 | 1 | Disabled |
| 1 | 2 | 2 periods |
| 2 | 4 | 4 periods |
| 3 | 8 | 8 periods |
| 4 | 16 | 16 periods |
| 5 | 32 | Optional |
| 6 | 64 | Optional |
| 7 | 128 | Optional |
| 8 | 256 | Optional |

When fewer fractional bits are enabled than are physically implemented, the most significant fractional bits shall be used.

For example, reducing a four-bit implementation to two enabled fractional bits shall quantise the fractional portion to:

```text
0.00
0.25
0.50
0.75
```

Unused fractional bits shall be truncated.

For an enabled depth of \(d\), the dither threshold shall be generated by reversing the lowest \(d\) bits of the shared dither counter.

A depth of zero shall disable all fractional extensions.

## 7.6 Dither phase continuity

The global dither counter shall not be reset when new duty-cycle values are committed.

Maintaining dither phase continuity is important during brightness fades and animations.

Resetting the dither phase whenever brightness changes could bias the average brightness or introduce unwanted repeated pulses.

The dither counter shall reset upon:

- System reset or project disable.
- A falling or rising edge of `CONFIG.EN`.
- Any clock-source transition or clock fault recovery.

When the dithering depth changes, the new configuration shall take effect on the next enable rising edge or committed PWM boundary.

## 7.7 Optional channel phase offsets

Channel phase offsets shall not be implemented.

# 8. PWM output generation

## 8.1 Logical operation

During each PWM period, channel `i` shall generate:

\[
PWM_i(C) =
\begin{cases}
1 & C < D_{effective,i}\\
0 & C \geq D_{effective,i}
\end{cases}
\]

Where \(C\) is the global PWM counter.

The effective duty value shall remain constant throughout the current PWM period.

## 8.2 Registered outputs

All PWM outputs shall be registered.

Direct combinational magnitude comparisons shall not be connected to external PWM pins because transient counter-bit changes could produce unwanted glitches.

The implementation should use an equality comparator and a small per-channel state machine where this produces a smaller implementation than a magnitude comparator.

At each PWM boundary:

- Determine the fractional extension for the upcoming period.
- Set the output high if the upcoming pulse width is nonzero.
- Clear the output at the specified integer duty threshold, delayed by one tick when the fractional extension is selected.
- Keep the output low for the remainder of the period.

The implementation shall explicitly handle an integer duty of zero with an asserted fractional extension, producing exactly one high PWM tick.

The comparator implementation shall avoid full-width per-channel incrementers where possible.

A widened arithmetic representation or equivalent saturation logic shall prevent overflow when adding a fractional extension to the maximum integer duty count.

## 8.3 Duty-cycle saturation

The effective pulse width shall be saturated to the active PWM period.

\[
D_{pulse} = \min(P, I+extra\_tick)
\]

Duty values exceeding the programmed period shall produce continuously high output.

Counter overflow shall never cause a full-duty request to become a zero-duty request.

## 8.4 Zero and full brightness

A duty register of zero shall produce continuously low output.

Zero brightness shall not generate periodic leakage pulses or residual dither pulses.

The all-ones implemented duty value, `(1 << (PWM_WIDTH + FRAC_WIDTH)) - 1`, shall request continuously high output while PWM is running. It shall be recognized before dither truncation and shall work independently of dither depth, including depth zero and `FRAC_WIDTH=0`. Upper unused SPI bits shall remain ignored; only implemented duty bits determine the sentinel.

No separate full-duty register or override mask shall be implemented.

Adjacent full-duty PWM periods shall not contain low-going glitches at rollover.

# 9. Atomic configuration updates

The controller shall support simultaneous updates across all implemented channels.

The following configuration shall be double-buffered:

- One duty-cycle value per implemented channel.
- Global PWM period.
- Dithering depth.

The SPI master shall write the desired values into the shadow register bank before a rising edge of `CONFIG.EN` or a `COMMIT` action. Shadow writes alone shall not change active configuration.

For a running update, the sequence shall be:

1. Host writes shadow configuration.
2. Host writes `CMD.COMMIT=1`.
3. Host stops writing shadow registers until the transfer completes.
4. Commit request crosses into the PWM clock domain.
5. PWM subsystem waits for the next global counter rollover.
6. All active registers are updated simultaneously.
7. PWM output logic uses the new configuration for the upcoming period.
8. Commit acknowledgement crosses back into the reference clock domain.
9. `COMMIT_PENDING` clears. After observing this in SPI `STATUS[3]`, the host may write the shadow registers again.

The previous PWM period shall complete using its original configuration.

The implementation shall ensure that the first PWM period following a commit uses the new duty values, rather than introducing a one-period delay due to registered signal assignment ordering.

The dither phase shall continue uninterrupted for `COMMIT`.

Only one transfer shall be outstanding. A rising edge of `CONFIG.EN` shall reuse this bundled-data request/acknowledgement mechanism, loading all shadow configuration while stopped rather than waiting for rollover, and starting at counter and dither phase zero. No second snapshot bank, transfer queue or hardware shadow-write lock is required; the host sequencing requirements in Section 14 shall keep the source data stable.

# 10. Flicker and effective brightness resolution

## 10.1 Lowest pulse repetition frequency

Increasing fractional resolution reduces the pulse repetition frequency at the lowest nonzero brightness.

For an enabled fractional depth of \(d\):

\[
f_{MIN\_PULSE} = \frac{f_{PWM}}{2^d}
\]

The following table illustrates this relationship.

| Dither bits | At 1 kHz PWM | At 2 kHz PWM | At 4 kHz PWM | At 8 kHz PWM |
|---:|---:|---:|---:|---:|
| 0 | 1000 Hz | 2000 Hz | 4000 Hz | 8000 Hz |
| 1 | 500 Hz | 1000 Hz | 2000 Hz | 4000 Hz |
| 2 | 250 Hz | 500 Hz | 1000 Hz | 2000 Hz |
| 3 | 125 Hz | 250 Hz | 500 Hz | 1000 Hz |
| 4 | 62.5 Hz | 125 Hz | 250 Hz | 500 Hz |
| 5 | 31.25 Hz | 62.5 Hz | 125 Hz | 250 Hz |
| 6 | 15.63 Hz | 31.25 Hz | 62.5 Hz | 125 Hz |
| 8 | 3.91 Hz | 7.81 Hz | 15.63 Hz | 31.25 Hz |

The recommended initial operating point shall be:

```text
PWM frequency:      4 kHz
Fractional depth:  4 bits
Minimum pulse rate: 250 Hz
```

For applications sensitive to motion artefacts, the host should configure a higher minimum pulse repetition frequency.

A target of 250 Hz is an initial engineering target, not a guarantee of imperceptible flicker.

## 10.2 Effective resolution

The number of averaged brightness intervals shall be:

\[
N = P \times 2^d
\]

The effective time-averaged duty-cycle resolution is:

\[
R_{effective} = \log_2(P) + d
\]

The actual effective resolution depends on the configured PWM frequency, counter clock and dithering depth.

For a 4 kHz PWM frequency with four fractional bits in a wider 16+4 parameterization:

| PWM clock | Ticks per period | Averaged intervals | Effective resolution |
|---:|---:|---:|---:|
| 4 MHz | 1,000 | 16,000 | 13.97 bits |
| 8 MHz | 2,000 | 32,000 | 14.97 bits |
| 16 MHz | 4,000 | 64,000 | 15.97 bits |
| 32 MHz | 8,000 | 128,000 | 16.97 bits |

These values describe electrical time-averaged resolution and do not guarantee equivalent optical resolution.

# 11. Minimum pulse width control

## 11.1 Purpose

External LED drivers and switching transistors may be unable to respond linearly to extremely short PWM pulses.

For example, a 32 MHz average PWM clock has a nominal minimum pulse width of 31.25 ns; actual PLL-generated tick widths vary with fractional division.

An external driver requiring a minimum pulse width of 200 ns would not necessarily reproduce a 31.25 ns pulse accurately.

## 11.2 Selected-clock pulse width

Each selected-clock cycle shall advance one PWM tick. No programmable tick divider shall be implemented.

All nonzero PWM pulses generated during normal operation shall be at least one PWM tick in duration. Fractional dithering shall distribute these minimum-width pulses over successive PWM periods.

Loading startup configuration on a rising edge of `CONFIG.EN` shall establish counter zero and the initial output at the start of the first period. The next PWM tick shall occur one complete selected-clock cycle later, preventing a shortened first pulse. Clearing `CONFIG.EN`, reset and fault isolation may intentionally truncate a pulse.

## 11.3 External LED circuitry

The controller shall provide digital PWM control signals only.

External circuitry shall provide LED current regulation and switching.

The achievable optical dimming performance shall depend on:

- LED driver switching speed.
- Minimum usable pulse width.
- Current regulation settling time.
- LED optical response.
- External transistor switching characteristics.

The host shall select a reference frequency and clock multiplier that produce reliable and approximately linear optical output.

# 12. PLL and clock generation

## 12.1 Clock multiplication

The controller shall include an integrated, bypassable, all-digital PLL.

The PLL shall produce:

\[
f_{PLL} = 2^K f_{REF}
\]

Where \(K\) is configured through SPI.

| Exponent | Multiplier | Requirement |
|---:|---:|---|
| 0 | ×1 | Reference clock bypass |
| 1 | ×2 | Required design target |
| 2 | ×4 | Required design target |
| 3 | ×8 | Required design target |

All four two-bit clock selections are implemented.

The PLL shall not require external analog signals.

The raw oscillator, measurement range, divider pulse widths, and digital
timing must all support the operating envelope. A frequency lock indication
alone does not satisfy this requirement.

## 12.2 PLL architecture

A fixed ring supplies the timebase. The digital loop observes reference edges
through a synchronizer, measures the interval between complete reference
cycles, and measures the phase of the **output** relative to the sampled
reference. The host changes the multiplier only while PWM is already stopped and clock acquisition or recovery is idle.

## 12.3 Oscillator and fractional divider

Explicit GF180 cells implement the enable gate, delay and inversions.
The ring shall shut down in bypass; feedback geometry and route loading
shall be included in characterization. No live tap switching is required.
The divider distributes each programmed interval across `2 × multiplier`
output transitions. Registered high/low data shall be stable before selection;
the output clock tree shall not be driven by an unregistered divider decode.

## 12.4 Tracking and PWM clock quality

The loop adjusts the measured reference interval by up to one raw tick
using output phase feedback. Out-of-range measurements do not overwrite
the last valid divider program. Acquisition starts only after measuring a
complete reference period.

For target output period `P = 1 / (f_REF × multiplier)`, the stationary
locked PWM clock acceptance screen is:

- Each high and low interval in `[P/4, 3P/4]`.
- Each rising-to-rising interval in `[P/2, 3P/2]`.
- Cumulative rising-edge count excursion no greater than one reference
  period's worth of output edges, without accumulating frequency error.
- No missing or runt pulses; report observed jitter and acquisition time.

Test asynchronous initial phases, integer and half-integer raw/reference
ratios, and slow frequency drift. Characterize the routed oscillator at PVT
and verify that the digital circuitry can operate at its fastest modeled
rate. These criteria are not a precision-jitter or optical specification.

After observing a valid in-window phase, the ×8 divider uses the preceding
raw timestamp interval to qualify a correction adjacent to an aligned
eight-tick word. If `T mod 8 = 1` and `Tprev mod 8` is 5, 6, or 7, use
`T−1`; if `T mod 8 = 7` and `Tprev mod 8` is 1, 2, or 3, use `T+1`.
The aligned word itself stays neutral. The ×2 and ×4 correction rules and
lock/fault discriminator are unchanged. This is a pulse-quality guard, not
a relaxation of the phase lock criterion.

For stationary locked operation, a one-raw-tick synchronized timestamp
delay is bounded at the endpoints of an adjacent pair; it is not charged
twice to `Tprev + T`, because the shared timestamp cancels. The consecutive
interval proof does not qualify startup or abrupt in-range reference changes.
Stationary tapeout qualification requires a guard reserve of at least 0.25 ns
at every exposed PWM sink, in addition to the width limits above.

## 12.5 PLL lock detection

PLL lock shall require:

- Detected oscillator activity.
- Agreement between divided feedback frequency and reference frequency.
- Phase error within the characterised lock window.
- Stable operation over multiple reference cycles.

Lock shall require 32 consecutive qualified reference cycles. Acquisition shall time out after 4096 reference cycles without lock, counted from oscillator enable. The same qualification counter may be reused during acquisition and lock monitoring; no SPI-programmable qualification registers are required.

The phase-error window, frequency-agreement tolerance, feedback-inactivity timeout and consecutive-bad-cycle threshold for loss of lock shall be fixed build-time constants. The implementation shall document their exact values, units and measurement method with its characterised operating range before acceptance; there are no host-selectable values. Any unqualified cycle shall restart lock qualification. While locked, feedback inactivity or the specified consecutive-bad-cycle threshold shall declare a fault. The activity monitor may reuse divided-feedback observations rather than a separate full-rate counter.

The lock detector and timeout shall operate independently of the PWM clock.

An acquisition timeout, feedback clock loss or sustained frequency disagreement shall cause the PLL to be declared faulty.

The absolute permitted operating frequency shall be characterised before tapeout and documented as a restriction on valid reference-clock and multiplier combinations.

## 12.6 Hardware bypass

The `PLL_FORCE_BYPASS` input shall override all SPI clock configuration.

When asserted, the clock manager shall disconnect the PLL and select the external reference clock using a safe switching sequence.

Assertion shall forcibly stop PWM even when it is running or a transfer/acquisition is pending. It shall use the PWM reset and transfer-cancellation procedure in Section 14.3, preserve the shadow configuration, clear `CONFIG.EN`, assert `CLOCK_BUSY` during recovery and leave PWM stopped afterward. Hardware bypass alone shall not set `PLL_FAULT`; an independently detected PLL failure shall. The host shall wait for `CLOCK_BUSY=0` before setting `CONFIG.EN` again.

The PLL shall be disabled after it has been isolated.

Hardware bypass shall operate even if:

- The PLL does not oscillate.
- The oscillator stops high.
- The oscillator stops low.
- The PLL fails to lock.
- The PWM clock domain is non-functional.

PLL bypass shall be active following system reset.

Deasserting hardware bypass shall not automatically reconnect the PLL.

The host shall explicitly request PLL operation through SPI.

Hardware bypass and PLL failure shall clear stored `CONFIG.EN` and set `CONFIG.CLK_SEL` to zero (reference bypass), preserving `CONFIG.CLK_MONITOR_EN`. Readback shall report this stored configuration; `BYPASS_ACTIVE` shall report actual source selection. No separate remembered PLL request shall be retained. While `PLL_FORCE_BYPASS` is asserted, the host shall request only bypass. After deassertion, a fresh legal `CONFIG` write selecting a multiplier is required to acquire the PLL again.

## 12.7 Software bypass and recovery

The PLL shall be bypassed under the following conditions:

- System reset.
- Software bypass request.
- Hardware bypass request.
- Multiplier ×1.
- Acquisition timeout.
- Loss of lock.

Upon PLL failure:

1. All PWM outputs shall be forced low.
2. PWM-domain reset shall be asserted.
3. Any outstanding configuration commit shall be cancelled.
4. The PLL shall be isolated.
5. The external reference clock shall be selected.
6. The PWM-domain reset shall remain asserted until the next legal rising edge of `CONFIG.EN`, which shall release it synchronously to the selected reference clock.
7. A sticky PLL fault flag shall be asserted.
8. The host shall be permitted to restart PWM generation in bypass mode.

Recovery shall not require a clock edge or acknowledgement from the failed PLL.

## 12.8 Clock switching

Clock-source transitions shall only occur while PWM generation is stopped, including a forced stop due to hardware bypass or a fault. Every transition shall preserve shadow configuration, reset the PWM domain and transfer handshake, and leave PWM stopped until a new rising edge of `CONFIG.EN`.

The switching mechanism shall tolerate a failed clock held at either logic level.

A conventional glitch-free clock multiplexer requiring both clock sources to continue oscillating shall not be sufficient on its own.

PWM-domain state shall remain reset and the outputs isolated during potentially unsafe clock transitions.

The PLL shall not be directly connected to the SPI controller or supervisory reference-clock logic.

# 13. SPI interface

## 13.1 Protocol

The SPI interface shall support:

```text
SPI mode:        0
CPOL:            0
CPHA:            0
Bit order:       MSB first
Chip select:     Active low
Register width:  32 bits
Transaction:     40 bits
```

MOSI shall be sampled on rising SCLK edges.

MISO shall be updated following falling SCLK edges.

SPI inputs shall initially be oversampled using the external reference clock.

The conservative SPI operating limit shall be:

\[
f_{SPI} \leq \frac{f_{REF}}{16}
\]

SCLK high and low times shall each be at least eight reference-clock periods. MOSI shall change only on falling SCLK edges, except that the first command bit may be established while SCLK is low before the first rising edge. MOSI setup and hold relative to every rising SCLK edge shall each be at least four reference-clock periods. These are external-pin timing requirements, not delays measured after synchronisation.

Chip-select setup before the first rising SCLK edge, hold after the final falling SCLK edge, and the high inter-transaction idle time shall each be at least four reference-clock periods. SCLK shall remain low outside a transaction. MISO response following a falling edge shall settle within four reference-clock periods; the master shall sample it on the next rising edge.

## 13.2 Transaction format

```text
 Bit 39      Bits 38:32         Bits 31:0
+-------+-----------------+------------------+
| R/W   | Register Addr   | Register Data    |
| 1 bit | 7 bits          | 32 bits          |
+-------+-----------------+------------------+
```

`R/W = 0` shall indicate a write.

`R/W = 1` shall indicate a read.

A valid write shall take effect following reception of exactly 40 bits and chip-select deassertion.

Incomplete or overlong write transactions shall be discarded.

Read data shall be captured after decoding the command header and returned during the 32-bit data portion.

# 14. SPI register map

| Address | Register | Access | Reset value |
|---|---|---|---|
| `0x00` | `DEVICE_ID` | RO | `0x50574D38` |
| `0x01` | `STATUS` | RO | Dynamic |
| `0x02` | `CMD` | WO | Reads zero |
| `0x03` | `CONFIG` | RW | `0x00000000` |
| `0x04` | `PERIOD_SHADOW` | RW | `min(255, 2^PWM_WIDTH - 1)` |
| `0x05–0x06` | Reserved | — | Zero |
| `0x07` | `DITHER_CONFIG_SHADOW` | RW | `0x00000000` |
| `0x08–0x0F` | Reserved | — | Zero |
| `0x10` | `DUTY_SHADOW_0` | RW | Zero |
| `0x11–0x17` | Reserved | — | Zero |

Only duty address `0x10` is implemented. Addresses `0x11–0x17` read zero and ignore writes. The host shall know the fabricated widths from its build profile; there is no capability-discovery register. `DEVICE_ID` remains `0x50574D38`.

Undefined register addresses shall read as zero.

## 14.0 Host validity contract

To minimise area, the host shall enforce all value ranges, reserved-bit values and state-dependent write/action preconditions in this specification. Unless an explicit behavior is defined otherwise, violating these requirements shall have unspecified functional results: hardware need not reject, clamp, queue, report an error or preserve configuration. No range validators, action-conflict decoder or shadow-write locks are required. Reset, project-disable output isolation, hardware bypass and detected PLL-fault recovery shall remain effective regardless of invalid host accesses.

The host shall not write undefined or read-only addresses. Such writes need not be detected. Undefined addresses and `CMD` shall read zero. Reserved read bits shall be zero. Unused upper duty-register bits retain the explicit ignore-on-write behavior of Section 6.2; other reserved write bits shall be zero, including period bits above `PWM_WIDTH`.

`CONFIG_ERROR` shall be reserved for optional diagnostics and may be tied low. No invalid host access is required to set it. Hardware shall not depend on host error polling for safety.

## 14.1 `STATUS`

Address: `0x01`

| Bit | Name | Description |
|---:|---|---|
| 0 | `RUNNING` | PWM startup acknowledged; actual running status, not requested enable |
| 1 | `PLL_LOCKED` | PLL lock qualified |
| 2 | `BYPASS_ACTIVE` | Reference clock selected |
| 3 | `COMMIT_PENDING` | Enable-start or COMMIT transfer awaiting acknowledgement |
| 4 | `PLL_FAULT` | Sticky PLL failure flag |
| 5 | `CONFIG_ERROR` | Optional sticky diagnostic; may read zero |
| 6 | `CLOCK_BUSY` | Clock transition or acquisition |
| 7 | `FORCE_BYPASS` | Hardware bypass status from `PLL_FORCE_BYPASS` |
| 31:8 | Reserved | Read as zero |

## 14.2 `CMD`

Address: `0x02`

| Bit | Name | Description |
|---:|---|---|
| 0 | `COMMIT` | Apply shadow configuration at rollover while running |
| 1 | `CLEAR_ERRORS` | Clear sticky error flags |
| 31:2 | Reserved | Write zero |

These are write-one actions, not stored state; reads shall return zero. The host shall assert exactly one action bit per transaction, or write zero for no action, and shall write reserved bits as zero. No action queue is required.

Before `COMMIT`, the host shall observe `CONFIG.EN=1`, `RUNNING=1`, `COMMIT_PENDING=0` and `CLOCK_BUSY=0`. A `COMMIT` while stopped shall not start PWM or apply shadows. Other unsupported action/state combinations have the unspecified results defined in Section 14.0. A legal `COMMIT` shall preserve dither phase and apply the full shadow bank at the next PWM rollover.

`CLEAR_ERRORS` shall clear sticky diagnostics only, without retrying the PLL or changing configuration. A fault detected in the same reference cycle shall win over clearing its flag.

## 14.3 `CONFIG`

Address: `0x03`

| Bits | Name | Description |
|---|---|---|
| 0 | `EN` | Requested PWM enable; rising edge starts, falling edge stops |
| 1 | `CLK_MONITOR_EN` | Enable selected-clock monitor output |
| 3:2 | `CLK_SEL` | `00`: reference bypass; `01`: PLL ×2; `10`: PLL ×4; `11`: PLL ×8 |
| 31:4 | Reserved | Write zero |

Reset value is zero: PWM disabled, monitor disabled and reference bypass selected.

| Value | Configuration |
|---|---|
| `0x00` | Stopped, reference bypass |
| `0x01` | Enable PWM in reference bypass |
| `0x04` | Stopped, PLL ×2 requested |
| `0x08` | Stopped, PLL ×4 requested |
| `0x0C` | Stopped, PLL ×8 requested |
| `0x0E` | Stopped, PLL ×8 with clock monitor |
| `0x0F` | Enable PWM at PLL ×8 with clock monitor |

`EN` shall read back the stored requested state, not `STATUS.RUNNING`. Before setting `EN` from zero to one, the host shall observe `RUNNING=0`, `COMMIT_PENDING=0` and `CLOCK_BUSY=0` and respect the stop settling interval below. Clock-selection and monitor fields shall be unchanged in that write.

An accepted rising edge shall set `COMMIT_PENDING` in the reference domain, release the stopped-state PWM reset through its reset synchronizer, and transfer all shadow configuration using the same handshake as `COMMIT`. The first period shall use counter zero, dither phase zero and the new configuration. On the returned acknowledgement, the reference domain shall clear `COMMIT_PENDING` and set `RUNNING`. Outputs may begin before the host observes `RUNNING=1`; during startup `EN=1` can coexist with `RUNNING=0`.

Rewriting `EN=1` when already one shall not restart PWM, reset phase or apply shadows. Rewriting `EN=0` when already zero shall not create another stop edge.

Clearing `EN` from one to zero shall be permitted while running or during startup, including a pending transfer. It shall force outputs low, clear reference-domain `RUNNING` and `COMMIT_PENDING`, and assert a held PWM-domain reset without waiting for a PWM-clock edge. It shall reset both sides of the configuration handshake, including request/acknowledgement synchronizers, and preserve all shadow configuration. The PWM domain shall remain reset until a subsequent legal enable rising edge; its active bank need not be preserved. A commit already applied before stopping need not be rolled back: outputs are isolated and the next enable rising edge reloads shadows. No stale transfer may survive into the next start.

The host shall allow at least four reference-clock cycles after the falling edge takes effect and wait for `CLOCK_BUSY=0` before configuration writes or re-enabling. Clearing `EN` shall not cancel PLL acquisition or change clock selection. Fault recovery and hardware bypass shall use the same held-reset cancellation mechanism, additionally performing their clock transition and clearing stored `EN`.

Changing either `CLK_SEL` or `CLK_MONITOR_EN` shall require that the device was already stopped before the write: stored `EN=0`, `RUNNING=0`, `COMMIT_PENDING=0`, `CLOCK_BUSY=0`, and the stop settling interval complete. The write shall keep `EN=0`. Combining a falling enable edge with a clock/monitor change is not legal; use a separate write after settling. Combining a clock/monitor change with an enable rising edge is likewise not legal. Illegal combined, running or busy clock/monitor-change writes shall be ignored rather than partly applying their enable or clock fields.

Writing unchanged clock and monitor fields shall be legal while running, including a normal enable-clear write; it shall not start acquisition or a clock transition. A write also leaving `EN` unchanged shall not initiate a transfer, even if another transfer is pending.

A legal clock/monitor change shall assert `CLOCK_BUSY` and perform a clock transition, including PLL reacquisition when PLL operation is selected. It shall clear only after qualified source selection or completed fault recovery to bypass. The host shall inspect `BYPASS_ACTIVE` and `PLL_FAULT` to distinguish those outcomes. PLL lock shall read zero in bypass. All legal clock/monitor changes shall leave PWM stopped. While `PLL_FORCE_BYPASS=1`, the host shall select bypass only.

From issuing an enable rising edge or `COMMIT` until observing `COMMIT_PENDING=0`, the host shall not write shadows or issue another transfer. Unless startup is cancelled, it shall also wait for `RUNNING=1` before writing shadows again. Shadow writes shall require `CLOCK_BUSY=0` and shall respect the stop settling interval. Shadow reads, status/configuration reads, `CLEAR_ERRORS` and clearing `EN` remain permitted; no hardware shadow-write interlock is required.

Reset/project disable shall have priority over all other actions; detected PLL faults and a new hardware bypass assertion shall have priority over host accesses, and a falling `EN` edge shall have priority over simultaneous transfer completion. A continuously asserted `PLL_FORCE_BYPASS` shall still permit an enable rising edge and PWM operation on the reference clock after recovery.

## 14.4 `PERIOD_SHADOW`

Address: `0x04`

Defines the next active global counter terminal value.

\[
P = PERIOD\_SHADOW + 1
\]

All values representable by the implemented counter width shall be supported. The value shall take effect on an enable rising edge or a running `COMMIT`.

## 14.5 `DITHER_CONFIG_SHADOW`

Address: `0x07`

| Bits | Name | Description |
|---|---|---|
| 3:0 | `DITHER_DEPTH` | Number of enabled fractional bits |
| 31:4 | Reserved | Write zero |

A dither depth of zero shall disable fractional PWM. The host shall request a depth in `0..FRAC_WIDTH`. Unsupported settings have the unspecified results defined in Section 14.0.

Dither configuration shall take effect on an enable rising edge or a running `COMMIT`.

## 14.6 Duty-cycle register

Address: `0x10`

Only address `0x10` is implemented. Addresses `0x11–0x17` read zero and ignore writes.

The duty register shall use the fixed-point representation defined in Section 6, except for the full-on sentinel in Section 8.4.

For the 12+3 physical-build profile:

```text
Bits 14:3 = Integer duty count
Bits  2:0 = Fractional duty count
Bits 31:15 = Reserved; ignored on writes, read zero
```

`0x00007FFF` shall request continuously high output independently of dither depth. For another build, the host shall use all ones across that build's implemented duty width. The shadow value shall take effect on an enable rising edge or a running `COMMIT`.

# 15. Clock-domain crossing

## 15.1 Reference clock domain

The reference clock domain shall contain:

- SPI interface.
- Shadow registers.
- PLL supervisory logic.
- Clock manager.
- Commit request logic.
- Configuration and error status.

## 15.2 PWM clock domain

The PWM clock domain shall contain:

- Global PWM counter.
- Global dither counter.
- Active register bank.
- Fractional comparison logic.
- PWM output registers.
- Commit acknowledgement logic.

## 15.3 Configuration transfer

A bundled-data clock-domain crossing mechanism shall be used.

The host shall keep the shadow registers stable from an enable rising edge or `COMMIT` until the acknowledgement has returned, unless clearing `EN`, hardware bypass or a fault cancels the transfer. Hardware need not enforce this prohibition.

The commit request and acknowledgement shall cross their respective clock domains through synchronizers.

Individual synchronizers shall not be required for every bit of the configuration register bank.

Timing constraints shall ensure that the bundled data has settled before the active register bank samples it.

Both sides of the handshake, including their synchronizers, shall share the held-reset cancellation procedure in Section 14.3 for an enable falling edge, clock transitions and fault recovery. Cancellation shall not require an acknowledgement from a failed clock. Shadow data shall not be sampled again until a subsequent legal enable rising edge.

A failed PLL shall not cause the SPI interface or host configuration sequence to remain permanently blocked.

# 16. Host-side brightness conversion

## 16.1 Gamma correction

Gamma correction shall be performed by the external host.

The PWM controller shall accept linear fixed-point pulse-width values.

This allows the host to implement:

- Gamma correction.
- LED-specific brightness calibration.
- RGB colour correction.
- Logarithmic brightness scaling.
- Custom low-brightness response curves.
- Smooth fade animations.

A typical initial approximation is:

\[
D = B^\gamma
\]

Where \(B\) is the requested perceived brightness, normalised between zero and one.

An initial gamma value of 2.2 may be used, subject to calibration.

## 16.2 Brightness conversion example

```python
def brightness_to_pwm(
    brightness,
    period,
    pwm_width=12,
    fractional_width=3,
    dither_depth=3,
    gamma=2.2
):
    brightness = max(0.0, min(1.0, brightness))

    full_on = (1 << (pwm_width + fractional_width)) - 1
    if brightness == 1.0:
        return full_on

    levels = period * (1 << dither_depth)

    quantised = round(brightness ** gamma * levels)

    if quantised >= levels:
        return full_on

    value = quantised << (
        fractional_width - dither_depth
    )

    return min(value, full_on)
```

The returned value is the duty register value, including its all-ones full-on sentinel. `period` is the number of ticks, `PERIOD_SHADOW + 1`; `dither_depth` must be in `0..fractional_width`.

The host should use a calibrated optical transfer function instead of a simple gamma curve where accurate low-brightness performance is required.

## 16.3 Low-brightness example

This numerical example is for a **wider 16+4 parameterization**, not the
12+3 tile. Assume:

```text
Reference clock:       4 MHz
PLL multiplier:       x8
PWM clock:             32 MHz
PWM frequency:         4 kHz
Ticks per period:      8,000
Fractional depth:      4
Brightness intervals:  128,000
```

The minimum nonzero average duty cycle is:

\[
D_{MIN} = \frac{1}{128000}
\]

\[
D_{MIN} = 0.00078125\%
\]

Assuming gamma 2.2 and a linear optical response to pulse energy:

| Requested perceived brightness | Duty register | Average pulse width |
|---:|---:|---:|
| 0% | 0 | 0 ns |
| 0.5% | 1 | 1.953125 ns |
| 1% | 5 | 9.765625 ns |
| 2% | 23 | 44.921875 ns |
| 5% | 176 | 343.75 ns |
| 10% | 808 | 1.578125 µs |
| 25% | 6,063 | 11.841797 µs |
| 50% | 27,858 | 54.410156 µs |
| 75% | 67,974 | 132.761719 µs |
| 100% | `0x000FFFFF` (full-on sentinel) | Continuous |

Pulse widths below 31.25 ns in this table are time-averaged values, not actual generated physical pulses.

For example, a 1.953125 ns average pulse width is generated using one physical 31.25 ns pulse every 16 PWM periods.

# 17. Recommended operating profiles

These arithmetic profiles fit the 12+3 tile with a 4 MHz reference and one
PWM tick per selected-clock cycle. PLL rows require successful acquisition and timing closure.

| Profile | Clock source | PWM clock | PWM frequency | Dither bits | Minimum pulse rate | Average resolution |
|---|---|---:|---:|---:|---:|---:|
| PLL bypass | Reference | 4 MHz | 2 kHz | 3 | 250 Hz | 13.97 bits |
| Low multiplier | PLL ×2 | 8 MHz | 2 kHz | 3 | 250 Hz | 14.97 bits |
| Standard LED | PLL ×4 | 16 MHz | 4 kHz | 3 | 500 Hz | 14.97 bits |
| High pulse repetition | PLL ×8 | 32 MHz | 8 kHz | 3 | 1 kHz | 14.97 bits |

The standard LED profile shall be the primary performance target.

# 18. Reset behaviour

Following system reset:

```text
PWM outputs       = 0
PWM running       = 0
PWM counter       = 0
Dither counter    = 0
Duty registers    = 0
Period registers  = min(255, 2^PWM_WIDTH - 1)
Dither depth      = 0
PLL enabled       = 0
PLL bypass        = 1
PLL lock          = 0
PLL fault         = 0
Commit pending    = 0
Requested EN      = 0
Clock monitor     = 0
```

The PWM subsystem shall not start automatically following reset.

The host shall configure the desired operating parameters and set `CONFIG.EN` from zero to one.

Reset assertion shall not require an operational PLL clock.

Reset deassertion shall be synchronised independently within each clock domain.

The same reset behavior shall apply while `ena=0`. An ordinary enable falling edge and clock recovery shall reset only PWM/transfer state and retain the reference-domain shadow bank, as specified in Section 14.3.

# 19. Silicon area optimisation

## 19.1 Principal register count

The principal PWM storage requirements are:

```text
Global PWM counter:         W
Active period register:     W
Shadow period register:     W
Active duty register:       W + F
Shadow duty register:       W + F
Global dither counter:      F
```

Where:

- \(W\) is the physical counter width.
- \(F\) is the fractional duty width.

The total principal register count is:

\[
N_{FF} = 5W + 3F
\]

This excludes control registers, output registers, synchronizers, SPI storage and PLL circuitry.

For `PWM_WIDTH=16` and `FRAC_WIDTH=4`, this is 92 principal storage bits.

## 19.2 Required optimisations

The implementation shall minimise area by:

- Sharing a single global PWM counter.
- Sharing a single global dither counter.
- Implementing bit reversal using wiring.
- Using small fractional comparators.
- Avoiding redundant fractional accumulators and PWM counters.
- Using registered equality-comparison PWM generation where advantageous.
- Avoiding full-width per-channel incrementers.
- Sharing SPI transmit and receive storage.
- Avoiding hardware gamma correction and lookup tables.
- Using bundled-data CDC transfers.
- Minimising unnecessary register reset circuitry.
- Implementing a small PLL feedback divider.
- Implementing a low-area digital PLL loop filter.


# 20. RTL module organisation

```text
src/
├── project.v
├── spi_slave.v
├── pwm_core.v
├── pll.v
└── dco.v

test/
├── tb.v
├── test.py
└── test_pll.py
```

The PWM core shall be technology-independent synthesizable RTL.

The GF180 oscillator implementation shall be isolated in its own technology-specific module.

A behavioural PLL model shall be provided for functional simulation.

# 21. Verification requirements

## 21.1 PWM functional verification

| Test | Expected result |
|---|---|
| Zero duty | No output pulses |
| Full duty | Continuous high output |
| One-tick duty | Exactly one high tick |
| Maximum counter value | Correct rollover |
| Minimum period | Correct one-tick period |
| Duty exceeds period | Saturation to full duty |
| Mid-period SPI write | No change to current PWM output |
| Atomic commit | Duty, period and dither depth update together |
| Period change | Applied only at rollover or an enable rising edge |
| Output registration | No unintended narrow glitches |
| Enable rising edge | Loads all shadows and starts at counter/dither phase zero |
| Enable falling edge | Stops immediately, cancels pending transfer and retains shadows |
| Unchanged enabled CONFIG write | No restart, phase reset or implicit shadow application |
| Full-on sentinel | Continuous high at every dither depth, including zero |
| CONFIG readback during startup | Requested EN is one before RUNNING acknowledgement |
| Clock/monitor change | Requires already stopped, settled state with no pending transfer or clock busy |

## 21.2 Fractional PWM verification

| Test | Expected result |
|---|---|
| 1/16 tick | One pulse per 16 periods |
| 2/16 tick | Two evenly spaced pulses |
| 4/16 tick | Four evenly spaced pulses |
| 8/16 tick | Alternating pulse pattern |
| 15/16 tick | Fifteen pulses per 16 periods |
| 1.25 ticks | Correct one/two-tick distribution |
| Disabled dithering | Integer PWM only |
| Reduced dither depth | Correct fractional truncation |
| Dither saturation | No counter overflow |
| Commit during fade | Dither phase preserved |

For each supported fractional value other than the full-on sentinel, the accumulated high time over one complete dither sequence shall match the expected fixed-point duty value exactly, subject to full-duty saturation.

## 21.3 PLL verification

| Test | Expected result |
|---|---|
| Power-on reset | Reference-clock bypass |
| PLL ×2 | Correct multiplication when locked |
| PLL ×4 | Correct multiplication when locked |
| PLL ×8 | Correct multiplication when locked |
| Failed oscillator startup | Timeout and bypass |
| Oscillator stops high | Successful bypass recovery |
| Oscillator stops low | Successful bypass recovery |
| Loss of PLL lock | PWM stopped safely |
| Hardware bypass | Overrides SPI configuration |
| Clock-source change | Outputs remain safely isolated |
| SPI during PLL failure | SPI remains functional |
| Reset during pending commit | No CDC deadlock |

## 21.4 LED application verification

The following application-level tests shall be performed:

- Slow linear brightness fade from zero to full duty.
- Gamma-corrected fade from zero to full brightness.
- Gamma-corrected fade between 0% and 5% brightness.
- Repeated updates at approximately 60 Hz and 120 Hz.
- Static brightness at the minimum nonzero duty value.
- Measurement of low-brightness pulse spacing.
- Measurement of output pulse-width accuracy.
- Verification of monotonic averaged electrical brightness.
- Optical testing with an external LED driver.

Where practical, optical output should be measured using a photodiode to quantify brightness linearity and temporal modulation.

## 21.5 Pin-interface verification

| Test | Expected result |
|---|---|
| Mode-0 SPI access on `uio[3:0]` | Register reads and writes use the mapping in Section 4.4 |
| SPI deselect, reset or project disable | All `uio_oe` bits are zero, including MISO |
| SPI select after reset release with the project enabled | `uio_oe` is `0x04`; only MISO is driven |
| Enable-start/COMMIT and cancellation | Pending is observed over SPI `STATUS[3]`, never on a dedicated pin |
| PLL bypass, lock and fault with clock monitor enabled | `PLL_FORCE_BYPASS` is on `ui_in[0]`; lock, fault and monitor are on `uo_out[1]`, `[2]` and `[3]` |
| Toggle unused inputs | No effect on operation; `uo_out[7:4]` stay low |

# 22. Physical implementation requirements

The final design shall:

- Fit within one GF180 Tiny Tapeout tile.
- Require no analog I/O allocation.
- Pass design rule checking.
- Pass layout-versus-schematic verification.
- Pass setup and hold timing analysis at supported clock frequencies.
- Include timing constraints for all relevant clock domains.
- Include minimum clock pulse-width checks.
- Preserve the oscillator topology through synthesis and physical optimisation.
- Characterise oscillator behaviour across process, voltage and temperature corners.
- Verify safe clock switching with a failed oscillator.
- Verify that PLL failure cannot disable SPI communication or bypass-mode PWM.
- Avoid globally disabling timing or combinational-loop checks.

Any oscillator-specific timing exceptions shall be localised and documented.

The final supported PWM clock frequency and PLL operating range shall be determined from physical implementation and post-silicon measurements.

# 23. Acceptance criteria

## 23.1 Minimum acceptable implementation

The controller shall provide:

- One PWM channel.
- At least a 12-bit physical PWM counter.
- At least three fractional duty bits.
- Shared global PWM and dither counters.
- Double-buffered configuration.
- Atomic duty updates.
- SPI control and readback.
- Reliable reference-clock PWM operation.
- Hardware and software clock bypass.
- One-tile GF180 physical implementation for the selected profile; fit is not claimed until final GDS is available.

Bypass alone is not acceptance of the all-PVT PLL. A release advertised
for multiplication must additionally satisfy §12 across its specified range.

## 23.2 Wider-profile performance target (not the 1×1 PLL configuration)

```text
PWM channels:          1
Physical counter:      16 bits
Fractional duty:       4 bits
Combined duty width:   20 bits
Reference clock:       4 MHz maximum
PWM clock:             32 MHz maximum
PWM frequency:         4 kHz
Averaged intervals:    128,000
Effective resolution:  16.97 bits
Minimum pulse width:   31.25 ns
Lowest pulse rate:     250 Hz
PLL multipliers:       x2, x4, x8
PLL bypass:            Hardware and software
Tile allocation:       1x1
```

# 24. Design priority

The implementation shall follow the following order of priority:

1. Reliable reference-clock PWM operation.
2. One reliable LED control channel.
3. Smooth low-brightness dimming.
4. Atomic and glitch-free configuration updates.
5. Evenly distributed fractional dithering.
6. Reliable PLL bypass and recovery.
7. Maximum achievable PWM clock frequency.
8. Increased usable brightness resolution.
9. Additional counter width and optional features.

The success of the design shall be evaluated primarily by its usable low-brightness dimming performance rather than its nominal counter width.
