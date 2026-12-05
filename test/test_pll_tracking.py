# SPDX-License-Identifier: Apache-2.0
"""Run deterministic, isolated reciprocal-PLL tracking regressions in Icarus."""
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
SRC = HERE.parent / 'src'


class PllTrackingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.image = Path(tmp.name) / 'pll_tracking.vvp'
        subprocess.run(['iverilog', '-g2012', '-s', 'pll_tracking_tb', '-o', cls.image,
                        SRC / 'pll.v', SRC / 'dco.v', HERE / 'pll_tracking_tb.sv'], check=True)

    def simulate(self, sign, *modes):
        result = subprocess.run(['vvp', self.image, f'+SAME_SIGN={sign}', '+RAW_HIGH_NS=7.450',
                                 '+RAW_LOW_NS=7.650', '+RAW_START_NS=9.000', *modes],
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_slow_reference_ramp_stays_locked(self):
        self.simulate(0)

    def test_sustained_frequency_error_still_faults(self):
        for sign in (-2, 2):
            with self.subTest(sign=sign):
                self.simulate(sign)

    def test_interior_phase_veto_prevents_opposite_window_cancellation(self):
        self.simulate(0, '+PHASE_VETO')

    def test_x8_handles_bounded_aperiodic_capture_delay(self):
        self.simulate(0, '+QUOTA_JITTER')


if __name__ == '__main__':
    unittest.main()
