# SPDX-License-Identifier: Apache-2.0
"""PLL integration tests using the external SPI and clock-monitor pins."""
import cocotb
from cocotb.handle import Force, Release
from cocotb.triggers import FallingEdge, RisingEdge, ValueChange, Timer
from cocotb.utils import get_sim_time

from test import CLK_MON, PLL_FAULT, PLL_LOCKED, PWM0, capture, check_stream, cycles, setup


REFERENCE_NS = (1000, 371.218, 250)  # 1 MHz, off-grid interior, 4 MHz
PLL_CONFIG = {1: 0x06, 2: 0x0A, 3: 0x0E}  # x2/x4/x8, clock monitor enabled


async def wait_for_pll_status(dev, want_lock, timeout_reads=32):
    for _ in range(timeout_reads):
        status = await dev.read(1)
        if status & (1 << 6):  # CLOCK_BUSY
            continue
        if status & (1 << 4):  # PLL_FAULT
            if not want_lock:
                return status
            raise AssertionError(f"PLL faulted during acquisition: {status:#x}")
        if bool(status & (1 << 1)) == want_lock:
            return status
    raise AssertionError("PLL did not reach the requested status")


async def count_rising_edges(signal, count, mask):
    previous = int(signal.value) & mask
    while True:
        await ValueChange(signal)
        current = int(signal.value) & mask
        if current and not previous:
            count[0] += 1
        previous = current


async def assert_clock_ratio(dut, exponent, ref_period_ns):
    """Measure selected-monitor pulse widths and edge debt, not PLL internals."""
    rises, highs, lows, periods = [0], [], [], []

    async def observe():
        previous = bool(int(dut.uo_out.value) & CLK_MON)
        last_edge = last_rise = None
        while True:
            await ValueChange(dut.uo_out)
            level = bool(int(dut.uo_out.value) & CLK_MON)
            if level == previous:
                continue
            now = get_sim_time(unit="ps")
            if last_edge is not None:
                (lows if level else highs).append(now - last_edge)
            if level:
                rises[0] += 1
                if last_rise is not None:
                    periods.append(now - last_rise)
                last_rise = now
            last_edge = now
            previous = level

    watcher = cocotb.start_soon(observe())
    ratio = 1 << exponent
    observed_refs = 2048
    low_debt = high_debt = 0
    try:
        await FallingEdge(dut.clk)
        await Timer(1, unit="ps")
        start_count = rises[0]
        for elapsed in range(1, observed_refs + 1):
            await FallingEdge(dut.clk)
            await Timer(1, unit="ps")
            if exponent:
                assert int(dut.uo_out.value) & (PLL_LOCKED | PLL_FAULT) == PLL_LOCKED, (
                    "lock/fault changed during measurement"
                )
            debt = rises[0] - start_count - elapsed * ratio
            low_debt, high_debt = min(low_debt, debt), max(high_debt, debt)
    finally:
        watcher.cancel()

    assert abs(debt) * 1000 <= observed_refs * ratio, f"x{ratio} average edge error={debt}"
    assert high_debt - low_debt <= ratio, f"x{ratio} phase debt={low_debt}..{high_debt} edges"
    ref_period_ps = round(1000 * ref_period_ns)
    for name, widths in (("high", highs), ("low", lows), ("period", periods)):
        assert widths, f"no complete monitor {name} observed"
        scale = 2 if name == "period" else 4
        assert scale * ratio * min(widths) >= ref_period_ps, f"short monitor {name}: {min(widths)} ps"
        assert scale * ratio * max(widths) <= 3 * ref_period_ps, f"long monitor {name}: {max(widths)} ps"


async def acquire_and_check(dut, exponent, ref_period_ns):
    dev = await setup(dut, period_ns=ref_period_ns)
    await dev.write(3, PLL_CONFIG[exponent])
    status = await wait_for_pll_status(dev, True)
    assert status & (1 << 1)
    assert not status & ((1 << 2) | (1 << 4) | (1 << 6))
    assert int(dut.uo_out.value) & (PLL_LOCKED | PLL_FAULT) == PLL_LOCKED
    await assert_clock_ratio(dut, exponent, ref_period_ns)
    period = min(4, 1 << dev.width)
    await dev.configure((period, (period // 2) << dev.frac))
    await dev.start()
    count = [0]
    watcher = cocotb.start_soon(count_rising_edges(dut.uo_out, count, mask=PWM0))
    await Timer(ref_period_ns * 128, unit="ns")
    watcher.cancel()
    assert abs(count[0] - ((1 << exponent) * 128 // period)) <= 1
    assert await dev.read(1) & 0x17 == 0x03
    await dev.stop()
    return dev


@cocotb.test()
@cocotb.parametrize(exponent=(1, 2, 3), ref_period_ns=REFERENCE_NS)
async def pll_acquires_on_continuous_range(dut, exponent, ref_period_ns):
    """All consumer ratios at both endpoints and an off-grid reference."""
    await acquire_and_check(dut, exponent, ref_period_ns)


@cocotb.test()
@cocotb.parametrize(exponent=(2, 3))
async def pll_acquires_at_half_raw_tick_resonance(dut, exponent):
    """Avoid bang-bang wrap alternating forever between two far phase votes."""
    ref_period_ns = {2: 273.714, 3: 541.842}[exponent]
    dev = await setup(dut, period_ns=ref_period_ns)
    pll = dut.user_project.pll
    pll.raw_clock.value = Force(0)

    async def replay_slow_ring():
        # Quantized 89.510 MHz SS routed-load PEX input. Pick its startup
        # phase from the standalone reproducer; no lock bit is forced.
        await RisingEdge(pll.pll_enable)
        await FallingEdge(dut.clk)
        await Timer(6866, unit="ps")
        while True:
            pll.raw_clock.value = Force(1)
            await Timer(5360, unit="ps")
            pll.raw_clock.value = Force(0)
            await Timer(5812, unit="ps")

    ring = cocotb.start_soon(replay_slow_ring())
    try:
        await dev.write(3, PLL_CONFIG[exponent])
        await wait_for_pll_status(dev, True)
        await assert_clock_ratio(dut, exponent, ref_period_ns)
    finally:
        ring.cancel()
        pll.raw_clock.value = Release()


@cocotb.test()
async def pll_busy_keeps_pwm_isolated(dut):
    """Hold the manager's lock input off while the legal clock acquires."""
    dev = await setup(dut, period_ns=REFERENCE_NS[1])
    await dev.write(0x10, (1 << (dev.width + dev.frac)) - 1)
    lock = dut.user_project.pll_locked
    lock.value = Force(0)
    try:
        await dev.write(3, PLL_CONFIG[3])
        assert await dev.read(1) & 0x5B == 0x40
        await dev.write(3, PLL_CONFIG[3] | 1)
        await dev.write(3, 0)
        assert await dev.read(3) == PLL_CONFIG[3]
        assert await dev.read(1) & 0x5B == 0x40
        assert not int(dut.uo_out.value) & PWM0
    finally:
        lock.value = Release()
    await wait_for_pll_status(dev, True)
    await dev.start()
    assert int(dut.uo_out.value) & PWM0
    await dev.stop()


@cocotb.test()
async def duty_overwrites_during_startup_and_held_transfer(dut):
    """Pause only PWM consumption so SPI can genuinely overwrite a busy CDC."""
    dev = await setup(dut)
    project = dut.user_project
    clock = project.pwm_clk
    period = min(16, 1 << dev.width)
    full = (1 << (dev.width + dev.frac)) - 1
    await dev.configure((period, 0))
    await FallingEdge(dut.clk)
    clock.value = Force(0)
    try:
        await dev.write(3, 1)
        assert await dev.read(3) == 1
        assert await dev.read(1) == 4  # requested EN, not yet RUNNING
        assert int(project.pending.value), "startup request was not held"
        await dev.write(4, 0)
        assert await dev.read(4) == period - 1  # startup PERIOD is ignored
        for duty in (full, 0, full):
            await dev.write(0x10, duty)
            assert await dev.read(0x10) == duty
            assert int(project.pending.value), "paused clock acknowledged a transfer"
            assert await dev.read(1) == 4  # no pending bit is exposed
    finally:
        clock.value = Release()
    await dev.start()
    await cycles(3 * period + 32)
    assert int(dut.uo_out.value) & PWM0, "latest startup duty was lost"

    # Stall the consumer after a genuine start. The first new duty occupies
    # the held transfer while subsequent host writes replace the desired duty.
    await FallingEdge(dut.clk)
    clock.value = Force(0)
    latest = (period // 2) << dev.frac if dev.width > 1 else 0
    try:
        for duty in (0, full, latest):
            await dev.write(0x10, duty)
            assert await dev.read(0x10) == duty
            assert int(project.pending.value), "held transfer unexpectedly completed"
            assert await dev.read(1) == 5
    finally:
        clock.value = Release()
    await cycles(3 * period + 32)
    samples = []
    worker = cocotb.start_soon(capture(dut, samples))
    await cycles(4 * period)
    worker.cancel()
    if latest:
        first = next(i for i in range(1, len(samples))
                     if samples[i] and not samples[i - 1])
        check_stream(samples[first:], (period, latest), dev)
        assert len(samples[first:]) >= 3 * period
    else:
        assert samples and not any(samples), "latest zero duty was lost"
    await dev.stop()


async def fail_and_recover(dut, stuck_value, before_lock, interrupt_output=False):
    exponent = 1
    ref_period_ns = REFERENCE_NS[1]
    dev = await setup(dut, period_ns=ref_period_ns)
    project = dut.user_project
    clock = project.pll.clk_pll if interrupt_output else project.pll.raw_clock
    try:
        if before_lock:
            clock.value = Force(stuck_value)
        await dev.write(3, PLL_CONFIG[exponent])
        if not before_lock:
            await wait_for_pll_status(dev, True)
            await dev.configure((1 << dev.width,
                                 (1 << (dev.width + dev.frac)) - 1))
            await dev.start()
            assert int(dut.uo_out.value) & PWM0
            update = cocotb.start_soon(dev.write(0x10, 0))
            # Fault while an actual DUTY write is in flight; CMD no longer
            # controls transfers and receipt need not wait for rollover.
            await RisingEdge(project.write_strobe)
            clock.value = Force(stuck_value)
            await update
        failed_status = await wait_for_pll_status(dev, False)
        assert failed_status & (1 << 4)
        assert failed_status & (1 << 2)
        assert not failed_status & 0x49  # not busy, reserved or running
        assert int(dut.uo_out.value) & (PWM0 | PLL_LOCKED | PLL_FAULT) == PLL_FAULT
        assert await dev.read(0) == 0x4D39  # SPI survives the failed clock
        assert await dev.read(3) == 2  # EN cleared, bypass, monitor retained
    finally:
        clock.value = Release()

    await dev.write(3, 2)
    assert await dev.read(1) & 0x14 == 0x14  # explicit bypass does not clear the fault
    await dev.write(0x10, (1 << (dev.width + dev.frac)) - 1)
    await dev.start()
    assert int(dut.uo_out.value) & PWM0
    await dev.stop()
    await dev.write(2, 2)  # the old CLEAR_ERRORS bit is now reserved
    assert await dev.read(1) & (1 << 4)
    for length in (23, 25, 40):
        await dev.transfer(2, 1, length=length)
        assert await dev.read(1) & (1 << 4)
    await dev.write(2, 1)  # only bit 0 CLEAR_ERRORS clears the sticky fault
    assert not (await dev.read(1)) & (1 << 4)
    assert await dev.read(2) == 0
    await dev.write(3, PLL_CONFIG[exponent])
    recovered = await wait_for_pll_status(dev, True)
    assert recovered & (1 << 1) and not recovered & (1 << 4)


@cocotb.test()
async def pll_stuck_low_startup_recovers(dut):
    await fail_and_recover(dut, 0, before_lock=True)


@cocotb.test()
async def pll_live_out_of_range_faults(dut):
    # The raw oscillator runs, but 100 MHz reference x8 cannot be generated.
    # Do not depend on whether the measured-frame or activity watchdog wins.
    dev = await setup(dut, period_ns=10)
    await dev.write(0x10, (1 << (dev.width + dev.frac)) - 1)
    await dev.write(3, PLL_CONFIG[3])
    status = await wait_for_pll_status(dev, False)
    assert status & 0x56 == 0x14
    assert not status & 0x09
    assert int(dut.uo_out.value) & (PWM0 | PLL_LOCKED | PLL_FAULT) == PLL_FAULT
    assert await dev.read(3) == 2  # EN cleared, monitor setting preserved
    assert await dev.read(0) == 0x4D39
    await dev.start()
    assert int(dut.uo_out.value) & PWM0
    await dev.stop()


@cocotb.test()
async def pll_stuck_high_after_lock_recovers(dut):
    await fail_and_recover(dut, 1, before_lock=False)


@cocotb.test()
async def pll_stuck_low_after_lock_recovers(dut):
    await fail_and_recover(dut, 0, before_lock=False)


@cocotb.test()
async def pll_stuck_output_while_raw_clock_runs_recovers(dut):
    await fail_and_recover(dut, 1, before_lock=False, interrupt_output=True)


@cocotb.test()
async def pll_fault_during_clock_change_overrides_host_config(dut):
    """Faults must be latched even if a host clock change began isolation."""
    dev = await setup(dut, period_ns=REFERENCE_NS[1])
    await dev.write(3, PLL_CONFIG[1])
    await wait_for_pll_status(dev, True)
    project = dut.user_project
    failed = project.pll_failed
    host_write = cocotb.start_soon(dev.write(3, PLL_CONFIG[2]))
    await RisingEdge(project.clock_busy)
    failed.value = Force(1)
    try:
        await cycles(4)
    finally:
        failed.value = Release()
    await host_write
    assert await wait_for_pll_status(dev, False) == 0x14
    assert await dev.read(3) == 2


@cocotb.test()
async def pll_hardware_bypass_while_running(dut):
    ref_period_ns = REFERENCE_NS[1]
    dev = await acquire_and_check(dut, 1, ref_period_ns)
    await dev.configure((min(32, 1 << dev.width),
                         (1 << (dev.width + dev.frac)) - 1))
    await dev.start()
    assert int(dut.uo_out.value) & PWM0
    dev.force_bypass(True)
    await cycles(8)
    assert not int(dut.uo_out.value) & (PWM0 | PLL_LOCKED | PLL_FAULT)
    assert await dev.read(1) == 0x84
    assert await dev.read(3) == 2
    # Hardware bypass must override even an illegal host PLL request.
    await dev.write(3, PLL_CONFIG[1])
    assert await dev.read(3) == 2
    assert await dev.read(1) == 0x84
    await assert_clock_ratio(dut, 0, ref_period_ns)
    await dev.start()
    assert int(dut.uo_out.value) & PWM0
    await dev.stop()
    dev.force_bypass(False)
    await cycles(8)
    assert await dev.read(1) == 4
    await dev.write(3, PLL_CONFIG[1])
    await wait_for_pll_status(dev, True)
