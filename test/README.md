# PWM pin-level regression

Install Icarus Verilog and `pip install -r requirements.txt`, then run `make`
from this directory. `test.py` drives only Tiny Tapeout pins. RTL-only
`test_pll.py` also forces the oscillator model to test stuck-low/high recovery.
`results.xml` contains results; `tb.fst` contains the waveform.

RTL channel count, widths and divider hardware can be overridden:

```sh
make -B NUM_CHANNELS=2
make -B NUM_CHANNELS=8
make -B PWM_WIDTH=4 FRAC_WIDTH=0 ENABLE_TICK_DIV=0
make -B ENABLE_TICK_DIV=1
```

`NUM_CHANNELS` supports values 1 through 8; the default 1×1 profile uses
one channel with `ENABLE_TICK_DIV=0`. The optional divider can still be
exercised in other RTL profiles, which do not inherit the default's physical-fit result.

The PLL regression covers ×2/×4/×8 acquisition, off-grid tracking, acquisition
failure, live-oscillator acquisition timeout, post-lock clock loss, cancellation
of a pending transfer, and forced bypass. The nominal delay model does not
establish silicon lock range or jitter.

For gate-level simulation, harden the project, copy the final
`tt_um_justinong_pwm_controller` powered netlist (`*.pnl.v`) to `gate_level_netlist.v`, set
`PDK_ROOT`, and run `make -B GATES=yes`.
