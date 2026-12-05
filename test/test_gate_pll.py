# SPDX-License-Identifier: Apache-2.0
"""Gate-level PLL checks using PDK specify delays, without hierarchy access."""
import cocotb
from cocotb.triggers import Timer

from test import PLL_FAULT, PLL_LOCKED, PWM0, cycles, setup
from test_pll import PLL_CONFIG, REFERENCE_NS, assert_clock_ratio, count_rising_edges, wait_for_pll_status


async def rising_edges_for(signal, duration_ns, mask):
    edges = [0]
    watcher = cocotb.start_soon(count_rising_edges(signal, edges, mask=mask))
    await Timer(duration_ns, unit="ns")
    watcher.cancel()
    return edges[0]


@cocotb.test()
@cocotb.parametrize(exponent=(1, 2, 3))
async def gate_pll_acquires_and_pwm_bypasses(dut, exponent):
    """Exercise all ratios, endpoints and an interior reference on the gates."""
    ref_period_ns = REFERENCE_NS[exponent - 1]
    dev = await setup(dut, period_ns=ref_period_ns)
    assert dev.pll, "gate netlist does not advertise PLL capability"

    await dev.write(3, PLL_CONFIG[exponent])
    status = await wait_for_pll_status(dev, True)
    assert status & (1 << 1)
    assert not status & ((1 << 2) | (1 << 4) | (1 << 6))

    # Monitor forwarding is enabled after acquisition; verify the measured
    # oscillator ratio, not merely the lock bit or internal implementation.
    await assert_clock_ratio(dut, exponent=exponent, ref_period_ns=ref_period_ns)
    await dev.configure((32, 0, 16 << dev.frac, 0))
    await dev.start()
    pll_pwm_edges = await rising_edges_for(
        dut.uo_out, ref_period_ns * 128, mask=PWM0
    )
    expected = 4 << exponent
    assert abs(pll_pwm_edges - expected) <= 1, (
        f"PLL PWM edges={pll_pwm_edges}, expected {expected} in 128 reference cycles"
    )

    # Hardware bypass is legal while running. It must isolate PWM and switch
    # to the reference without requiring a host STOP or discarding shadows.
    dev.force_bypass(True)
    await cycles(8)
    assert not int(dut.uo_out.value) & (PWM0 | PLL_LOCKED | PLL_FAULT)
    assert await dev.read(1) == 0x84  # FORCE_BYPASS, bypass active, not busy
    assert await dev.read(3) == 0x11  # stored bypass, monitor enable retained
    assert await dev.read(4) == 31
    assert await dev.read(0x10) == 16 << dev.frac
    await assert_clock_ratio(dut, exponent=0, ref_period_ns=ref_period_ns)
    await dev.start()
    bypass_pwm_edges = await rising_edges_for(
        dut.uo_out, ref_period_ns * 128, mask=PWM0
    )
    assert abs(bypass_pwm_edges - 4) <= 1, (
        f"bypass PWM edges={bypass_pwm_edges}, expected 4"
    )
    await dev.stop()


@cocotb.test()
async def gate_pll_rejects_out_of_range_reference(dut):
    """Exceed the reciprocal frame timer without overclocking host SPI logic."""
    # 12 us is well past the maximum frame length of the ~10 ns specify
    # raw oscillator; x2 at any legal 1–4 MHz reference must not fault.
    ref_period_ns = 12_000
    dev = await setup(dut, period_ns=ref_period_ns)
    assert dev.pll, "gate netlist does not advertise PLL capability"

    await dev.write(3, PLL_CONFIG[1])
    status = await wait_for_pll_status(dev, False)
    assert status & (1 << 4), f"out-of-range request did not fault: {status:#x}"
    assert not status & ((1 << 1) | (1 << 6))
    assert status & (1 << 2), "PLL fault did not recover to reference clock"
    assert int(dut.uo_out.value) & (PWM0 | PLL_LOCKED | PLL_FAULT) == PLL_FAULT
    assert await dev.read(3) == 0x11

    await dev.configure((32, 0, 16 << dev.frac, 0))
    await dev.start()
    bypass_edges = await rising_edges_for(
        dut.uo_out, ref_period_ns * 128, mask=PWM0
    )
    assert abs(bypass_edges - 4) <= 1, (
        f"fault-recovery PWM edges={bypass_edges}, expected 4"
    )
    await dev.stop()
