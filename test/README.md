# PWM pin-level regression

Install Icarus Verilog and `pip install -r requirements.txt`, then run `make`
from this directory. Tests drive only the Tiny Tapeout pins using cocotb.
`results.xml` contains results; `tb.fst` contains the waveform.

RTL widths and divider hardware can be overridden:

```sh
make -B PWM_WIDTH=4 FRAC_WIDTH=0 ENABLE_TICK_DIV=0
```

For gate-level simulation, harden the project, copy the final
`tt_um_justinong_pwm_controller` netlist to `gate_level_netlist.v`, set
`PDK_ROOT`, and run `make -B GATES=yes`.
