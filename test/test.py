# SPDX-License-Identifier: Apache-2.0
"""External-pin tests; no RTL hierarchy or implementation-timing assumptions."""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer


REF_PERIOD_NS = 250


async def cycles(count):
    await Timer(REF_PERIOD_NS * count, unit="ns")


class Device:
    def __init__(self, dut):
        self.dut = dut
        self.ui = 4

    def pins(self):
        self.dut.ui_in.value = self.ui

    async def transfer(self, address, data=0, read=False, length=40):
        word = (int(read) << 39) | (address << 32) | data
        self.ui = (self.ui | 4) & ~3
        self.pins()
        await cycles(4)
        self.ui &= ~4
        self.pins()
        answer = 0
        for index in range(length):
            bit = (word >> (39 - index)) & 1 if index < 40 else 0
            self.ui = (self.ui & ~2) | (bit << 1)
            self.pins()
            await cycles(8)
            self.ui |= 1
            self.pins()
            assert int(self.dut.uio_oe.value) == 1
            if 8 <= index < 40:
                answer = (answer << 1) | (int(self.dut.uio_out.value) & 1)
            await cycles(8)
            self.ui &= ~1
            self.pins()
        await cycles(4)
        self.ui |= 4
        self.pins()
        await cycles(8)
        assert int(self.dut.uio_oe.value) == 0
        assert int(self.dut.uio_out.value) & 0xFE == 0
        return answer

    async def write(self, address, data):
        await self.transfer(address, data)

    async def read(self, address):
        return await self.transfer(address, read=True)

    async def start(self):
        await self.write(2, 1)
        for _ in range(8):
            status = await self.read(1)
            if status & 1 and not status & 8:
                return
        raise AssertionError("START acknowledgement did not return")

    async def stop(self):
        await self.write(2, 2)
        assert int(self.dut.uo_out.value) & 9 == 0  # PWM and pending

    async def configure(self, config, exponent=0):
        period, depth, duty, full = config
        await self.write(4, period - 1)
        await self.write(7, depth)
        await self.write(5, full)
        await self.write(8, exponent)
        await self.write(0x10, duty)

async def setup(dut, period_ns=250):
    global REF_PERIOD_NS
    REF_PERIOD_NS = period_ns
    dut.ena.value = 1
    dut.rst_n.value = 0
    dut.ui_in.value = 4
    dut.uio_in.value = 0
    cocotb.start_soon(Clock(dut.clk, period_ns, unit="ns").start())
    await Timer(1, unit="ns")
    await cycles(8)
    assert int(dut.uo_out.value) == 0
    dut.rst_n.value = 1
    await cycles(8)
    device = Device(dut)
    caps = await device.read(6)
    device.width = caps & 63
    device.frac = (caps >> 6) & 15
    device.divider = bool(caps & (1 << 18))
    device.pll = bool(caps & (1 << 17))
    device.max_mult = (caps >> 14) & 7
    assert caps == (device.width | (device.frac << 6)
                    | (1 << 10) | (device.max_mult << 14)
                    | (int(device.pll) << 17) | (int(device.divider) << 18))
    return device


async def capture(dut, samples):
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        samples.append(int(dut.uo_out.value) & 1)


async def capture_with_pending(dut, samples):
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        samples.append((int(dut.uo_out.value) & 1, (int(dut.uo_out.value) >> 3) & 1))

def expected(config, frac_width, elapsed, exponent=0, phase_offset=0):
    period, depth, duty, full = config
    ticks = elapsed >> exponent
    phase, counter = divmod(ticks, period)
    phase += phase_offset
    threshold = 0
    for bit in range(depth):
        threshold |= ((phase >> bit) & 1) << (depth - bit - 1)
    integer = duty >> frac_width
    fraction = duty & ((1 << frac_width) - 1)
    extra = bool(depth and (fraction >> (frac_width - depth)) > threshold)
    return int(bool(full) or counter < integer + extra)


def check_stream(samples, config, frac, exponent=0, phase_offset=0):
    for elapsed, sample in enumerate(samples):
        actual = sample[0] if isinstance(sample, tuple) else sample
        want = expected(config, frac, elapsed, exponent, phase_offset)
        assert actual == want, (
            f"cycle={elapsed} got={actual:#04x} expected={want:#04x} "
            f"config={config} q={exponent} phase={phase_offset}"
        )


@cocotb.test()
async def spi_registers_and_reset(dut):
    dev = await setup(dut)
    assert await dev.read(0) == 0x50574D38
    assert await dev.read(1) == 4
    assert await dev.read(3) == 1
    reset_period = min(255, (1 << dev.width) - 1)
    assert await dev.read(4) == reset_period
    for address in (2, 5, 7, 8, 9, 15, 0x18, 0x7F):
        assert await dev.read(address) == 0
    for address in range(0x10, 0x18):
        assert await dev.read(address) == 0
    value = min(3, (1 << dev.width) - 1)
    for length in (0, 7, 39, 41, 104):
        await dev.transfer(4, value, length=length)
        assert await dev.read(4) == reset_period
    await dev.write(4, value)
    assert await dev.read(4) == value
    mask = (1 << (dev.width + dev.frac)) - 1
    await dev.write(0x10, 0xFFFFFFFF)
    assert await dev.read(0x10) == mask
    for address in range(0x11, 0x18):
        await dev.write(address, 0xFFFFFFFF)
        assert await dev.read(address) == 0
    await dev.write(5, 0xFF)
    assert await dev.read(5) == 1
    await dev.write(5, 0xFE)
    assert await dev.read(5) == 0
    await dev.write(3, 0x11)
    assert not (await dev.read(1)) & 0x40
    for _ in range(3):
        await RisingEdge(dut.clk)
        await Timer(REF_PERIOD_NS / 4, unit="ns")
        assert int(dut.uo_out.value) & 4
        await FallingEdge(dut.clk)
        await Timer(REF_PERIOD_NS / 4, unit="ns")
        assert not int(dut.uo_out.value) & 4
    await dev.write(3, 1)
    assert not int(dut.uo_out.value) & 4
    # Abort a selected transaction with reset, then prove no stale write survives.
    dev.ui &= ~4
    dev.pins()
    await cycles(8)
    dut.rst_n.value = 0
    await Timer(8, unit="ns")  # asynchronous isolation response budget
    assert int(dut.uo_out.value) == 0
    assert int(dut.uio_out.value) == 0
    assert int(dut.uio_oe.value) == 0
    dev.ui = 4
    dev.pins()
    await cycles(4)
    dut.rst_n.value = 1
    await cycles(8)
    assert await dev.read(4) == reset_period
    assert await dev.read(0x10) == 0


@cocotb.test()
async def pwm_dither_and_tick_lengths(dut):
    dev = await setup(dut)
    f = dev.frac
    period = min(8, 1 << dev.width)
    duty_values = [(1 << f) | fraction for fraction in range(1 << f)]
    cases = [(depth, 0) for depth in range(f + 1)]
    if dev.divider:
        cases += [(f, exponent) for exponent in range(1, 8)]
    for duty in duty_values:
        for depth, exponent in cases:
            config = (period, depth, duty, 0)
            await dev.configure(config, exponent)
            samples = []
            worker = cocotb.start_soon(capture(dut, samples))
            await dev.start()
            count = period * (1 << depth) * (1 << exponent)
            await cycles(count + 8)
            worker.cancel()
            # An integer tick marks phase zero on the PWM output.
            first = next(i for i, value in enumerate(samples) if value & 1)
            check_stream(samples[first:first + count], config, f, exponent)
            assert len(samples[first:first + count]) == count
            assert await dev.read(1) == 5
            await dev.stop()
    # A nonzero pure fraction emits its first tick at phase zero, then must
    # preserve every empty period in the complete dither sequence.
    if f:
        for fraction in sorted({1, 1 << (f - 1), (1 << f) - 1}):
            config = (period, f, fraction, 0)
            await dev.configure(config)
            samples = []
            worker = cocotb.start_soon(capture(dut, samples))
            await dev.start()
            count = period * (1 << f)
            await cycles(count + 8)
            worker.cancel()
            first = next(i for i, value in enumerate(samples) if value & 1)
            check_stream(samples[first:first + count], config, f)
            assert len(samples[first:first + count]) == count
            await dev.stop()
    # A one-tick period exercises saturation at every boundary.
    config = (1, f, 1 << f, 0)
    await dev.configure(config)
    samples = []
    worker = cocotb.start_soon(capture(dut, samples))
    await dev.start()
    await cycles((1 << f) + 8)
    worker.cancel()
    first = next(i for i, value in enumerate(samples) if value & 1)
    check_stream(samples[first:], config, f)
    await dev.stop()
    # Exercise the terminal rollover itself, not merely duties above a small P.
    if dev.width <= 16:
        config = (1 << dev.width, f, 1 << f, 0)
        await dev.configure(config)
        samples = []
        worker = cocotb.start_soon(capture(dut, samples))
        await dev.start()
        await cycles(2 * config[0] + 8)
        worker.cancel()
        first = next(i for i, value in enumerate(samples) if value & 1)
        check_stream(samples[first:], config, f)
        await dev.stop()


@cocotb.test()
async def atomic_commit_and_phase_continuity(dut):
    dev = await setup(dut)
    f = dev.frac
    period = min(256, 1 << dev.width)
    fraction = (1 << max(0, f - 2)) if f else 0
    old = (period, f, (1 << f) | fraction, 0)
    new = (max(1, period - 1), max(0, f - 1),
           (1 << f) | ((1 << f) - 1), 0)
    await dev.configure(old)
    samples = []
    worker = cocotb.start_soon(capture_with_pending(dut, samples))
    await dev.start()
    assert await dev.read(1) == 5
    # Writes change only shadow state until the boundary commit.
    await dev.write(4, new[0] - 1)
    await dev.write(7, new[1])
    await dev.write(5, new[3])
    await dev.write(0x10, new[2])
    commit_index = len(samples)
    await dev.write(2, 4)
    await cycles(period * 2 + new[0] * max(4, 1 << new[1]) + 8)
    worker.cancel()
    edges = [i for i, sample in enumerate(samples)
             if sample[0] & 1 and (i == 0 or not samples[i - 1][0] & 1)]
    first = edges[0]
    pending = next(i for i in range(commit_index, len(samples)) if samples[i][1])
    # Acknowledgement crosses back after the actual boundary; it is not an
    # application timestamp. Identify the new period from external PWM edges.
    if new[0] == 1:
        # A one-tick period saturates the marker continuously high. Its last
        # rising edge, not an impossible pair of one-cycle-spaced edges,
        # identifies application of the new configuration.
        applied = edges[-1]
        assert applied > pending
    else:
        applied = next(a for a, b in zip(edges, edges[1:])
                       if a > pending and b - a == new[0])
    completed = next(i for i in range(applied, len(samples)) if not samples[i][1])
    assert completed - applied <= 8
    assert all(sample[1] for sample in samples[pending:applied + 1])
    old_cycles = applied - first
    assert old_cycles > 0 and old_cycles % period == 0
    check_stream([sample[0] for sample in samples[first:applied]], old, f)
    check_stream([sample[0] for sample in samples[applied:]], new, f,
                 phase_offset=old_cycles // period)
    assert await dev.read(1) == 5
    await dev.stop()


@cocotb.test()
async def cancellation_bypass_and_disable(dut):
    dev = await setup(dut)
    period = min(65536, 1 << dev.width)
    exponent = 7 if dev.divider else 0
    config = (period, dev.frac, 0, 1)
    await dev.configure(config, exponent)
    await dev.start()
    assert int(dut.uo_out.value) == 1
    await dev.write(5, 0)
    await dev.write(2, 4)
    if period * (1 << exponent) > 4096:
        assert int(dut.uo_out.value) & 8
    await dev.stop()
    assert await dev.read(5) == 0
    await dev.start()
    assert int(dut.uo_out.value) == 0
    await dev.write(5, 1)
    await dev.write(2, 4)
    dev.ui |= 8
    dev.pins()
    await cycles(8)
    assert int(dut.uo_out.value) == 0
    assert await dev.read(1) == 0x84
    assert await dev.read(5) == 1
    await dev.start()
    assert int(dut.uo_out.value) == 1
    assert await dev.read(1) == 0x85
    await dev.write(5, 0)
    await dev.write(2, 4)
    if period * (1 << exponent) > 4096:
        assert int(dut.uo_out.value) & 8
    # Disable asynchronously, even with a selected SPI transaction.
    dev.ui &= ~4
    dev.pins()
    await cycles(4)
    dut.ena.value = 0
    await Timer(8, unit="ns")  # asynchronous isolation response budget
    assert int(dut.uo_out.value) == 0
    assert int(dut.uio_out.value) == 0
    assert int(dut.uio_oe.value) == 0
    dev.ui = 4
    dev.pins()
    await cycles(4)
    dut.ena.value = 1
    await cycles(8)
    assert await dev.read(1) == 4
    assert await dev.read(4) == min(255, (1 << dev.width) - 1)
    assert await dev.read(5) == 0
    assert await dev.read(0x10) == 0
    await dev.start()
    assert int(dut.uo_out.value) == 0
