# PWM pin-level regression

Install Icarus Verilog and `pip install -r requirements.txt`, then run `make`
from this directory. `test.py` drives only Tiny Tapeout pins. RTL-only
`test_pll.py` also forces the oscillator model to test stuck-low/high recovery.
`results.xml` contains results; `tb.fst` contains the waveform.
The ordinary pin tests use the supported 4 MHz reference. Monitor levels are
sampled within each half-cycle; asynchronous reset/disable isolation is
checked against its 8 ns response budget, not zero-delay RTL scheduling.

RTL widths and divider hardware can be overridden:

```sh
make -B PWM_WIDTH=4 FRAC_WIDTH=0 ENABLE_TICK_DIV=0
make -B ENABLE_TICK_DIV=1
```

The controller implements one channel. The default 1×1 profile uses
`ENABLE_TICK_DIV=0`. The optional divider can be exercised in other RTL
profiles; physical fit and timing closure must be verified for each profile.

The PLL regression covers ×2/×4/×8 acquisition, off-grid tracking, guarded
adjacent-tap updates, settled PFD-pair sampling, acquisition failure,
live-oscillator acquisition timeout, post-lock clock loss, cancellation of
a pending transfer, and forced bypass. Invalid host commands during acquisition
must not release PWM isolation; faults during a clock change must override host
configuration. The nominal delay model does not establish silicon lock range,
jitter or metastability MTBF.

For gate-level simulation, harden the project, copy the final
`tt_um_justinong_pwm_controller` powered netlist (`*.pnl.v`) to `gate_level_netlist.v`, set
`PDK_ROOT`, and run `make -B GATES=yes`.
The gate regression enables the PDK model's uniform 1 ns specify-path arcs and
runs `test_gate_pll.py`: actual synthesized-PLL acquisition, measured clock
ratio, PWM from the PLL, explicit bypass, and out-of-range fault recovery.
These are synthetic cell-model delays, not SDF/extracted timing or a silicon
lock-range guarantee. Icarus also reports unsupported edge-sensitive `ifnone`
paths; gate simulation is a functional check, not timing-check coverage.
Nine-corner STA, timing-coverage checks and the independent extracted PLL
physical checks remain the digital timing acceptance criteria. They do not
prove arbitrary-phase PFD self-clear recovery/removal or analog PLL behavior.

The Liberty recovery-envelope arithmetic has a separate isolated regression:
`python -m unittest discover -s test -p test_pll_liberty.py -v` from the repository
root. CI runs it alongside the RTL regression.
