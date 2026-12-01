# 8-Channel High-Resolution LED PWM Controller

## Design Specification

**Revision:** 0.3  
**Process:** GlobalFoundries GF180MCU  
**Platform:** Tiny Tapeout  
**Tile allocation:** 1×1  
**Interface:** Digital-only  
**Proposed module name:** `tt_um_led_pwm8`

Revision 0.3 resolves lifecycle, clock-control and SPI timing ambiguities using host-enforced configuration constraints, shared reset/transfer logic and no channel phase-offset hardware.

## Current implementation profile

The original eight-channel objectives and target tables below are historical
design goals, not a guarantee that every profile fits a tile. The current RTL
supports `NUM_CHANNELS=1..8`; the production 1×1 profile is
`NUM_CHANNELS=1`, `PWM_WIDTH=16`, and `FRAC_WIDTH=4`, with an integrated
experimental ADPLL supporting ×2/×4/×8. Current signoff results are in README.md.
Where requirements below describe eight active channels, apply them to all
implemented channels; eight-channel acceptance applies only if that profile
is selected and physically fits.

---

# 1. Project objectives

Design an eight-channel, SPI-controlled, high-resolution PWM controller optimised for LED brightness control, with particular emphasis on smooth brightness transitions at very low duty cycles.

The controller shall combine conventional high-speed PWM with fractional duty-cycle dithering to achieve brightness resolution beyond the physical resolution of the PWM counter.

An integrated, bypassable, all-digital phase-locked loop (ADPLL) shall allow the PWM subsystem to operate at a higher frequency than the externally supplied reference clock.

The principal design objectives are:

- Smooth LED fades, particularly at low brightness.
- High effective duty-cycle resolution.
- Low visible flicker and temporal brightness variation.
- Eight independently configurable PWM outputs.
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

| Parameter | Baseline target | Stretch target |
|---|---|---|
| Technology | GF180MCU | — |
| Tile allocation | 1×1 | — |
| PWM channels | 8 | — |
| Physical counter width | 16 bits | 20–24 bits |
| Fractional duty width | 4 bits | 6–8 bits |
| Combined duty register | 20 bits | Up to 32 bits |
| PWM frequency | 2–4 kHz | 1–20 kHz |
| PWM alignment | Edge-aligned | — |
| PWM polarity | Active high | Configurable |
| Duty-cycle range | 0–100% | — |
| PWM clock frequency | 20–50 MHz | 100 MHz |
| PLL multiplier | ×1, ×2, ×4, ×8 | ×16 |
| Dithering | Bit-reversed temporal | Channel phase offsets |
| Dithering depth | SPI configurable | — |
| Minimum pulse width | Global programmable tick divider | Per-channel control |
| SPI protocol | Mode 0 | — |
| SPI register width | 32 bits | — |
| Gamma correction | External host | — |
| Hardware PLL bypass | Required | — |
| PLL fault recovery | Required | — |
| Analog pins | None | — |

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
 FORCE_BYPASS --->| Clock Manager |
                  +-------+-------+
                          |
                       CLK_PWM
                          |
                  +-------v-------+
                  | Tick Divider  |
                  +-------+-------+
                          |
                       PWM_TICK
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
       +---------+--------+--------+---------+
       |         |                 |         |
    +--v--+   +--v--+           +--v--+   +--v--+
    | CH0 |   | CH1 |    ...    | CH6 |   | CH7 |
    +--+--+   +--+--+           +--+--+   +--+--+
       |         |                 |         |
     PWM0      PWM1              PWM6      PWM7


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
                    PWM Channels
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
| `ui_in[0]` | `SPI_SCLK` | SPI serial clock |
| `ui_in[1]` | `SPI_MOSI` | SPI master data output |
| `ui_in[2]` | `SPI_CS_N` | Active-low SPI chip select |
| `ui_in[3]` | `FORCE_BYPASS` | Hardware PLL bypass override |
| `ui_in[4]` | Reserved | Tie low |
| `ui_in[5]` | Reserved | Tie low |
| `ui_in[6]` | Reserved | Tie low |
| `ui_in[7]` | Reserved | Tie low |

## 4.3 Dedicated digital outputs

| Pin | Signal |
|---|---|
| `uo_out[0]` | PWM channel 0, if implemented; otherwise zero |
| `uo_out[1]` | PWM channel 1, if implemented; otherwise zero |
| `uo_out[2]` | PWM channel 2, if implemented; otherwise zero |
| `uo_out[3]` | PWM channel 3, if implemented; otherwise zero |
| `uo_out[4]` | PWM channel 4, if implemented; otherwise zero |
| `uo_out[5]` | PWM channel 5, if implemented; otherwise zero |
| `uo_out[6]` | PWM channel 6, if implemented; otherwise zero |
| `uo_out[7]` | PWM channel 7, if implemented; otherwise zero |

## 4.4 Bidirectional pins

| Pin | Direction | Signal |
|---|---|---|
| `uio[0]` | Output | SPI MISO |
| `uio[1]` | Output | PLL locked |
| `uio[2]` | Output | PWM clock monitor |
| `uio[3]` | Output | Configuration commit pending |
| `uio[4]` | Output | PLL fault |
| `uio[5]` | Input | Reserved |
| `uio[6]` | Input | Reserved |
| `uio[7]` | Input | Reserved |

MISO shall be high-impedance while SPI chip select is inactive.

The PWM clock monitor shall be disabled by default.

When enabled and the clock manager is idle, the monitor shall expose the selected `CLK_PWM` directly, without a monitor divider. It shall be driven low when disabled, during reset or during clock transitions; it is diagnostic only and need not be glitch-free when enabled or disabled. Monitoring is permitted only within the characterised output-pin frequency limit.

All eight PWM outputs shall be forced low during reset, when the project is disabled, or during an unsafe clock transition.

Deasserting `ena` shall assert the same reset as `rst_n=0` throughout the design, including SPI, shadow registers, PLL supervision and both clock domains. No state shall be retained. While disabled, MISO shall be high-impedance and other diagnostic outputs shall be low. Reasserting `ena` shall release reset synchronously in each domain; the host shall reconfigure the device and issue `START`. The host shall keep `SPI_CS_N` high during reset/disable and for at least four reference-clock cycles after release.

# 5. PWM timebase

## 5.1 Synthesis parameters

The PWM core shall be parameterised using the following constants:

```verilog
parameter PWM_WIDTH       = 16;
parameter FRAC_WIDTH      = 4;
parameter NUM_CHANNELS    = 1; // Default experimental 1x1 profile
parameter ENABLE_TICK_DIV = 0;
```

The integrated experimental PLL is always present and reports maximum multiplier exponent three, supporting ×2/×4/×8. `ENABLE_PLL` and `MAX_PLL_MULT` are not configurable RTL parameters in this implementation.

The combined integer and fractional duty-cycle width shall not exceed the 32-bit SPI register width.

The implementation shall support reduced counter and fractional widths without changing the external SPI protocol.

Legal synthesis parameters shall be `1 <= PWM_WIDTH <= 32`, `0 <= FRAC_WIDTH <= 8`, `PWM_WIDTH + FRAC_WIDTH <= 32`, and `1 <= NUM_CHANNELS <= 8`. `ENABLE_TICK_DIV` shall be zero or one. Other profiles do not inherit the default profile's physical-fit or timing result. Production acceptance still requires the minimum widths in Section 23.

With `FRAC_WIDTH=0`, the dither counter and fractional logic shall be omitted and only depth zero shall be used. The period reset value shall be `min(255, 2^PWM_WIDTH - 1)`. Channel banks shall contain `NUM_CHANNELS` entries; this parameter does not change the SPI register map.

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
f_{PWM} = \frac{f_{TICK}}{P}
\]

Where:

\[
f_{TICK} = \frac{f_{CLK\_PWM}}{Q}
\]

and \(Q\) is the programmable global tick divider.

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
reg [PWM_WIDTH+FRAC_WIDTH-1:0] duty_shadow [0:NUM_CHANNELS-1];

reg [PWM_WIDTH+FRAC_WIDTH-1:0] duty_active [0:NUM_CHANNELS-1];
```

The shadow register shall contain the next requested brightness value.

The active register shall contain the brightness value currently being generated.

SPI transactions shall modify the shadow registers only.

The active registers shall be copied from the shadow registers simultaneously at the next global counter rollover following a commit request.

Independent incrementing counters for each channel shall not be implemented.

## 6.2 Fixed-point duty-cycle format

The duty-cycle registers shall use an unsigned fixed-point representation.

For the baseline configuration:

```text
 31             20 19                    4 3          0
+-----------------+-----------------------+------------+
| Reserved        | Integer pulse width   | Fractional |
| 12 bits         | 16 bits               | 4 bits     |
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

For four fractional bits, the smallest programmable increment is \(1/16\) of a PWM tick, averaged over multiple PWM periods.

| Register value | Requested average pulse width |
|---|---:|
| `0x00000000` | 0 ticks |
| `0x00000001` | 0.0625 ticks |
| `0x00000002` | 0.125 ticks |
| `0x00000004` | 0.25 ticks |
| `0x00000008` | 0.5 ticks |
| `0x00000010` | 1 tick |
| `0x00000018` | 1.5 ticks |
| `0x00000020` | 2 ticks |
| `0x00000024` | 2.25 ticks |
| `0x00000100` | 16 ticks |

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

This architecture avoids eight separate fractional accumulators.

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

For constant duty-cycle settings, the average pulse width over one complete dither sequence shall exactly match the quantised requested fixed-point duty value, except where saturated at full duty.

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
- `STOP` or explicit PWM restart.
- Any clock-source transition or clock fault recovery.

When the dithering depth changes, the new configuration shall take effect at the next committed PWM boundary.

## 7.7 Optional channel phase offsets

Channel phase offsets shall not be implemented in this revision. All channels shall use the same global dither phase, `CAPABILITIES[19]` shall read zero, and the host shall write `PHASE_OFFSET_EN=0`. A future stretch implementation would require a separate phase-offset contract.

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

An explicit full-duty override bit shall be provided for each channel.

```verilog
reg [7:0] full_duty_shadow;
reg [7:0] full_duty_active;
```

Full-duty override shall produce continuously high output regardless of the duty register value.

Adjacent full-duty PWM periods shall not contain low-going glitches at rollover.

# 9. Atomic configuration updates

The controller shall support simultaneous updates across all implemented channels.

The following configuration shall be double-buffered:

- One duty-cycle value per implemented channel.
- Global PWM period.
- Dithering depth.
- Full-duty override mask.

The SPI master shall write the desired values into the shadow register bank before issuing a `COMMIT` command.

The update sequence shall be:

1. Host writes shadow configuration.
2. Host issues `COMMIT`.
3. Host stops writing shadow registers until the transfer completes.
4. Commit request crosses into the PWM clock domain.
5. PWM subsystem waits for the next global counter rollover.
6. All active registers are updated simultaneously.
7. PWM output logic uses the new configuration for the upcoming period.
8. Commit acknowledgement crosses back into the reference clock domain.
9. `COMMIT_PENDING` clears and the host may write the shadow registers again.

The previous PWM period shall complete using its original configuration.

The implementation shall ensure that the first PWM period following a commit uses the new duty values, rather than introducing a one-period delay due to registered signal assignment ordering.

The dither phase shall continue uninterrupted.

Only one transfer shall be outstanding. `START` shall reuse this bundled-data request/acknowledgement mechanism, loading all shadow configuration while stopped rather than waiting for rollover. No second snapshot bank, transfer queue or hardware shadow-write lock is required; the host sequencing requirements in Section 14.2 shall keep the source data stable.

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

For a 4 kHz PWM frequency with four fractional bits and no tick division:

| PWM clock | Ticks per period | Averaged intervals | Effective resolution |
|---:|---:|---:|---:|
| 5 MHz | 1,250 | 20,000 | 14.29 bits |
| 10 MHz | 2,500 | 40,000 | 15.29 bits |
| 20 MHz | 5,000 | 80,000 | 16.29 bits |
| 25 MHz | 6,250 | 100,000 | 16.61 bits |
| 40 MHz | 10,000 | 160,000 | 17.29 bits |
| 50 MHz | 12,500 | 200,000 | 17.61 bits |
| 80 MHz | 20,000 | 320,000 | 18.29 bits |
| 100 MHz | 25,000 | 400,000 | 18.61 bits |

These values describe electrical time-averaged resolution and do not guarantee equivalent optical resolution.

# 11. Minimum pulse width control

## 11.1 Purpose

External LED drivers and switching transistors may be unable to respond linearly to extremely short PWM pulses.

For example, a 40 MHz PWM clock produces a minimum physical pulse width of 25 ns.

An external driver requiring a minimum pulse width of 200 ns would not necessarily reproduce a 25 ns pulse accurately.

## 11.2 Programmable tick divider

A global power-of-two tick divider shall be implemented where silicon area permits.

The default experimental 1×1 profile omits the optional divider (`ENABLE_TICK_DIV=0`), fixing \(Q=1\). Each selected-clock cycle advances one PWM tick. PLL ×2/×4/×8 multiplication and the selected-clock monitor are unchanged.

The divider shall determine the minimum pulse-width increment.

\[
Q = 2^q
\]

\[
t_{MIN} = \frac{Q}{f_{CLK\_PWM}}
\]

| Divider exponent | Division | Minimum pulse at 40 MHz |
|---:|---:|---:|
| 0 | 1 | 25 ns |
| 1 | 2 | 50 ns |
| 2 | 4 | 100 ns |
| 3 | 8 | 200 ns |
| 4 | 16 | 400 ns |
| 5 | 32 | 800 ns |
| 6 | 64 | 1.6 µs |
| 7 | 128 | 3.2 µs |

The divider should be implemented using a synchronous clock-enable signal rather than introducing another independent clock domain.

All nonzero PWM pulses generated during normal operation shall be at least one PWM tick in duration.

Fractional dithering shall distribute these minimum-width pulses over successive PWM periods.

The trade-off is reduced native and effective resolution when the divider is increased.

Divider configuration shall only change while PWM generation is stopped.

The tick divider shall be held at phase zero while PWM is stopped. Loading the startup configuration shall establish counter zero and the initial outputs at the start of the first period. The next PWM tick shall occur exactly `Q` complete `CLK_PWM` cycles later, including when `Q=1`. This shall prevent a shortened first pulse. STOP, reset and fault isolation may intentionally truncate a pulse.

## 11.3 External LED circuitry

The controller shall provide digital PWM control signals only.

External circuitry shall provide LED current regulation and switching.

The achievable optical dimming performance shall depend on:

- LED driver switching speed.
- Minimum usable pulse width.
- Current regulation settling time.
- LED optical response.
- External transistor switching characteristics.

The host shall select the smallest tick-divider value that produces reliable and approximately linear optical output.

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
| 4 | ×16 | Stretch target |
| 5–7 | Reserved | Unsupported |

The PLL shall not require external analog signals.

The supported multiplier range shall be limited by the oscillator tuning range and the maximum safe PWM clock frequency.

## 12.2 PLL architecture

```text
                +-------------------+
 CLK_REF ------>| Phase/Frequency   |<-------------+
                | Detector          |              |
                +---------+---------+              |
                          |                        |
                +---------v---------+              |
                | Digital Loop      |              |
                | Filter            |              |
                +---------+---------+              |
                          |                        |
                +---------v---------+              |
                | Digitally         |              |
                | Controlled        |              |
                | Oscillator        |              |
                +---------+---------+              |
                          |                        |
                       CLK_PLL                     |
                          |                        |
                          +----> Divide by 2^K ----+
                          |
                          v
                     Clock Manager
```

The PLL shall contain:

- Phase/frequency detector.
- Digital loop filter.
- Digitally controlled ring oscillator.
- Programmable binary feedback divider.
- Lock detector.
- Acquisition timeout.
- Oscillator activity monitor.
- Oscillator enable and shutdown control.

## 12.3 Digitally controlled oscillator

The oscillator shall use explicitly instantiated GF180 standard cells or an appropriately implemented technology-specific oscillator macro.

Possible implementations include selectable delay stages, digitally controlled delay paths or selectable ring lengths.

The initial target shall be a four-bit to six-bit oscillator tuning word.

The oscillator shall support:

- A sufficient frequency tuning range.
- Reliable startup.
- Reasonably monotonic tuning.
- Controlled frequency adjustments.
- Complete shutdown when bypassed.
- Characterisation across process, voltage and temperature.

The oscillator implementation shall be isolated from the technology-independent RTL.

Combinational feedback paths shall be preserved through synthesis and physical implementation using localised constraints.

## 12.4 Digital loop filter

A low-area digital loop filter shall be used.

A first-order or bang-bang controller is preferred over arithmetic-intensive proportional-integral implementations.

Conceptual operation:

```text
Feedback too slow:
    Increase DCO frequency

Feedback too fast:
    Decrease DCO frequency

Feedback sufficiently aligned:
    Maintain current tuning code
```

The oscillator tuning code shall saturate at its minimum and maximum values.

The loop shall not wrap around its tuning range.

The phase/frequency detector shall support acquisition from arbitrary starting phase and frequency differences.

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

The `FORCE_BYPASS` input shall override all SPI clock configuration.

When asserted, the clock manager shall disconnect the PLL and select the external reference clock using a safe switching sequence.

Assertion shall forcibly stop PWM even when it is running or a transfer/acquisition is pending. It shall use the PWM reset and transfer-cancellation procedure in Section 14.2, preserve the shadow configuration, assert `CLOCK_BUSY` during recovery and leave PWM stopped afterward. Hardware bypass alone shall not set `PLL_FAULT`; an independently detected PLL failure shall. The host shall wait for `CLOCK_BUSY=0` before issuing `START`.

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

Hardware bypass and PLL failure shall set the stored `CLOCK_CONFIG.PLL_BYPASS` to one and `PLL_MULT` to zero, preserving `CLK_MONITOR_EN`. Readback shall report this stored configuration; `BYPASS_ACTIVE` shall report actual source selection. No separate remembered PLL request shall be retained. While `FORCE_BYPASS` is asserted, the host shall request only bypass with exponent zero. After deassertion, a fresh legal `CLOCK_CONFIG` write is required to acquire the PLL again, even if it repeats an earlier value.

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
6. The PWM-domain reset shall remain asserted until the next legal START, which shall release it synchronously to the selected reference clock.
7. A sticky PLL fault flag shall be asserted.
8. The host shall be permitted to restart PWM generation in bypass mode.

Recovery shall not require a clock edge or acknowledgement from the failed PLL.

## 12.8 Clock switching

Clock-source transitions shall only occur while PWM generation is stopped, including a forced stop due to hardware bypass or a fault. Every transition shall preserve shadow configuration, reset the PWM domain and transfer handshake, and leave PWM stopped until a new `START`.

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
| `0x02` | `COMMAND` | WO | — |
| `0x03` | `CLOCK_CONFIG` | RW | `0x00000001` |
| `0x04` | `PERIOD_SHADOW` | RW | `0x000000FF` |
| `0x05` | `FULL_DUTY_SHADOW` | RW | `0x00000000` |
| `0x06` | `CAPABILITIES` | RO | Build-dependent |
| `0x07` | `DITHER_CONFIG_SHADOW` | RW | `0x00000000` |
| `0x08` | `TICK_DIV_CONFIG` | RW | `0x00000000` |
| `0x09–0x0F` | Reserved | — | Zero |
| `0x10` | `DUTY_SHADOW_0` | RW | Zero |
| `0x11` | `DUTY_SHADOW_1` | RW | Zero |
| `0x12` | `DUTY_SHADOW_2` | RW | Zero |
| `0x13` | `DUTY_SHADOW_3` | RW | Zero |
| `0x14` | `DUTY_SHADOW_4` | RW | Zero |
| `0x15` | `DUTY_SHADOW_5` | RW | Zero |
| `0x16` | `DUTY_SHADOW_6` | RW | Zero |
| `0x17` | `DUTY_SHADOW_7` | RW | Zero |

For `NUM_CHANNELS=N`, only duty addresses `0x10` through `0x10+N-1` are implemented. Addresses in the remaining portion of `0x10–0x17` read zero and ignore writes. `FULL_DUTY_SHADOW` bits at indices `N..7` are ignored, and `uo_out[N..7]` are zero. `CAPABILITIES[13:10]` reports `N` for host discovery. `DEVICE_ID` remains `0x50574D38` for every channel count.

Undefined register addresses shall read as zero.

## 14.0 Host validity contract

To minimise area, the host shall enforce all value ranges, reserved-bit values, capability restrictions and state-dependent write/command preconditions in this specification. Unless an explicit behavior is defined otherwise, violating these requirements shall have unspecified functional results: hardware need not reject, clamp, queue, report an error or preserve configuration. No range validators, command-conflict decoder or shadow-write locks are required. Reset, project-disable output isolation, hardware bypass and detected PLL-fault recovery shall remain effective regardless of invalid host accesses.

The host shall not write undefined or read-only addresses. Such writes need not be detected. Undefined addresses and the write-only `COMMAND` register shall read zero. Reserved read bits shall be zero. Unused upper duty-register bits retain the explicit ignore-on-write behavior of Section 6.2; other reserved write bits shall be zero, including period bits above `PWM_WIDTH`.

`CONFIG_ERROR` shall be reserved for optional diagnostics and may be tied low. No invalid host access is required to set it. Hardware shall not depend on host error polling for safety.

## 14.1 `STATUS`

Address: `0x01`

| Bit | Name | Description |
|---:|---|---|
| 0 | `RUNNING` | PWM generation active |
| 1 | `PLL_LOCKED` | PLL lock qualified |
| 2 | `BYPASS_ACTIVE` | Reference clock selected |
| 3 | `COMMIT_PENDING` | START or COMMIT transfer awaiting acknowledgement |
| 4 | `PLL_FAULT` | Sticky PLL failure flag |
| 5 | `CONFIG_ERROR` | Optional sticky diagnostic; may read zero |
| 6 | `CLOCK_BUSY` | Clock transition or acquisition |
| 7 | `FORCE_BYPASS` | Hardware bypass status |
| 31:8 | Reserved | Read as zero |

## 14.2 `COMMAND`

Address: `0x02`

| Bit | Name | Description |
|---:|---|---|
| 0 | `START` | Load shadow configuration and start PWM |
| 1 | `STOP` | Stop PWM and force outputs low |
| 2 | `COMMIT` | Apply shadow configuration at rollover |
| 3 | `CLEAR_ERRORS` | Clear sticky error flags |
| 31:4 | Reserved | Write zero |

Commands shall use write-one action semantics.

The host shall assert exactly one command bit per transaction, or write zero for no action, and shall write reserved bits as zero. No command queue is required.

Before `START`, the host shall observe `RUNNING=0`, `COMMIT_PENDING=0` and `CLOCK_BUSY=0`. Before `COMMIT`, it shall observe `RUNNING=1`, `COMMIT_PENDING=0` and `CLOCK_BUSY=0`. Unsupported command/state combinations have the unspecified results defined in Section 14.0.

Accepting `START` shall set `COMMIT_PENDING` in the reference domain, release the stopped-state PWM reset through its reset synchronizer, and transfer all shadow configuration using the same handshake as `COMMIT`. The first period shall use counter zero, dither phase zero and the new configuration. On the returned acknowledgement, the reference domain shall clear `COMMIT_PENDING` and set `RUNNING`. Thus outputs may begin before the host observes `RUNNING=1`.

From issuing `START` or `COMMIT` until observing `COMMIT_PENDING=0`, the host shall not write shadow configuration, issue another `START` or `COMMIT`, or change clock/divider configuration. Unless startup is cancelled, it shall also wait for `RUNNING=1` before writing shadow configuration again. All configuration writes shall require `CLOCK_BUSY=0` and shall respect the STOP settling interval after cancellation. Shadow reads, status reads, `CLEAR_ERRORS` and `STOP` remain permitted. No hardware write interlock is required.

`STOP` shall be permitted in every state and shall force outputs low, clear reference-domain `RUNNING` and `COMMIT_PENDING`, and assert a held PWM-domain reset without waiting for a PWM-clock edge. It shall reset both sides of the configuration handshake, including request/acknowledgement synchronizers, and preserve all shadow configuration. The PWM domain shall remain reset until a subsequent legal `START`; its active bank need not be preserved. A commit already applied before STOP need not be rolled back: outputs are isolated and the next START reloads the shadow bank. No stale transfer may survive the held reset into the next START.

The host shall allow at least four reference-clock cycles after STOP takes effect and wait for `CLOCK_BUSY=0` before configuration writes or START. STOP does not cancel PLL acquisition or change clock selection. Fault recovery and hardware bypass shall use the same held-reset cancellation mechanism, additionally performing their clock transition.

Reset/project disable shall have priority over all other actions; detected PLL faults and a new hardware bypass assertion shall have priority over host commands, and STOP shall have priority over a simultaneous transfer completion. A continuously asserted `FORCE_BYPASS` shall still permit START and PWM operation on the reference clock after recovery. `CLEAR_ERRORS` shall clear sticky diagnostics only, without retrying the PLL or changing configuration. A fault detected in the same reference cycle shall win over clearing its flag.

## 14.3 `CLOCK_CONFIG`

Address: `0x03`

| Bits | Name | Description |
|---|---|---|
| 0 | `PLL_BYPASS` | Bypass PLL |
| 3:1 | `PLL_MULT` | Clock multiplier exponent |
| 4 | `CLK_MONITOR_EN` | Enable clock monitor output |
| 31:5 | Reserved | Write zero |

Example settings:

| Value | Clock configuration |
|---|---|
| `0x01` | Reference clock bypass |
| `0x02` | PLL ×2 |
| `0x04` | PLL ×4 |
| `0x06` | PLL ×8 |
| `0x08` | PLL ×16, if supported |
| `0x16` | PLL ×8 with clock monitor |

The host shall write clock configuration only while `RUNNING=0`, `COMMIT_PENDING=0` and `CLOCK_BUSY=0`, after the STOP settling interval if applicable. For bypass, it shall use `PLL_BYPASS=1` and `PLL_MULT=0`; otherwise it shall use an implemented exponent in `1..MAX_PLL_MULT`, with `ENABLE_PLL=1` and `FORCE_BYPASS=0`. Unsupported settings are host errors under Section 14.0, not automatic bypass requests.

A legal write requesting PLL operation shall start acquisition and assert `CLOCK_BUSY`. It shall clear only after qualified source selection or completed fault recovery to bypass. The host shall inspect `BYPASS_ACTIVE` and `PLL_FAULT` to distinguish those outcomes. PLL lock shall read zero in bypass. All legal clock writes shall leave PWM stopped.

## 14.4 `PERIOD_SHADOW`

Address: `0x04`

Defines the next active global counter terminal value.

\[
P = PERIOD\_SHADOW + 1
\]

All values representable by the implemented counter width shall be supported.

## 14.5 `FULL_DUTY_SHADOW`

Address: `0x05`

Bits 7:0 correspond to PWM channels 7:0. Bits for channels not implemented by the selected `NUM_CHANNELS` value shall be ignored.

Setting an implemented channel bit shall force that channel to continuously high output after the next configuration commit.

## 14.6 `CAPABILITIES`

Address: `0x06`

| Bits | Description |
|---|---|
| 5:0 | Implemented physical PWM counter width |
| 9:6 | Implemented fractional duty width |
| 13:10 | Number of PWM channels |
| 16:14 | Maximum PLL multiplier exponent |
| 17 | PLL implemented |
| 18 | Tick divider implemented |
| 19 | Channel dither phase offsets implemented |
| 31:20 | Reserved |

This register shall allow host software to discover the actual fabricated hardware capabilities. The channel count field reports `NUM_CHANNELS`, allowing the host to discover which duty registers and outputs are implemented.

## 14.7 `DITHER_CONFIG_SHADOW`

Address: `0x07`

| Bits | Name | Description |
|---|---|---|
| 3:0 | `DITHER_DEPTH` | Number of enabled fractional bits |
| 4 | `PHASE_OFFSET_EN` | Enable optional channel offsets |
| 31:5 | Reserved | Write zero |

A dither depth of zero shall disable fractional PWM.

The host shall request a depth in `0..FRAC_WIDTH` and shall write `PHASE_OFFSET_EN=0`. Unsupported settings have the unspecified results defined in Section 14.0.

Dither configuration shall be applied through the normal atomic commit mechanism.

## 14.8 `TICK_DIV_CONFIG`

Address: `0x08`

| Bits | Name | Description |
|---|---|---|
| 2:0 | `TICK_DIV_EXP` | Power-of-two tick divider exponent |
| 31:3 | Reserved | Write zero |

The divider shall be:

\[
Q = 2^{TICK\_DIV\_EXP}
\]

The host shall write this register only while `RUNNING=0`, `COMMIT_PENDING=0` and `CLOCK_BUSY=0`, after the STOP settling interval if applicable. Exponents `0..7` shall be supported when the divider is implemented. Otherwise the host shall write only exponent zero. Unsupported settings have the unspecified results defined in Section 14.0.

In the default divider-free profile, this register reads zero and ignores writes; CAPABILITIES bit 18 is zero.

## 14.9 Duty-cycle registers

Addresses: `0x10–0x17`

Only addresses `0x10` through `0x10+NUM_CHANNELS-1` are implemented. Absent-channel addresses read zero and ignore writes.

The duty-cycle registers shall use the fixed-point representation defined in Section 6.

For the baseline 16+4-bit implementation:

```text
Bits 19:4 = Integer duty count
Bits  3:0 = Fractional duty count
Bits 31:20 = Reserved
```

The register format shall be determined by the widths reported in `CAPABILITIES`.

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
- Tick divider.
- Active register bank.
- Fractional comparison logic.
- PWM output registers.
- Commit acknowledgement logic.

## 15.3 Configuration transfer

A bundled-data clock-domain crossing mechanism shall be used.

The host shall keep the shadow registers stable from issuing START or COMMIT until the acknowledgement has returned, unless STOP, hardware bypass or a fault cancels the transfer. Hardware need not enforce this prohibition.

The commit request and acknowledgement shall cross their respective clock domains through synchronizers.

Individual synchronizers shall not be required for every bit of the configuration register bank.

Timing constraints shall ensure that the bundled data has settled before the active register bank samples it.

Both sides of the handshake, including their synchronizers, shall share the held-reset cancellation procedure in Section 14.2 for STOP, clock transitions and fault recovery. Cancellation shall not require an acknowledgement from a failed clock. Shadow data shall not be sampled again until a subsequent legal START.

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
    pwm_width=16,
    fractional_width=4,
    dither_depth=4,
    gamma=2.2
):
    brightness = max(0.0, min(1.0, brightness))

    if brightness == 1.0:
        return 0, True

    levels = period * (1 << dither_depth)

    quantised = round(brightness ** gamma * levels)

    if quantised >= levels:
        return 0, True

    value = quantised << (
        fractional_width - dither_depth
    )

    max_value = (
        1 << (pwm_width + fractional_width)
    ) - 1

    return min(value, max_value), False
```

The returned values represent the duty register and full-duty override bit.

The host should use a calibrated optical transfer function instead of a simple gamma curve where accurate low-brightness performance is required.

## 16.3 Low-brightness example

Assume:

```text
Reference clock:       5 MHz
PLL multiplier:       x8
PWM clock:             40 MHz
Tick divider:          1
PWM frequency:         4 kHz
Ticks per period:      10,000
Fractional depth:      4
Brightness intervals:  160,000
```

The minimum nonzero average duty cycle is:

\[
D_{MIN} = \frac{1}{160000}
\]

\[
D_{MIN} = 0.000625\%
\]

Assuming gamma 2.2 and a linear optical response to pulse energy:

| Requested perceived brightness | Duty register | Average pulse width |
|---:|---:|---:|
| 0% | 0 | 0 ns |
| 0.5% | 1 | 1.5625 ns |
| 1% | 6 | 9.375 ns |
| 2% | 29 | 45.3125 ns |
| 5% | 220 | 343.75 ns |
| 10% | 1,010 | 1.578 µs |
| 25% | 7,579 | 11.842 µs |
| 50% | 34,822 | 54.409 µs |
| 75% | 84,968 | 132.763 µs |
| 100% | Full-duty override | Continuous |

Pulse widths below 25 ns in this table are time-averaged values, not actual generated physical pulses.

For example, a 1.5625 ns average pulse width is generated using one physical 25 ns pulse every 16 PWM periods.

# 17. Recommended operating profiles

| Profile | PWM clock | PWM frequency | Dither bits | Minimum pulse rate | Average resolution |
|---|---:|---:|---:|---:|---:|
| PLL bypass | 10 MHz | 2 kHz | 3 | 250 Hz | 15.29 bits |
| Low-frequency reference | 5 MHz | 2 kHz | 3 | 250 Hz | 14.29 bits |
| Standard LED | 40 MHz | 4 kHz | 4 | 250 Hz | 17.29 bits |
| High pulse repetition | 40 MHz | 8 kHz | 4 | 500 Hz | 16.29 bits |
| High native resolution | 50 MHz | 4 kHz | 4 | 250 Hz | 17.61 bits |
| High-speed stretch | 100 MHz | 8 kHz | 4 | 500 Hz | 17.61 bits |
| 200 ns minimum pulse | 40 MHz | 4 kHz | 4 | 250 Hz | 14.29 bits |

The final profile uses a tick divider of eight. All other profiles use a divider of one.

The standard LED profile shall be the primary performance target.

# 18. Reset behaviour

Following system reset:

```text
PWM outputs       = 0
PWM running       = 0
PWM counter       = 0
Dither counter    = 0
Duty registers    = 0
Full-duty mask    = 0
Period registers  = min(255, 2^PWM_WIDTH - 1)
Dither depth      = 0
Tick divider      = 1
PLL enabled       = 0
PLL bypass        = 1
PLL lock          = 0
PLL fault         = 0
Commit pending    = 0
Clock monitor     = 0
```

The PWM subsystem shall not start automatically following reset.

The host shall configure the desired operating parameters and issue a `START` command.

Reset assertion shall not require an operational PLL clock.

Reset deassertion shall be synchronised independently within each clock domain.

The same reset behavior shall apply while `ena=0`. Ordinary STOP and clock recovery shall reset only PWM/transfer state and retain the reference-domain shadow bank, as specified in Section 14.2.

# 19. Silicon area optimisation

## 19.1 Principal register count

The principal PWM storage requirements are:

```text
Global PWM counter:         W
Active period register:     W
Shadow period register:     W
Active duty registers:      8 × (W + F)
Shadow duty registers:      8 × (W + F)
Global dither counter:      F
```

Where:

- \(W\) is the physical counter width.
- \(F\) is the fractional duty width.

The total principal register count is:

\[
N_{FF} = 19W + 17F
\]

This excludes control registers, output registers, synchronizers, full-duty masks, SPI storage and PLL circuitry.

| Physical bits | Fractional bits | Principal FF count |
|---:|---:|---:|
| 12 | 3 | 279 |
| 12 | 4 | 296 |
| 14 | 4 | 334 |
| 16 | 3 | 355 |
| **16** | **4** | **372** |
| 16 | 6 | 406 |
| 16 | 8 | 440 |
| 20 | 4 | 448 |
| 24 | 4 | 524 |
| 24 | 8 | 592 |
| 32 | 0 | 608 |

## 19.2 Required optimisations

The implementation shall minimise area by:

- Sharing a single global PWM counter.
- Sharing a single global dither counter.
- Implementing bit reversal using wiring.
- Using small fractional comparators.
- Avoiding eight independent fractional accumulators.
- Avoiding eight independent PWM counters.
- Using registered equality-comparison PWM generation where advantageous.
- Avoiding full-width per-channel incrementers.
- Sharing SPI transmit and receive storage.
- Avoiding hardware gamma correction and lookup tables.
- Using bundled-data CDC transfers.
- Minimising unnecessary register reset circuitry.
- Implementing a small PLL feedback divider.
- Implementing a low-area digital PLL loop filter.

## 19.3 Area fallback priority

The following configurations shall be evaluated through synthesis and physical implementation.

| Configuration | Physical bits | Fractional bits | PLL |
|---|---:|---:|---|
| A | 24 | 4 | ×2–×8 |
| B | 20 | 4 | ×2–×8 |
| C | 16 | 6 | ×2–×8 |
| D — Baseline | 16 | 4 | ×2–×8 |
| E | 14 | 4 | ×2–×8 |
| F | 12 | 4 | ×2–×8 |
| G | 12 | 3 | ×2–×8 |
| H — Reference | 16 | 4 | Bypass only |

The preferred implementation shall be Configuration D.

Higher-resolution configurations shall only be selected where they do not compromise PLL performance, timing closure or reliable bypass operation.

If the design exceeds the tile area, optional monitoring and phase-offset features should be removed before reducing useful PWM resolution.

The number of channels, double-buffering and hardware clock bypass shall not be sacrificed.

# 20. RTL module organisation

```text
src/
├── tt_um_led_pwm8.v
├── spi_slave.v
├── register_bank.v
├── pwm_core.v
├── pwm_channel.v
├── dither_generator.v
├── tick_divider.v
├── commit_cdc.v
├── clock_manager.v
├── cdc_sync.v
└── pll/
    ├── adpll.v
    ├── phase_freq_detector.v
    ├── digital_loop_filter.v
    ├── feedback_divider.v
    ├── lock_detector.v
    └── dco_gf180.v

test/
├── test_spi.py
├── test_pwm.py
├── test_dither.py
├── test_low_brightness.py
├── test_commit.py
├── test_clock_switching.py
├── test_pll_failure.py
└── test_led_fade.py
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
| Eight different duties | Correct independent outputs |
| Mid-period SPI write | No change to current PWM output |
| Atomic commit | All channels update simultaneously |
| Period change | Applied only at rollover |
| Output registration | No unintended narrow glitches |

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
| Tick divider operation | Correct physical pulse widths |

For each supported fractional value, the accumulated high time over one complete dither sequence shall match the expected fixed-point duty value exactly, subject to full-duty saturation.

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
- Measurement of simultaneous switching across eight outputs.
- Optical testing with an external LED driver.

Where practical, optical output should be measured using a photodiode to quantify brightness linearity and temporal modulation.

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

- One through eight independent PWM channels, as reported by `CAPABILITIES`; acceptance uses the channel count of the selected implementation profile.
- At least a 12-bit physical PWM counter.
- At least three fractional duty bits.
- Shared global PWM and dither counters.
- Double-buffered configuration.
- Atomic duty updates.
- SPI control and readback.
- Reliable reference-clock PWM operation.
- Hardware and software clock bypass.
- One-tile GF180 physical implementation for the selected profile; fit is not claimed until final GDS is available.

The integrated PLL may remain experimental, provided its failure cannot interfere with the minimum acceptable functionality.

## 23.2 Target implementation

The following eight-channel target preserves the original project objective. It is not a claim that the eight-channel profile fits a 1×1 tile; the current 1×1 physical-build profile uses one channel.

```text
PWM channels:          8
Physical counter:      16 bits
Fractional duty:       4 bits
Combined duty width:   20 bits
PWM clock:             40 MHz
PWM frequency:         4 kHz
Averaged intervals:    160,000
Effective resolution:  17.29 bits
Minimum pulse width:   25 ns
Lowest pulse rate:     250 Hz
PLL multipliers:       x2, x4, x8
PLL bypass:            Hardware and software
Tile allocation:       1x1
```

## 23.3 Stretch implementation

The stretch implementation may additionally provide:

- A 20-bit or 24-bit physical counter.
- Six to eight fractional duty bits.
- Up to 32-bit combined fixed-point duty registers.
- A PWM clock approaching 100 MHz.
- PLL multiplication up to ×16.
- Channel-specific dither phase offsets.
- Improved minimum pulse-width control.

Stretch features shall not compromise reliable baseline operation.

# 24. Design priority

The implementation shall follow the following order of priority:

1. Reliable reference-clock PWM operation.
2. Eight independent LED control channels.
3. Smooth low-brightness dimming.
4. Atomic and glitch-free configuration updates.
5. Evenly distributed fractional dithering.
6. Reliable PLL bypass and recovery.
7. Maximum achievable PWM clock frequency.
8. Increased usable brightness resolution.
9. Additional counter width and optional features.

The success of the design shall be evaluated primarily by its usable low-brightness dimming performance rather than its nominal counter width.
