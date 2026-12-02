# SPDX-License-Identifier: Apache-2.0
"""PLL integration tests using the external SPI and clock-monitor pins."""
import cocotb
from cocotb.handle import Force, Release
from cocotb.triggers import FallingEdge, RisingEdge, ValueChange, Timer

from test import setup, cycles


PLL_PERIOD_NS = 2 * (0.6 + 4 * 2.36 + 8 * 1.295)
PLL_CONFIG = {1: 0x12, 2: 0x14, 3: 0x16}  # x2/x4/x8, clock monitor enabled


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


async def count_rising_edges(signal, count, mask=4):
    previous = int(signal.value) & mask
    while True:
        await ValueChange(signal)
        current = int(signal.value) & mask
        if current and not previous:
            count[0] += 1
        previous = current


async def assert_clock_ratio(dut, exponent, ref_period_ns):
    count = [0]
    watcher = cocotb.start_soon(count_rising_edges(dut.uo_out, count))
    # The RTL lock window is +/- half a reference period. Endpoint phase can
    # differ by one full reference period. This longer observation enforces
    # a tighter average-frequency bound than one edge over just 64 cycles.
    reference_cycles = 1024
    await Timer(ref_period_ns * reference_cycles, unit="ns")
    watcher.cancel()
    expected = (1 << exponent) * reference_cycles
    assert abs(count[0] - expected) <= (1 << exponent) + 1, (
        f"PLL monitor edges={count[0]}, expected {expected} for x{1 << exponent}"
    )


async def acquire_and_check(dut, exponent, ref_period_ns):
    dev = await setup(dut, period_ns=ref_period_ns)
    caps = await dev.read(6)
    assert caps & (1 << 17)
    assert ((caps >> 14) & 7) >= exponent
    await dev.write(3, PLL_CONFIG[exponent])
    status = await wait_for_pll_status(dev, True)
    assert status & (1 << 1)
    assert not status & ((1 << 2) | (1 << 4) | (1 << 6))
    assert int(dut.uo_out.value) & 0x12 == 0x02  # dedicated lock/fault pins
    await assert_clock_ratio(dut, exponent, ref_period_ns)
    await dev.configure((4, 0, 2 << dev.frac, 0))
    await dev.start()
    count = [0]
    watcher = cocotb.start_soon(count_rising_edges(dut.uo_out, count, mask=1))
    await Timer(ref_period_ns * 128, unit="ns")
    watcher.cancel()
    assert abs(count[0] - ((1 << exponent) * 32)) <= 1
    assert await dev.read(1) & 0x17 == 0x03
    await dev.stop()
    return dev

@cocotb.test()
async def pll_x2_nominal(dut):
    exponent = 1
    ref_period_ns = PLL_PERIOD_NS * (1 << exponent)
    await acquire_and_check(dut, exponent, ref_period_ns)


@cocotb.test()
async def pll_x4_nominal(dut):
    exponent = 2
    ref_period_ns = PLL_PERIOD_NS * (1 << exponent)
    await acquire_and_check(dut, exponent, ref_period_ns)


@cocotb.test()
async def pll_x8_nominal(dut):
    exponent = 3
    ref_period_ns = PLL_PERIOD_NS * (1 << exponent)
    await acquire_and_check(dut, exponent, ref_period_ns)

@cocotb.test()
async def pll_phase_sampler_uses_one_settled_pair(dut):
    """PFD reset overlap means the edges paired and requests no tap move."""
    await setup(dut)
    pll = dut.user_project.pll
    up, down, tune = pll.pfd_up, pll.pfd_down, pll.tune_word

    async def sample():
        await FallingEdge(dut.clk)
        await Timer(1, unit="ns")
        return tuple(int(signal.value) for signal in
                     (pll.phase_window_good, pll.phase_lag, pll.phase_lead))

    good, unmatched, lag, lead = (1, 0, 0), (0, 0, 0), (0, 1, 0), (0, 0, 1)
    up.value = Force(0)
    down.value = Force(0)
    tune.value = Force(8)
    try:
        assert await sample() == good
        previous = good
        for raw_up, raw_down, expected in (
            (1, 1, good), (1, 0, lag), (0, 1, lead), (0, 0, good)
        ):
            up.value = Force(raw_up)
            down.value = Force(raw_down)
            assert await sample() == previous
            assert await sample() == expected
            previous = expected

        for raw_up, raw_down, rail in ((1, 0, 0), (0, 1, 15)):
            up.value = Force(raw_up)
            down.value = Force(raw_down)
            tune.value = Force(rail)
            await sample()
            assert await sample() == unmatched
    finally:
        up.value = Release()
        down.value = Release()
        tune.value = Release()


@cocotb.test()
async def pll_off_grid_phase_correction(dut):
    """An off-grid target changes taps through the guarded Gray crossing."""
    pll = dut.user_project.pll

    async def capture_taps(signal, words, output_levels=None):
        await RisingEdge(pll.pll_enable)
        words.append(int(signal.value))
        while True:
            await ValueChange(signal)
            words.append(int(signal.value))
            if output_levels is not None:
                output_levels.append(int(pll.dco.sim_clock.value))

    source, active, update_levels = [], [], []
    source_task = cocotb.start_soon(capture_taps(pll.tune_gray, source))
    active_task = cocotb.start_soon(
        capture_taps(pll.dco.tune_active, active, update_levels)
    )
    exponent = 2
    ref_period_ns = PLL_PERIOD_NS * (1 << exponent) * 0.93
    try:
        await acquire_and_check(dut, exponent, ref_period_ns)
    finally:
        source_task.cancel()
        active_task.cancel()

    gray_taps = [tap ^ (tap >> 1) for tap in range(16)]
    assert active[:2] == [gray_taps[8], gray_taps[7]]
    assert not any(update_levels), "active taps must switch after oscillator falling edges"
    assert active == source[:len(active)]
    assert len(source) - len(active) <= 1
    for previous, current in zip(source, source[1:]):
        assert abs(gray_taps.index(previous) - gray_taps.index(current)) == 1


async def fail_and_recover(dut, stuck_value, before_lock):
    exponent = 1
    ref_period_ns = PLL_PERIOD_NS * (1 << exponent)
    dev = await setup(dut, period_ns=ref_period_ns)
    oscillator = dut.user_project.pll.dco.sim_clock
    if before_lock:
        oscillator.value = Force(stuck_value)
    await dev.write(3, PLL_CONFIG[exponent])
    if before_lock:
        failed_status = await wait_for_pll_status(dev, False)
    else:
        await wait_for_pll_status(dev, True)
        await dev.configure((1 << dev.width, dev.frac, 0, 1))
        await dev.start()
        assert int(dut.uo_out.value) & 1 == 1
        await dev.write(5, 0)
        await dev.write(2, 4)
        oscillator.value = Force(stuck_value)
        failed_status = await wait_for_pll_status(dev, False)
    assert failed_status & (1 << 4)
    assert failed_status & (1 << 2)  # reference source recovered
    assert not failed_status & (1 << 6)
    assert not failed_status & 0x09
    assert int(dut.uo_out.value) & 0x1B == 0x10  # fault; PWM/lock/pending low
    assert await dev.read(0) == 0x50574D38  # SPI survives a failed PWM clock

    oscillator.value = Release()
    await dev.write(3, 1)  # explicit bypass clears acquisition state
    await wait_for_pll_status(dev, False)
    # Prove reference-clock PWM works before retrying the PLL.
    await dev.write(5, 1)
    await dev.start()
    assert int(dut.uo_out.value) & 1 == 1
    await dev.stop()
    await dev.write(2, 8)  # sticky fault is cleared only by CLEAR_ERRORS
    await dev.write(3, PLL_CONFIG[exponent])  # a fresh request reacquires
    recovered = await wait_for_pll_status(dev, True)
    assert recovered & (1 << 1)
    assert not recovered & (1 << 4)


@cocotb.test()
async def pll_stuck_low_startup_recovers(dut):
    await fail_and_recover(dut, 0, before_lock=True)


@cocotb.test()
async def pll_live_out_of_range_times_out(dut):
    # The model cannot generate the requested 100 MHz. Activity continues,
    # so recovery must use the acquisition watchdog, not the missing-edge test.
    dev = await setup(dut, period_ns=20)
    await dev.write(5, 1)
    await dev.write(3, PLL_CONFIG[1])
    # Deliberately violate CLOCK_BUSY: neither action may defeat isolation
    # or prevent the already-running acquisition watchdog from recovering.
    await dev.write(2, 1)
    await cycles(8)
    assert not int(dut.uo_out.value) & 9  # no PWM output or pending transfer
    await dev.write(3, 1)
    await cycles(2048)
    assert await dev.read(1) & 0x5B == 0x40  # busy, unlocked, still isolated
    await cycles(2048)
    status = await dev.read(1)
    assert status & 0x56 == 0x14  # watchdog fault, recovered bypass, not busy/locked
    assert not status & 0x09
    assert int(dut.uo_out.value) & 0x1B == 0x10
    assert await dev.read(3) == 0x11  # bypass with monitor setting preserved
    assert await dev.read(0) == 0x50574D38
    await dev.start()
    assert int(dut.uo_out.value) & 1 == 1
    await dev.stop()


@cocotb.test()
async def pll_stuck_high_after_lock_recovers(dut):
    await fail_and_recover(dut, 1, before_lock=False)
@cocotb.test()
async def pll_stuck_low_after_lock_recovers(dut):
    await fail_and_recover(dut, 0, before_lock=False)


@cocotb.test()
async def pll_fault_during_clock_change_overrides_host_config(dut):
    """Faults must be latched even if a host clock change began isolation."""
    dev = await setup(dut, period_ns=PLL_PERIOD_NS * 2)
    await dev.write(3, PLL_CONFIG[1])
    await wait_for_pll_status(dev, True)
    project = dut.user_project
    failed = project.pll.failed_state
    host_write = cocotb.start_soon(dev.write(3, PLL_CONFIG[1]))
    await RisingEdge(project.clock_busy)
    failed.value = Force(1)
    try:
        await cycles(4)
    finally:
        failed.value = Release()
    await host_write
    assert await wait_for_pll_status(dev, False) == 0x14
    assert await dev.read(3) == 0x11


@cocotb.test()
async def pll_hardware_bypass_while_running(dut):
    ref_period_ns = PLL_PERIOD_NS * 2
    dev = await acquire_and_check(dut, 1, ref_period_ns)
    await dev.configure((32, 0, 0, 1))
    await dev.start()
    assert int(dut.uo_out.value) & 1 == 1
    dev.ui |= 8
    dev.pins()
    await cycles(8)
    assert int(dut.uo_out.value) & 0x1B == 0
    assert await dev.read(1) == 0x84
    assert await dev.read(3) == 0x11
    # Hardware bypass must override even an illegal host PLL request.
    await dev.write(3, PLL_CONFIG[1])
    assert await dev.read(3) == 0x11
    assert await dev.read(1) == 0x84
    await assert_clock_ratio(dut, 0, ref_period_ns)
    await dev.start()
    assert int(dut.uo_out.value) & 1 == 1
    await dev.stop()
    dev.ui &= ~8
    dev.pins()
    await cycles(8)
    assert await dev.read(1) == 4
    await dev.write(3, PLL_CONFIG[1])
    await wait_for_pll_status(dev, True)
