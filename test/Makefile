# Makefile
# See https://docs.cocotb.org/en/stable/quickstart.html for more info

# defaults
SIM ?= icarus
FST ?= -fst # Use more efficient FST format
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(CURDIR)/../src
PROJECT_SOURCES = project.v spi_slave.v pwm_core.v pll.v dco.v
PWM_WIDTH ?= 12
FRAC_WIDTH ?= 3
ENABLE_TICK_DIV ?= 0

ifneq ($(GATES),yes)

# RTL simulation:
SIM_BUILD = sim_build/rtl-w$(PWM_WIDTH)-f$(FRAC_WIDTH)-d$(ENABLE_TICK_DIV)
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))
COMPILE_ARGS += -Ptb.PWM_WIDTH=$(PWM_WIDTH) -Ptb.FRAC_WIDTH=$(FRAC_WIDTH)
COMPILE_ARGS += -Ptb.ENABLE_TICK_DIV=$(ENABLE_TICK_DIV)

else

# Gate level simulation:
SIM_BUILD = sim_build/gl
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DUSE_POWER_PINS
COMPILE_ARGS    += -DSIM
# Enable PDK specify-path delays for the synthesized ring oscillator.
# These uniform 1 ns model arcs are not extracted or SDF-annotated timing.
COMPILE_ARGS    += -gspecify
VERILOG_SOURCES += $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog/primitives.v
VERILOG_SOURCES += $(PDK_ROOT)/gf180mcuD/libs.ref/gf180mcu_fd_sc_mcu7t5v0/verilog/gf180mcu_fd_sc_mcu7t5v0.v

# this gets copied in by the GDS action workflow
VERILOG_SOURCES += $(CURDIR)/gate_level_netlist.v

endif

# Allow sharing configuration between design and testbench via `include`:
COMPILE_ARGS 		+= -I$(SRC_DIR)

# Include the testbench sources:
VERILOG_SOURCES += $(CURDIR)/tb.v
TOPLEVEL = tb

# List test modules to run, separated by commas and without the .py suffix:
ifeq ($(GATES),yes)
COCOTB_TEST_MODULES = test,test_gate_pll
else
COCOTB_TEST_MODULES = test,test_pll
endif

# include cocotb's make rules to take care of the simulator setup
include $(shell cocotb-config --makefiles)/Makefile.sim
