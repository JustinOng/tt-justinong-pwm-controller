# SPDX-License-Identifier: Apache-2.0
"""External-pin tests; no RTL hierarchy or implementation-timing assumptions."""

import os
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer


REF_PERIOD_NS = 250
SPI_CS_N = 1 << 0
SPI_MOSI = 1 << 1
SPI_MISO = 1 << 2
SPI_SCLK = 1 << 3
SPI_GUARD_CYCLES = 4
SPI_HALF_CYCLES = 8
SPI_FRAME_CYCLES = 2 * SPI_GUARD_CYCLES + (2 * 24 + 1) * SPI_HALF_CYCLES

PWM0 = 1 << 0
PLL_LOCKED = 1 << 1
PLL_FAULT = 1 << 2
CLK_MON = 1 << 3
STATUS_RESERVED = 1 << 3


async def cycles(count):
    await Timer(REF_PERIOD_NS * count, unit="ns")


class Device:
    def __init__(self, dut):
        self.dut = dut
        self.spi = SPI_CS_N

    def drive_spi(self, pins):
        self.spi = pins
        self.dut.uio_in.value = pins

    def force_bypass(self, enabled):
        self.dut.ui_in.value = int(enabled)

    async def transfer(self, address, data=0, read=False, length=24):
        word = (int(read) << 23) | (address << 16) | (data & 0xFFFF)
        self.drive_spi((self.spi | SPI_CS_N) & ~(SPI_MOSI | SPI_SCLK))
        await cycles(SPI_GUARD_CYCLES)
        self.drive_spi(self.spi & ~SPI_CS_N)
        answer = 0
        for index in range(length):
            bit = (word >> (23 - index)) & 1 if index < 24 else 0
            self.drive_spi((self.spi & ~SPI_MOSI) | (SPI_MOSI if bit else 0))
            await cycles(SPI_HALF_CYCLES)
            self.drive_spi(self.spi | SPI_SCLK)
            assert int(self.dut.uio_oe.value) == SPI_MISO
            data_pins = int(self.dut.uio_out.value)
            assert not data_pins & ~SPI_MISO
            if 8 <= index < 24:
                answer = (answer << 1) | int(bool(data_pins & SPI_MISO))
            await cycles(SPI_HALF_CYCLES)
            self.drive_spi(self.spi & ~SPI_SCLK)
        await cycles(SPI_GUARD_CYCLES)
        self.drive_spi(self.spi | SPI_CS_N)
        await cycles(SPI_HALF_CYCLES)
        assert int(self.dut.uio_oe.value) == 0
        assert not int(self.dut.uio_out.value) & ~SPI_MISO
        assert not int(self.dut.uo_out.value) & 0xF0
        return answer

    async def write(self, address, data):
        await self.transfer(address, data)

    async def read(self, address):
        answer = await self.transfer(address, read=True)
        if address == 1:
            assert not answer & STATUS_RESERVED, f"reserved STATUS[3] set: {answer:#x}"
        return answer

    async def start(self):
        await self.write(3, (await self.read(3)) | 1)
        for _ in range(8):
            if await self.read(1) & 1:
                return
        raise AssertionError("EN acknowledgement did not return")

    async def stop(self):
        await self.write(3, (await self.read(3)) & ~1)
        assert not int(self.dut.uo_out.value) & PWM0
        assert not (await self.read(1)) & 1

    async def configure(self, config):
        period, duty = config
        await self.write(4, period - 1)
        await self.write(0x10, duty)


async def setup(dut, period_ns=250):
    global REF_PERIOD_NS
    REF_PERIOD_NS = period_ns
    dut.ena.value = 1
    dut.rst_n.value = 0
    dut.ui_in.value = 0
    dut.uio_in.value = 0  # MISO must be disabled in reset even when CS_N is low.
    cocotb.start_soon(Clock(dut.clk, period_ns, unit="ns").start())
    await Timer(1, unit="ns")
    await cycles(8)
    assert int(dut.uo_out.value) == 0
    assert int(dut.uio_out.value) == 0
    assert int(dut.uio_oe.value) == 0
    dut.uio_in.value = SPI_CS_N
    dut.rst_n.value = 1
    await cycles(8)
    device = Device(dut)
    device.width = int(os.environ.get("PWM_WIDTH", "12"))
    device.frac = int(os.environ.get("FRAC_WIDTH", "3"))
    return device


async def capture(dut, samples):
    while True:
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        samples.append(int(bool(int(dut.uo_out.value) & PWM0)))


def expected(config, width, frac_width, elapsed, phase_offset=0):
    period, duty = config
    phase, counter = divmod(elapsed, period)
    phase += phase_offset
    threshold = 0
    for bit in range(frac_width):
        threshold |= ((phase >> bit) & 1) << (frac_width - bit - 1)
    integer = duty >> frac_width
    fraction = duty & ((1 << frac_width) - 1)
    extra = fraction > threshold
    return int(duty == (1 << (width + frac_width)) - 1 or counter < integer + extra)


def check_stream(samples, config, dev, phase_offset=0):
    for elapsed, actual in enumerate(samples):
        want = expected(config, dev.width, dev.frac, elapsed, phase_offset)
        assert actual == want, (
            f"cycle={elapsed} got={actual} expected={want} "
            f"config={config} phase={phase_offset}"
        )


@cocotb.test()
async def spi_registers_and_reset(dut):
    dev = await setup(dut)
    assert await dev.read(0) == 0x4D39
    assert await dev.read(1) == 4
    # Exercise ignored input pads during both command and data.
    dut.ui_in.value = 0xFE
    dev.drive_spi(SPI_CS_N | 0xF0 | SPI_MISO)
    assert await dev.read(0) == 0x4D39
    assert await dev.read(1) == 4
    dut.ui_in.value = 0
    dev.drive_spi(SPI_CS_N)
    assert await dev.read(3) == 0
    reset_period = min(255, (1 << dev.width) - 1)
    assert await dev.read(4) == reset_period
    for address in (2, 5, 6, 7, 8, 9, 15, 0x18, 0x7F):
        assert await dev.read(address) == 0
    for address in range(0x10, 0x18):
        assert await dev.read(address) == 0
    value = reset_period ^ 1
    # A write takes effect only at CS release after exactly 24 rising edges.
    # Old 40-edge frames, an extra edge, and a missing last edge all abort.
    for length in (0, 7, 8, 23, 25, 40, 104):
        await dev.transfer(4, value, length=length)
        assert await dev.read(4) == reset_period
    await dev.write(4, value)
    assert await dev.read(4) == value
    mask = (1 << (dev.width + dev.frac)) - 1
    for length in (23, 25, 40):
        await dev.transfer(0x10, mask, length=length)
        assert await dev.read(0x10) == 0
    await dev.write(0x10, 0xFFFF)
    assert await dev.read(0x10) == mask
    for address in (*range(0x11, 0x18), 5, 6, 7, 8):
        await dev.write(address, 0xFFFF)
        assert await dev.read(address) == 0
    await dev.write(2, 0xFFFF)
    assert await dev.read(2) == 0
    assert await dev.read(1) == 4  # CLEAR_ERRORS never starts PWM
    # Clock changes and EN rising must remain separate writes.
    await dev.write(3, 3)
    assert await dev.read(3) == 0
    assert await dev.read(1) == 4
    await dev.write(3, 2)
    assert await dev.read(3) == 2
    assert not (await dev.read(1)) & 0x40
    for _ in range(3):
        await RisingEdge(dut.clk)
        await Timer(REF_PERIOD_NS / 4, unit="ns")
        assert int(dut.uo_out.value) & CLK_MON
        await FallingEdge(dut.clk)
        await Timer(REF_PERIOD_NS / 4, unit="ns")
        assert not int(dut.uo_out.value) & CLK_MON
    await dev.write(3, 0)
    assert not int(dut.uo_out.value) & CLK_MON
    # Abort a selected transaction with reset; no stale write may survive.
    dev.drive_spi(dev.spi & ~SPI_CS_N)
    await cycles(8)
    assert int(dut.uio_oe.value) == SPI_MISO
    dut.rst_n.value = 0
    await Timer(8, unit="ns")
    assert int(dut.uo_out.value) == 0
    assert int(dut.uio_out.value) == 0
    assert int(dut.uio_oe.value) == 0
    dev.drive_spi(SPI_CS_N)
    await cycles(4)
    dut.rst_n.value = 1
    await cycles(8)
    assert await dev.read(4) == reset_period
    assert await dev.read(0x10) == 0


@cocotb.test()
async def pwm_fixed_fraction_and_tick_lengths(dut):
    dev = await setup(dut)
    f = dev.frac
    period = min(8, 1 << dev.width)
    # Every fractional bit always contributes; there is no depth control.
    duties = [(1 << f) | fraction for fraction in range(1 << f)]
    if f:
        duties += sorted({1, 1 << (f - 1), (1 << f) - 1})
    for duty in duties:
        config = (period, duty)
        await dev.configure(config)
        samples = []
        worker = cocotb.start_soon(capture(dut, samples))
        await dev.start()
        count = period * (1 << f)
        await cycles(count + 8)
        worker.cancel()
        first = samples.index(1)
        check_stream(samples[first:first + count], config, dev)
        assert len(samples[first:first + count]) == count
        assert await dev.read(1) == 5
        await dev.stop()
    for period in (1, 1 << dev.width):
        config = (period, 1 << f)
        await dev.configure(config)
        samples = []
        worker = cocotb.start_soon(capture(dut, samples))
        await dev.start()
        await cycles(2 * period + 8)
        worker.cancel()
        first = samples.index(1)
        check_stream(samples[first:], config, dev)
        await dev.stop()
    # All implemented bits set is full-on even at the largest period.
    period = 1 << dev.width
    full = (1 << (dev.width + f)) - 1
    await dev.configure((period, full))
    await dev.start()
    samples = []
    worker = cocotb.start_soon(capture(dut, samples))
    await cycles(2 * period + 8)
    worker.cancel()
    assert samples and all(samples)
    await dev.write(0x10, 0)
    await cycles(2 * period + 16)
    assert not int(dut.uo_out.value) & PWM0
    await dev.write(0x10, full)
    await cycles(2 * period + 16)
    samples = []
    worker = cocotb.start_soon(capture(dut, samples))
    await cycles(period + 8)
    worker.cancel()
    assert samples and all(samples)
    await dev.stop()


@cocotb.test()
async def automatic_duty_updates_and_phase_continuity(dut):
    dev = await setup(dut)
    f = dev.frac
    period = 1 << dev.width
    fraction_mask = (1 << f) - 1
    old = (max(1, period // 8) << f) | (fraction_mask // 3)
    middle = (max(1, period // 2) << f) | (fraction_mask ^ (fraction_mask // 3))
    latest = (max(1, period // 4) << f) | (fraction_mask // 2)
    if dev.width == 1:
        old = (1 << (dev.width + f)) - 1
        latest = 0
    await dev.configure((period, old))
    samples = []
    worker = cocotb.start_soon(capture(dut, samples))
    await dev.start()
    first = samples.index(1)
    # On wide profiles, finish all overwrites before the same rollover:
    # the core has received an update but has not applied it yet, and the
    # host replaces it twice. No STATUS polling or command is needed.
    if period > 4 * SPI_FRAME_CYCLES + 64:
        delay = (first + 32 - len(samples)) % period
        if delay:
            await cycles(delay)
    before_writes = len(samples)
    await dev.write(0x10, middle)
    await dev.write(0x10, old)
    await dev.write(0x10, latest)
    writes_done = len(samples)
    assert await dev.read(0x10) == latest
    assert await dev.read(1) == 5  # no host-visible pending state
    # PERIOD changes are ignored while enabled, not queued for a later commit.
    await dev.write(4, max(0, period // 2 - 1))
    assert await dev.read(4) == period - 1
    # Removed DITHER_CONFIG and command bits cannot affect the waveform.
    await dev.write(7, 0xFFFF)
    assert await dev.read(7) == 0
    await dev.write(2, 0xFFFE)
    await dev.write(2, 1)  # CLEAR_ERRORS must not restart PWM or reset phase
    await dev.write(3, 0xFFF1)  # unchanged EN, reserved bits ignored
    assert await dev.read(3) == 1
    # Running clock/monitor changes, even combined with STOP, are rejected.
    await dev.write(3, 2)
    assert await dev.read(3) == 1
    assert await dev.read(1) == 5
    await cycles(period * (4 + (1 << f)))
    worker.cancel()
    # Every complete period must use one whole received duty and the original
    # dither phase. A torn bus, shortened pulse, restarted counter, or phase
    # reset cannot be hidden by checking only the eventual output.
    last_period = (len(samples) - first) // period
    for phase in range(last_period):
        begin = first + phase * period
        actual = samples[begin:begin + period]
        choices = (old,) if begin + period <= before_writes else (old, middle, latest)
        if begin >= writes_done + 3 * period:
            choices = (latest,)
        assert any(
            actual == [expected((period, duty), dev.width, f, tick, phase)
                       for tick in range(period)]
            for duty in choices
        ), f"torn/midperiod duty or phase reset at PWM period {phase}"
    assert last_period >= 4 + (1 << f)
    await dev.stop()
    assert await dev.read(4) == period - 1
    # A stopped PERIOD write is accepted, and the latest stopped duty is used
    # by a fresh start without requiring an apply command.
    next_period = max(1, period // 2)
    await dev.write(4, next_period - 1)
    assert await dev.read(4) == next_period - 1
    await dev.write(0x10, old)
    await dev.write(0x10, 0)
    samples = []
    worker = cocotb.start_soon(capture(dut, samples))
    await dev.start()
    await cycles(2 * next_period + 8)
    worker.cancel()
    assert samples and not any(samples), "stopped duty was not used at startup"
    await dev.stop()


@cocotb.test()
async def cancellation_bypass_and_disable(dut):
    dev = await setup(dut)
    period = 1 << dev.width
    full = (1 << (dev.width + dev.frac)) - 1
    await dev.configure((period, full))
    await dev.start()
    assert int(dut.uo_out.value) == PWM0
    await dev.write(0x10, 0)
    await dev.stop()
    assert await dev.read(0x10) == 0
    await dev.start()
    assert int(dut.uo_out.value) == 0
    await dev.write(0x10, full)
    dev.force_bypass(True)
    await cycles(8)
    assert int(dut.uo_out.value) == 0
    assert await dev.read(1) == 0x84
    assert await dev.read(0x10) == full
    assert await dev.read(3) == 0
    await dev.start()
    assert int(dut.uo_out.value) == PWM0
    assert await dev.read(1) == 0x85
    await dev.write(0x10, 0)
    # Disable asynchronously, even with a selected SPI transaction.
    dev.drive_spi(dev.spi & ~SPI_CS_N)
    await cycles(4)
    assert int(dut.uio_oe.value) == SPI_MISO
    dut.ena.value = 0
    await Timer(8, unit="ns")
    assert int(dut.uo_out.value) == 0
    assert int(dut.uio_out.value) == 0
    assert int(dut.uio_oe.value) == 0
    dev.force_bypass(False)
    dev.drive_spi(SPI_CS_N)
    await cycles(4)
    dut.ena.value = 1
    await cycles(8)
    assert await dev.read(1) == 4
    assert await dev.read(4) == min(255, (1 << dev.width) - 1)
    assert await dev.read(3) == 0
    assert await dev.read(0x10) == 0
    await dev.start()
    assert int(dut.uo_out.value) == 0
