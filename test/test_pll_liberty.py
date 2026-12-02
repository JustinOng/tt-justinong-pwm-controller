# SPDX-License-Identifier: Apache-2.0
"""Safety arithmetic for the independent extracted PLL timing checks."""
import unittest

from src.pll_liberty_limits import cell_limits, recovery_bound


class ResetEnvelopeTests(unittest.TestCase):
    def test_nonmonotonic_recovery_retains_interior_worst_case(self):
        arc = '''rise_constraint(recovery) {
            index_1("0, 1, 3"); index_2("0, 1, 3");
            values("0, 0, 0", "0, 8, 0", "0, 0, 0");
        }'''
        self.assertEqual(recovery_bound(arc), 8)

    def test_zero_slew_extrapolation_includes_both_axes(self):
        arc = '''rise_constraint(recovery) {
            index_1("1, 3"); index_2("1, 3");
            values("1, 0", "0, 0");
        }'''
        self.assertAlmostEqual(recovery_bound(arc), 2.25)

    def test_reset_pulse_limit_is_not_replaced_by_clock_pulse(self):
        cell = '''pin(RN) { min_pulse_width_low : 0.8; }
            timing() { timing_type : recovery_rising;
                rise_constraint(recovery) {
                    index_1("0, 3"); index_2("0, 3");
                    values("0.2, 0.1", "0.4, 0.3");
                }
            }
            timing() { timing_type : min_pulse_width; related_pin : "CLK";
                fall_constraint(scalar) { values("2.0"); }
            }
            timing() { timing_type : min_pulse_width; related_pin : "RN";
                fall_constraint(scalar) { values("0.9"); }
            }'''
        recovery, pulse = cell_limits(cell)
        self.assertEqual(recovery, 0.4)
        self.assertEqual(pulse, 0.9)

    def test_insufficient_slew_characterization_is_rejected(self):
        arc = '''rise_constraint(recovery) {
            index_1("0, 1"); index_2("0, 3");
            values("0.2, 0.1", "0.4, 0.3");
        }'''
        with self.assertRaisesRegex(ValueError, "does not cover the slew envelope"):
            recovery_bound(arc)


if __name__ == "__main__":
    unittest.main()
