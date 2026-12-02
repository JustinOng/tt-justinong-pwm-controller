# SPDX-License-Identifier: Apache-2.0
"""Gate-level PLL checks using PDK specify delays, without hierarchy access."""
import cocotb
from cocotb.triggers import Timer

from test import setup, cycles
from test_pll import assert_clock_ratio, count_rising_edges, wait_for_pll_status


PLL_X2_MONITOR = 0x12
PLL_X8_MONITOR = 0x16


async def terminal_pll_status(dev, timeout_reads=32):
    for _ in range(timeout_reads):
        status = await dev.read(1)
        if status & (1 << 6):
            continue
        if status & (1 << 4) or status & (1 << 1):
            return status
    raise AssertionError("gate-level PLL neither locked nor reported a fault")


async def rising_edges_for(signal, duration_ns, mask=4):
    edges = [0]
    watcher = cocotb.start_soon(count_rising_edges(signal, edges, mask=mask))
    await Timer(duration_ns, unit="ns")
    watcher.cancel()
    return edges[0]


@cocotb.test()
async def gate_pll_acquires_and_pwm_bypasses(dut):
    """The synthesized DCO locks at the rate of the PDK specify-delay model."""
    # A 320 ns reference requests a 40 ns x8 clock, within the uniform 1 ns
    # specify model's tap range. Extracted STA separately checks physical PVT.
    ref_period_ns = 320
    dev = await setup(dut, period_ns=ref_period_ns)
    assert dev.pll, "gate netlist does not advertise PLL capability"

    await dev.write(3, PLL_X8_MONITOR)
    status = await wait_for_pll_status(dev, True)
    assert status & (1 << 1)
    assert not status & ((1 << 2) | (1 << 4) | (1 << 6))

    # Monitor forwarding is enabled after acquisition; verify the measured
    # oscillator ratio, not merely the lock bit or internal implementation.
    await assert_clock_ratio(dut, exponent=3, ref_period_ns=ref_period_ns)
    await dev.configure((32, 0, 16 << dev.frac, 0))
    await dev.start()
    pll_pwm_edges = await rising_edges_for(
        dut.uo_out, ref_period_ns * 128, mask=1
    )
    assert abs(pll_pwm_edges - 32) <= 1, (
        f"PLL PWM edges={pll_pwm_edges}, expected 32 in 128 reference cycles"
    )

    # Hardware bypass is legal while running. It must isolate PWM and switch
    # to the reference without requiring a host STOP or discarding shadows.
    dev.ui |= 8
    dev.pins()
    await cycles(8)
    assert not int(dut.uo_out.value) & 0x1B  # PWM, locked, pending, fault
    assert await dev.read(1) == 0x84  # FORCE_BYPASS, bypass active, not busy
    assert await dev.read(3) == 0x11  # stored bypass, monitor enable retained
    assert await dev.read(4) == 31
    assert await dev.read(0x10) == 16 << dev.frac
    await assert_clock_ratio(dut, exponent=0, ref_period_ns=ref_period_ns)
    await dev.start()
    bypass_pwm_edges = await rising_edges_for(
        dut.uo_out, ref_period_ns * 128, mask=1
    )
    assert abs(bypass_pwm_edges - 4) <= 1, (
        f"bypass PWM edges={bypass_pwm_edges}, expected 4"
    )
    await dev.stop()


@cocotb.test()
async def gate_pll_rejects_out_of_range_reference(dut):
    """A deliberately slow reference exceeds the specify-model DCO range."""
    # At the longest tap the 1 ns arcs give roughly 27 ns one-way (~54 ns
    # period); x2 at 250 ns requires 125 ns, outside this model's range.
    ref_period_ns = 250
    dev = await setup(dut, period_ns=ref_period_ns)
    assert dev.pll, "gate netlist does not advertise PLL capability"

    await dev.write(3, PLL_X2_MONITOR)
    status = await terminal_pll_status(dev)
    assert status & (1 << 4), f"out-of-range request did not fault: {status:#x}"
    assert not status & ((1 << 1) | (1 << 6))
    assert status & (1 << 2), "PLL fault did not recover to reference clock"
    assert await dev.read(3) == 0x11

    await dev.configure((32, 0, 16 << dev.frac, 0))
    await dev.start()
    bypass_edges = await rising_edges_for(
        dut.uo_out, ref_period_ns * 128, mask=1
    )
    assert abs(bypass_edges - 4) <= 1, (
        f"fault-recovery PWM edges={bypass_edges}, expected 4"
    )
    await dev.stop()
