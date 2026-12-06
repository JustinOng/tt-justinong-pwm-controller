# Single-Channel High-Resolution LED PWM Controller

## Design Specification

**Revision:** 0.7  
**Process:** GlobalFoundries GF180MCU  
**Platform:** Tiny Tapeout  
**Tile allocation:** 1×1  
**Interface:** Digital-only  
**Module name:** `tt_um_justinong_pwm_controller`

## Current implementation profile

The controller implements one PWM channel. The 1×1 profile uses
`PWM_WIDTH=12` and `FRAC_WIDTH=3`, with one PWM tick per selected-clock cycle.
The implemented integer and fractional widths must total at most 16 bits.

The reciprocal PLL targets a continuous **1–4 MHz** reference with a 50% duty
cycle and ×2/×4/×8 multiplication. Maximum **average** selected frequency is
32 MHz; fractional division means 31.25 ns is not an instantaneous minimum.
Reference bypass is limited to 4 MHz. Qualification requirements remain in Sections 12 and 22.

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
- Automatically applied, period-boundary duty updates.
- Stopped-only period configuration.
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
| Combined duty register | 15 implemented bits, fixed 16-bit SPI payload |
| PWM frequency | 2–4 kHz application target |
| PWM alignment | Edge-aligned |
| PWM polarity | Active high |
| Duty-cycle range | 0–100% |
| Reference clock input | 1–4 MHz in PLL mode |
| PWM clock frequency | Up to 32 MHz average after PLL |
| PLL multiplier | ×1 bypass, ×2, ×4, ×8 |
| Dithering | Bit-reversed temporal |
| Dithering depth | Fixed at synthesis-time `FRAC_WIDTH` |
| Minimum pulse width | One selected-clock cycle in the default profile |
| SPI protocol | Mode 0 |
| SPI register width | 16 bits |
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
                  Requested Registers
                         |
                  Held Transfer CDC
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

The combined integer and fractional duty-cycle width shall not exceed the 16-bit SPI register width.

The implementation shall support reduced counter and fractional widths without changing the external SPI protocol.

Legal synthesis parameters shall be `1 <= PWM_WIDTH <= 16`, `0 <= FRAC_WIDTH`, and `PWM_WIDTH + FRAC_WIDTH <= 16`. Physical fit and timing closure shall be verified for the selected widths. Production acceptance requires the minimum widths in Section 23.

With `FRAC_WIDTH=0`, the dither counter and fractional logic shall be omitted and PWM shall use integer pulse widths only. Otherwise, all `FRAC_WIDTH` bits shall always participate in dithering. The period reset value shall be `min(255, 2^PWM_WIDTH - 1)`.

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

The global PWM period shall be configured only while PWM is stopped.

```verilog
reg [PWM_WIDTH-1:0] period_requested;
reg [PWM_WIDTH-1:0] period_active;
```

An accepted stopped-state `PERIOD` write shall set the requested terminal value. Writes during startup or running shall be ignored. The requested period shall be loaded into the active register when starting PWM and shall remain unchanged throughout that run.

One PWM frequency shall apply to the channel.

# 6. Channel architecture

## 6.1 Channel registers

The channel shall contain a requested and an active duty-cycle register.

```verilog
reg [PWM_WIDTH+FRAC_WIDTH-1:0] duty_requested;

reg [PWM_WIDTH+FRAC_WIDTH-1:0] duty_active;
```

The requested register shall contain the latest SPI brightness value, including writes made during startup or an internal transfer.

The active register shall contain the brightness value currently being generated.

Hardware shall transfer requested duty through a held-data handshake without requiring the host to keep it stable. While running, the latest safely received duty shall automatically become active at a PWM rollover. A write shall not alter the current period, restart PWM or reset dither phase. Intermediate requests may be coalesced; after writes cease, the latest request shall eventually be applied.

On a rising edge of `CONFIG.EN`, the stopped-state period and duty shall be loaded for startup at counter and dither phase zero. Duty writes during startup shall remain accepted and shall automatically follow through the same update path.

Independent incrementing counters for each channel shall not be implemented.

## 6.2 Fixed-point duty-cycle format

The duty-cycle registers shall use an unsigned fixed-point representation.

For the 12+3 physical-build configuration:

```text
 15 14                    3 2          0
+--+-----------------------+------------+
|R | Integer pulse width   | Fractional |
|1 | 12 bits               | 3 bits     |
+--+-----------------------+------------+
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
| `0x0000` | 0 ticks |
| `0x0001` | 0.125 ticks |
| `0x0002` | 0.25 ticks |
| `0x0004` | 0.5 ticks |
| `0x0008` | 1 tick |
| `0x000C` | 1.5 ticks |
| `0x0010` | 2 ticks |
| `0x0012` | 2.25 ticks |
| `0x0080` | 16 ticks |

The all-ones value across the implemented `PWM_WIDTH + FRAC_WIDTH` bits is reserved as the full-on sentinel rather than interpreted as a fixed-point pulse width. In the 12+3 profile it is `0x7FFF`; see Section 8.4.

The binary point is fixed at `FRAC_WIDTH`; there is no runtime dither-depth setting.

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

For the default three fractional bits, the counter shall repeat every eight PWM periods.

Bit reversal shall be implemented using wiring rather than a fractional accumulator.

## 7.3 Bit-reversed temporal distribution

The dither threshold shall be generated by reversing all `FRAC_WIDTH` bits of the global dither counter.

For the default three fractional bits:

```verilog
assign dither_threshold = {
    dither_counter[0],
    dither_counter[1],
    dither_counter[2]
};
```

The resulting threshold sequence shall be:

```text
0, 4, 2, 6, 1, 5, 3, 7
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

For the default three fractional bits, the following pulse patterns shall be generated over one complete dither sequence, starting at phase zero.

```text
Requested
pulse width      Successive PWM periods

0/8 ticks        00000000
1/8 ticks        10000000
2/8 ticks        10001000
4/8 ticks        10101010
6/8 ticks        11101110
8/8 ticks        11111111
```

A `1` represents one physical PWM tick of high output.

A `0` represents an entirely omitted pulse.

For constant duty-cycle settings other than the all-ones full-on sentinel, the average pulse width over one complete dither sequence shall exactly match the requested fixed-point duty value, except where saturated at full duty.

## 7.5 Fixed fractional width

Every implemented fractional bit shall always be used. A build with `FRAC_WIDTH=F` shall have `2^F` fractional subdivisions and a dither sequence of `2^F` periods. No SPI register shall enable, disable or truncate fractional bits. Integer-only PWM shall be selected only by synthesizing `FRAC_WIDTH=0`.

## 7.6 Dither phase continuity

The global dither counter shall not be reset when new duty-cycle values are applied.

Maintaining dither phase continuity is important during brightness fades and animations.

Resetting the dither phase whenever brightness changes could bias the average brightness or introduce unwanted repeated pulses.

The dither counter shall reset upon:

- System reset or project disable.
- A falling or rising edge of `CONFIG.EN`.
- Any clock-source transition or clock fault recovery.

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

The all-ones implemented duty value, `(1 << (PWM_WIDTH + FRAC_WIDTH)) - 1`, shall request continuously high output while PWM is running. It shall be recognized before fractional comparison and shall also work with `FRAC_WIDTH=0`. Upper unused SPI bits shall remain ignored; only implemented duty bits determine the sentinel.

No separate full-duty register or override mask shall be implemented.

Adjacent full-duty PWM periods shall not contain low-going glitches at rollover.

# 9. Automatic duty updates

The host shall write `DUTY` directly whenever a new brightness is desired. No explicit apply action or host-visible pending state shall exist.

The reference domain shall retain the latest requested duty separately from the held transfer payload. That payload shall remain stable while its internal request/acknowledgement handshake is outstanding. Further SPI writes shall replace the latest request without modifying the outstanding payload or requiring a host wait.

While running, the PWM domain shall apply the latest safely received duty at a global counter rollover. If multiple values arrive before application, only the latest need be used. If a write arrives too late for a boundary, it shall take effect at a later boundary after safe transfer. The previous period shall complete with its original duty, and the first period using a new duty shall calculate its output from that new value without an additional period of delay.

After writes cease, the latest requested duty shall eventually become active while PWM remains enabled and the selected clock operates. Hardware shall initiate any necessary subsequent transfer automatically.

Duty updates shall preserve dither phase. They shall not change the active period. `PERIOD` shall be writable only while stopped and shall be loaded at the next enable rising edge.

Startup shall use a held-data transfer of the stopped-state period and duty, initialize the counters to zero and acknowledge running status. Writes to `DUTY` during startup shall remain legal and shall be retained for automatic delivery; they shall not corrupt the startup payload. Stop, hardware bypass, clock changes and fault recovery shall cancel internal transfers using the held-reset procedure in Section 14.3.

# 10. Flicker and effective brightness resolution

## 10.1 Lowest pulse repetition frequency

Increasing fractional resolution reduces the pulse repetition frequency at the lowest nonzero brightness.

For a build with fractional width \(F = FRAC\_WIDTH\):

\[
f_{MIN\_PULSE} = \frac{f_{PWM}}{2^F}
\]

The following table illustrates this relationship across synthesis-time fractional widths; these are not runtime settings.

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
Fractional width:   3 bits
Minimum pulse rate: 500 Hz
```

For applications sensitive to motion artefacts, the host should select a clock and period yielding a higher minimum pulse repetition frequency.

A target of at least 250 Hz is an initial engineering target, not a guarantee of imperceptible flicker.

## 10.2 Effective resolution

The number of averaged brightness intervals shall be:

\[
N = P \times 2^F
\]

The effective time-averaged duty-cycle resolution is:

\[
R_{effective} = \log_2(P) + F
\]

The actual effective resolution depends on the configured PWM frequency, counter clock and synthesis-time fractional width.

For an 8 kHz PWM frequency with the default three fractional bits:

| PWM clock | Ticks per period | Averaged intervals | Effective resolution |
|---:|---:|---:|---:|
| 4 MHz | 500 | 4,000 | 11.97 bits |
| 8 MHz | 1,000 | 8,000 | 12.97 bits |
| 16 MHz | 2,000 | 16,000 | 13.97 bits |
| 32 MHz | 4,000 | 32,000 | 14.97 bits |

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

Assertion shall forcibly stop PWM even when it is running or an internal transfer/acquisition is pending. It shall use the PWM reset and transfer-cancellation procedure in Section 14.3, preserve the requested configuration, clear `CONFIG.EN`, assert `CLOCK_BUSY` during recovery and leave PWM stopped afterward. Hardware bypass alone shall not set `PLL_FAULT`; an independently detected PLL failure shall. The host shall wait for `CLOCK_BUSY=0` before setting `CONFIG.EN` again.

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
3. Any outstanding configuration transfer shall be cancelled.
4. The PLL shall be isolated.
5. The external reference clock shall be selected.
6. The PWM-domain reset shall remain asserted until the next legal rising edge of `CONFIG.EN`, which shall release it synchronously to the selected reference clock.
7. A sticky PLL fault flag shall be asserted.
8. The host shall be permitted to restart PWM generation in bypass mode.

Recovery shall not require a clock edge or acknowledgement from the failed PLL.

## 12.8 Clock switching

Clock-source transitions shall only occur while PWM generation is stopped, including a forced stop due to hardware bypass or a fault. Every transition shall preserve requested configuration, reset the PWM domain and transfer handshake, and leave PWM stopped until a new rising edge of `CONFIG.EN`.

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
Register width:  16 bits
Transaction:     24 bits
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
 Bit 23      Bits 22:16         Bits 15:0
+-------+-----------------+------------------+
| R/W   | Register Addr   | Register Data    |
| 1 bit | 7 bits          | 16 bits          |
+-------+-----------------+------------------+
```

`R/W = 0` shall indicate a write.

`R/W = 1` shall indicate a read.

A valid write shall take effect following reception of exactly 24 rising SCLK edges and chip-select deassertion.

Incomplete or overlong write transactions shall be discarded.

Read data shall be captured after decoding the command header and returned during the 16-bit data portion.

# 14. SPI register map

| Address | Register | Access | Reset value |
|---|---|---|---|
| `0x00` | `DEVICE_ID` | RO | `0x4D39` |
| `0x01` | `STATUS` | RO | Dynamic |
| `0x02` | `CMD` | WO | Reads zero |
| `0x03` | `CONFIG` | RW | `0x0000` |
| `0x04` | `PERIOD` | RW, stopped only | `min(255, 2^PWM_WIDTH - 1)` |
| `0x05–0x0F` | Reserved | — | Zero |
| `0x10` | `DUTY` | RW | Zero |
| `0x11–0x7F` | Reserved | — | Zero |

Only duty address `0x10` is implemented. All undefined addresses, including `0x07`, read zero and ignore writes. The host shall know the fabricated widths from its build profile; there is no capability-discovery register. `DEVICE_ID` is `0x4D39`.

Undefined register addresses shall read as zero.

## 14.0 Host validity contract

To minimise area, the host shall enforce all value ranges, reserved-bit values and state-dependent preconditions in this specification. Unless explicit behavior is defined otherwise, violating these requirements shall have unspecified functional results: hardware need not reject, clamp, report an error or preserve configuration. Reset, project-disable output isolation, hardware bypass and detected PLL-fault recovery shall remain effective regardless of invalid host accesses.

Undefined and read-only addresses shall ignore writes. Undefined addresses and `CMD` shall read zero. Reserved read bits shall be zero. Unused upper duty-register bits retain the explicit ignore-on-write behavior of Section 6.2; other reserved write bits shall be zero, including period bits above `PWM_WIDTH`. A `DUTY` write shall be legal at any time after reference-domain reset release, including startup, clock acquisition and outstanding transfers; the host shall not wait for an internal transfer.

`CONFIG_ERROR` shall be reserved for optional diagnostics and may be tied low. No invalid host access is required to set it. Hardware shall not depend on host error polling for safety.

## 14.1 `STATUS`

Address: `0x01`

| Bit | Name | Description |
|---:|---|---|
| 0 | `RUNNING` | PWM running indication synchronized to the reference domain, not requested enable |
| 1 | `PLL_LOCKED` | PLL lock qualified |
| 2 | `BYPASS_ACTIVE` | Reference clock selected |
| 3 | Reserved | Read as zero; no host-visible transfer-pending flag |
| 4 | `PLL_FAULT` | Sticky PLL failure flag |
| 5 | `CONFIG_ERROR` | Optional sticky diagnostic; may read zero |
| 6 | `CLOCK_BUSY` | Clock transition or acquisition |
| 7 | `FORCE_BYPASS` | Hardware bypass status from `PLL_FORCE_BYPASS` |
| 15:8 | Reserved | Read as zero |

## 14.2 `CMD`

Address: `0x02`

| Bit | Name | Description |
|---:|---|---|
| 0 | `CLEAR_ERRORS` | Clear sticky error flags |
| 15:1 | Reserved | Write zero |

Bit zero is a write-one action, not stored state; reads shall return zero. Writing zero shall perform no action. No explicit duty-apply action exists.

`CLEAR_ERRORS` shall clear sticky diagnostics only, without retrying the PLL or changing configuration. A fault detected in the same reference cycle shall win over clearing its flag.

## 14.3 `CONFIG`

Address: `0x03`

| Bits | Name | Description |
|---|---|---|
| 0 | `EN` | Requested PWM enable; rising edge starts, falling edge stops |
| 1 | `CLK_MONITOR_EN` | Enable selected-clock monitor output |
| 3:2 | `CLK_SEL` | `00`: reference bypass; `01`: PLL ×2; `10`: PLL ×4; `11`: PLL ×8 |
| 15:4 | Reserved | Write zero |

Reset value is zero: PWM disabled, monitor disabled and reference bypass selected.

`EN` shall read back the stored requested state, not `STATUS.RUNNING`. Before setting `EN` from zero to one, the host shall observe `RUNNING=0` and `CLOCK_BUSY=0` and respect the stop settling interval below. Clock-selection and monitor fields shall be unchanged in that write.

An accepted rising edge shall release the stopped-state PWM reset through its reset synchronizer and transfer the stopped-state period and duty using an internal held-data handshake. The first period shall use counter zero, dither phase zero and the startup configuration. The PWM-domain running indication shall be synchronized back to the reference domain as `RUNNING`, independently of transfer acknowledgements. Outputs may begin before the host observes `RUNNING=1`; during startup `EN=1` can coexist with `RUNNING=0`. Duty writes during this interval remain legal and shall be delivered automatically without modifying the held startup payload.

Rewriting `EN=1` when already one shall not restart PWM, reset phase or trigger a configuration transfer. Rewriting `EN=0` when already zero shall not create another stop edge.

Clearing `EN` from one to zero shall be permitted while running or during startup, including an outstanding transfer. It shall force outputs low, clear reference-domain `RUNNING`, and assert a held PWM-domain reset without waiting for a PWM-clock edge. It shall reset both sides of the configuration handshake, including request/acknowledgement synchronizers, and preserve all requested configuration, including the latest duty. The PWM domain shall remain reset until a subsequent legal enable rising edge; its active bank need not be preserved. An update already applied before stopping need not be rolled back: outputs are isolated and the next enable rising edge reloads requested configuration. No stale transfer may survive into the next start.

The host shall allow at least four reference-clock cycles after the falling edge takes effect and wait for `CLOCK_BUSY=0` before changing period, clock/monitor fields or re-enabling. Duty writes need not wait. Clearing `EN` shall not cancel PLL acquisition or change clock selection. Fault recovery and hardware bypass shall use the same held-reset cancellation mechanism, additionally performing their clock transition and clearing stored `EN`.

Changing either `CLK_SEL` or `CLK_MONITOR_EN` shall require that the device was already stopped before the write: stored `EN=0`, `RUNNING=0`, `CLOCK_BUSY=0`, and the stop settling interval complete. The write shall keep `EN=0`. Combining a falling enable edge with a clock/monitor change is not legal; use a separate write after settling. Combining a clock/monitor change with an enable rising edge is likewise not legal. Illegal combined, running or busy clock/monitor-change writes shall be ignored rather than partly applying their enable or clock fields.

Writing unchanged clock and monitor fields shall be legal while running, including a normal enable-clear write; it shall not start acquisition or a clock transition. A write also leaving `EN` unchanged shall not restart PWM or initiate an additional transfer.

A legal clock/monitor change shall assert `CLOCK_BUSY` and perform a clock transition, including PLL reacquisition when PLL operation is selected. It shall clear only after qualified source selection or completed fault recovery to bypass. The host shall inspect `BYPASS_ACTIVE` and `PLL_FAULT` to distinguish those outcomes. PLL lock shall read zero in bypass. All legal clock/monitor changes shall leave PWM stopped. While `PLL_FORCE_BYPASS=1`, the host shall select bypass only.

No host-visible pending flag or wait sequence shall govern duty writes. Reads return the requested duty, not a timestamp or acknowledgement of its application. `STATUS.RUNNING` reports synchronized PWM operation; it shall not indicate completion of each brightness update.

Reset/project disable shall have priority over all other actions; detected PLL faults and a new hardware bypass assertion shall have priority over host accesses, and a falling `EN` edge shall have priority over simultaneous transfer completion. A continuously asserted `PLL_FORCE_BYPASS` shall still permit an enable rising edge and PWM operation on the reference clock after recovery.

## 14.4 `PERIOD`

Address: `0x04`

Defines the requested global counter terminal value.

\[
P = PERIOD + 1
\]

All values representable by the implemented counter width shall be supported. Upper bits above `PWM_WIDTH` shall be written as zero and read as zero. Writes shall be accepted only while stopped (`CONFIG.EN=0` and `RUNNING=0`), after the stop settling interval and with `CLOCK_BUSY=0`. Writes during startup or running shall be ignored and shall not change readback or the active period. The accepted value shall take effect on the next enable rising edge.

## 14.5 Reserved address `0x07`

Address `0x07` is undefined, reads zero and ignores writes. Fractional width shall be fixed by the build's `FRAC_WIDTH`; no dither-configuration register exists.

## 14.6 `DUTY`

Address: `0x10`

Only address `0x10` is implemented. Other duty-like addresses, including `0x11–0x17`, read zero and ignore writes.

The duty register shall use the fixed-point representation defined in Section 6, except for the full-on sentinel in Section 8.4.

For the 12+3 physical-build profile:

```text
Bits 14:3 = Integer duty count
Bits  2:0 = Fractional duty count
Bit    15 = Reserved; ignored on writes, read zero
```

`0x7FFF` shall request continuously high output. For another build, the host shall use all ones across that build's implemented duty width. Every implemented fractional bit shall always be used.

Writes shall update the requested value at any time, including startup or an outstanding internal transfer. Reads shall return that latest requested value. While stopped, it shall be used on the next start; while running, it shall automatically become active after safe transfer at a PWM rollover, preserving dither phase. Intermediate writes may be coalesced, but the latest value shall not be lost when writes stop.

# 15. Clock-domain crossing

## 15.1 Reference clock domain

The reference clock domain shall contain:

- SPI interface.
- Requested period and duty registers.
- Held transfer payload and request logic.
- PLL supervisory logic.
- Clock manager.
- Configuration and error status.

## 15.2 PWM clock domain

The PWM clock domain shall contain:

- Global PWM counter.
- Global dither counter.
- Active register bank.
- Fractional comparison logic.
- PWM output registers.
- Transfer acknowledgement logic.

## 15.3 Configuration transfer

A bundled-data clock-domain crossing mechanism shall be used.

Hardware shall snapshot a transfer payload from requested configuration and keep that payload stable until acknowledgement or cancellation. The latest requested duty shall remain independently writable throughout this interval. Hardware shall deliver any newer duty automatically after the outstanding transfer is consumed; no host-visible pending state, write lock or software acknowledgement shall be required.

The transfer request and acknowledgement shall cross their respective clock domains through synchronizers. Acknowledgement shall indicate receipt in the PWM domain, not application at rollover. `RUNNING` shall cross independently as synchronized operating status.

Individual synchronizers shall not be required for every bit of the configuration register bank.

Timing constraints shall ensure that the bundled data has settled before the PWM domain samples it. Capture shall occur two PWM clock intervals after the first request synchronizer stage samples the request. The bundled-data maximum delay shall be at most one minimum supported reference/PWM clock period, leaving one period of insertion reserve. The PWM domain shall retain the latest safely received duty until it can be applied at rollover, without disturbing the current period.

Both sides of the handshake, including their synchronizers, shall share the held-reset cancellation procedure in Section 14.3 for an enable falling edge, clock transitions and fault recovery. Cancellation shall not require an acknowledgement from a failed clock. The next legal enable rising edge shall restart from the retained latest requested configuration; cancelled payloads shall not leak into a later run.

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
    gamma=2.2
):
    brightness = max(0.0, min(1.0, brightness))

    full_on = (1 << (pwm_width + fractional_width)) - 1
    if brightness == 1.0:
        return full_on

    levels = period * (1 << fractional_width)
    quantised = round(brightness ** gamma * levels)
    return min(quantised, full_on)
```

The returned value is the duty register value, including its all-ones full-on sentinel. `period` is the number of ticks, `PERIOD + 1`. The host shall use its build's fixed `fractional_width` and `pwm_width`; their sum shall not exceed 16.

The host should use a calibrated optical transfer function instead of a simple gamma curve where accurate low-brightness performance is required.

## 16.3 Low-brightness example

This numerical example uses the default 12+3 build in reference bypass:

```text
Reference clock:       4 MHz
PWM clock:             4 MHz
PWM frequency:         2 kHz
Ticks per period:      2,000
Fractional width:      3
Brightness intervals:  16,000
```

The minimum nonzero average duty cycle is `1 / 16000`, or `0.00625%`.

| Duty register | Average pulse width | Physical pulse pattern |
|---:|---:|---|
| `0x0000` | 0 ns | No pulses |
| `0x0001` | 31.25 ns | One 250 ns pulse per eight periods |
| `0x0002` | 62.5 ns | Two 250 ns pulses per eight periods |
| `0x0004` | 125 ns | One 250 ns pulse every other period |
| `0x0008` | 250 ns | One 250 ns pulse every period |
| `0x7FFF` | Continuous | Full-on sentinel |

Pulse widths below 250 ns in this table are time-averaged values, not actual generated physical pulses. Apply the host's calibrated gamma curve before converting perceived brightness to these linear duty values.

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
Fractional width  = FRAC_WIDTH (fixed; all fractional bits used)
PLL enabled       = 0
PLL bypass        = 1
PLL lock          = 0
PLL fault         = 0
Requested EN      = 0
Clock monitor     = 0
```

The PWM subsystem shall not start automatically following reset.

The host shall configure the desired operating parameters and set `CONFIG.EN` from zero to one.

Reset assertion shall not require an operational PLL clock.

Reset deassertion shall be synchronised independently within each clock domain.

The same reset behavior shall apply while `ena=0`. An ordinary enable falling edge and clock recovery shall reset only PWM/transfer state and retain the reference-domain requested configuration, as specified in Section 14.3.

# 19. Silicon area optimisation

## 19.1 Principal register count

The principal PWM storage shall include:

```text
Global PWM counter:         W
Active period register:     W
Requested period register:  W
Active duty register:       W + F
Requested duty register:    W + F
Global dither counter:      F
```

Here, `W` is the physical counter width and `F` is the fixed fractional width.

The base storage above totals `5W + 3F` bits: 69 bits for the 12+3 profile. This is not the complete register count. Correct autonomous transfer additionally requires held bundled-data payload storage and PWM-domain storage for safely received duty that has not yet become active. Control registers, output registers, synchronizers, SPI storage and PLL circuitry are also excluded.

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
| Mid-period SPI write | No change to current PWM output; automatic application at a later safe rollover |
| Latest-duty delivery | Writes during startup/transfers remain legal; after writes cease the latest value becomes active |
| Period change | Accepted stopped value loads at start; startup/running writes are ignored |
| Output registration | No unintended narrow glitches |
| Enable rising edge | Loads stopped configuration and starts at counter/dither phase zero |
| Enable falling edge | Stops immediately, cancels internal transfers and retains latest requested configuration |
| Unchanged enabled CONFIG write | No restart, phase reset or extra configuration transfer |
| Full-on sentinel | Continuous high for all legal fixed fractional widths, including zero |
| CONFIG readback during startup | Requested EN is one before synchronized RUNNING rises |
| Clock/monitor change | Requires already stopped, settled state with no clock busy |

## 21.2 Fractional PWM verification

| Test | Expected result |
|---|---|
| 1/8 tick in default build | One pulse per eight periods |
| 2/8 tick in default build | Two evenly spaced pulses |
| 4/8 tick in default build | Alternating pulse pattern |
| 7/8 tick in default build | Seven pulses per eight periods |
| 1.25 ticks | Correct one/two-tick distribution |
| Integer-only build (`FRAC_WIDTH=0`) | Integer PWM only |
| All fractional bits | Every implemented bit contributes without runtime truncation |
| Dither saturation | No counter overflow |
| Automatic updates during fade | Dither phase preserved |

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
| Reset during internal transfer | No CDC deadlock or stale update after restart |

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
| Mode-0 SPI access on `uio[3:0]` | One command byte plus 16 data bits; writes require exactly 24 rising edges |
| SPI deselect, reset or project disable | All `uio_oe` bits are zero, including MISO |
| SPI select after reset release with the project enabled | `uio_oe` is `0x04`; only MISO is driven |
| Startup, automatic duty delivery and cancellation | `STATUS[3]` remains zero; no host-visible transfer-pending signal |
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
- Stopped-only period configuration.
- Automatic, atomic duty updates at safe PWM boundaries with no host pending wait.
- SPI control and readback.
- Reliable reference-clock PWM operation.
- Hardware and software clock bypass.
- One-tile GF180 physical implementation for the selected profile; fit is not claimed until final GDS is available.

Bypass alone is not acceptance of the all-PVT PLL. A release advertised
for multiplication must additionally satisfy §12 across its specified range.

## 23.2 Default-profile performance target

```text
PWM channels:          1
Physical counter:      12 bits
Fractional duty:       3 bits (fixed)
Combined duty width:   15 bits in a 16-bit SPI payload
Reference clock:       4 MHz maximum
PWM clock:             16 MHz average in the standard LED profile
PWM frequency:         4 kHz
Averaged intervals:    32,000
Effective resolution:  14.97 bits
Nominal minimum pulse: 62.5 ns (actual PLL tick widths vary)
Lowest pulse rate:     500 Hz
PLL multipliers:       x2, x4, x8
PLL bypass:            Hardware and software
Tile allocation:       1x1
```

# 24. Design priority

The implementation shall follow the following order of priority:

1. Reliable reference-clock PWM operation.
2. One reliable LED control channel.
3. Smooth low-brightness dimming.
4. Automatic and glitch-free duty updates.
5. Evenly distributed fractional dithering.
6. Reliable PLL bypass and recovery.
7. Maximum achievable PWM clock frequency.
8. Increased usable brightness resolution.
9. Additional counter width and optional features.

The success of the design shall be evaluated primarily by its usable low-brightness dimming performance rather than its nominal counter width.
