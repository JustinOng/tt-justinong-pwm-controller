# SPDX-License-Identifier: Apache-2.0
"""Safety arithmetic for the independent extracted PLL timing checks."""
import unittest

from src.pll_liberty_limits import cell_limits, constraint_bound


TEMPLATES = {
    "recovery": ("constrained_pin_transition", "related_pin_transition"),
    "pulse": ("input_net_transition",),
}

RESET = '''pin(RN) {
    min_pulse_width_low : 0.8;
    timing() { timing_type : recovery_rising; related_pin : "CLK";
        rise_constraint(recovery) {
            index_1("0, 3"); index_2("0, 3");
            values("0.2, 0.1", "0.4, 0.3");
        }
    }
    timing() { timing_type : removal_rising; related_pin : "CLK";
        rise_constraint(scalar) { values("0.6"); }
    }
    timing() { timing_type : min_pulse_width; related_pin : "RN";
        fall_constraint(pulse) {
            index_1("1, 3");
            values("0.9, 0.5");
        }
    }
}'''

CLOCK = '''pin(CLK) {
    min_pulse_width_low : 2.0;
    min_pulse_width_high : 1.5;
    min_period : 3.5;
    timing() { timing_type : min_pulse_width; related_pin : "CLK";
        fall_constraint(scalar) { values("1.7"); }
        rise_constraint(scalar) { values("1.9"); }
    }
    timing() { timing_type : minimum_period; related_pin : "CLK";
        rise_constraint(scalar) { values("4.1"); }
    }
}'''


class ResetEnvelopeTests(unittest.TestCase):
    def test_nonmonotonic_recovery_retains_interior_worst_case(self):
        table = '''index_1("0, 1, 3"); index_2("0, 1, 3");
                   values("0, 0, 0", "0, 8, 0", "0, 0, 0");'''
        self.assertEqual(constraint_bound("recovery", table, TEMPLATES, 3), 8)

    def test_zero_slew_extrapolation_includes_both_axes(self):
        table = '''index_1("1, 3"); index_2("1, 3");
                   values("1, 0", "0, 0");'''
        self.assertAlmostEqual(constraint_bound("recovery", table, TEMPLATES, 3), 2.25)

    def test_upper_boundary_interpolation(self):
        table = '''index_1("0, 2, 4"); index_2("0, 2, 4");
                   values("0, 0, 0", "0, 0, 0", "0, 0, 4");'''
        self.assertEqual(constraint_bound("recovery", table, TEMPLATES, 3), 1)

    def test_reset_pulse_and_clock_pulse_are_separate(self):
        cell = CLOCK + RESET
        self.assertEqual(cell_limits(cell, "RN", TEMPLATES, 3),
                         {"recovery": 0.4, "removal": 0.6, "low": 1.1})
        self.assertEqual(cell_limits(cell, "CLK", TEMPLATES, 3),
                         {"high": 1.9, "low": 2.0, "period": 4.1})

    def test_falling_edge_clock_requires_its_period_polarity(self):
        clock = CLOCK.replace("CLK", "CLKN").replace(
            'rise_constraint(scalar) { values("4.1"); }',
            'fall_constraint(scalar) { values("4.1"); }')
        self.assertEqual(cell_limits(clock, "CLKN", TEMPLATES, 3)["period"], 4.1)
        with self.assertRaises(ValueError):
            cell_limits(CLOCK.replace("CLK", "CLKN"), "CLKN", TEMPLATES, 3)

    def test_wrong_edge_reset_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "Unexpected falling-edge reset"):
            cell_limits(RESET.replace("recovery_rising", "recovery_falling"),
                        "RN", TEMPLATES, 3)

    def test_both_period_polarities_are_enveloped(self):
        clock = CLOCK.replace(
            'rise_constraint(scalar) { values("4.1"); }',
            'rise_constraint(scalar) { values("4.1"); }'
            'fall_constraint(scalar) { values("4.2"); }')
        self.assertEqual(cell_limits(clock, "CLK", TEMPLATES, 3)["period"], 4.2)

    def test_reference_sample_aperture_envelopes_setup_and_hold(self):
        cell = '''pin(D) {
            timing() { timing_type : setup_rising; related_pin : "CLK";
                rise_constraint(scalar) { values("0.3"); }
                fall_constraint(scalar) { values("0.4"); }
            }
            timing() { timing_type : hold_rising; related_pin : "CLK";
                rise_constraint(scalar) { values("0.2"); }
                fall_constraint(scalar) { values("-0.1"); }
            }
        }'''
        self.assertEqual(cell_limits(cell, "D", TEMPLATES, 3),
                         {"setup": 0.4, "hold": 0.2})
        with self.assertRaisesRegex(ValueError, "Unexpected falling-edge data"):
            cell_limits(cell.replace("hold_rising", "hold_falling"), "D", TEMPLATES, 3)
        cell = cell.replace("_rising", "_falling").replace("CLK", "CLKN")
        self.assertEqual(cell_limits(cell, "D_fall", TEMPLATES, 3), {
            "setup_rise": 0.3, "setup_fall": 0.4, "hold_rise": 0.2, "hold_fall": -0.1,
        })

    def test_independent_data_and_clock_slew_ceilings(self):
        table = '''index_1("0, 3"); index_2("0, 3"); values("0, 0", "0, 9");'''
        self.assertEqual(constraint_bound("recovery", table, TEMPLATES, 1, 2), 2)
        with self.assertRaisesRegex(ValueError, "does not cover the slew envelope"):
            constraint_bound("recovery", table, TEMPLATES, 1, 4)

    def test_native_clock_gate_characterizes_low_aperture_only(self):
        clock = '''pin(CLK) {
            clock_gate_clock_pin : true;
            min_pulse_width_low : 1.0;
            timing() { timing_type : min_pulse_width; related_pin : "CLK";
                fall_constraint(scalar) { values("1.2"); }
            }
        }'''
        self.assertEqual(cell_limits(clock, "CLK", TEMPLATES, 3), {"low": 1.2})
        with self.assertRaises(ValueError):
            cell_limits(clock.replace("clock_gate_clock_pin : true;", ""),
                        "CLK", TEMPLATES, 3)

    def test_gf180_quoted_continuation_preserves_following_pin(self):
        cell = r'''pin(CLK) {
            internal_power() {
                when : "!D";
                rise_power(pwr_tin_10) {
                    index_1("0.02, 0.07922");
                    values("0.02498, \
                            0.02443");
                }
            }
            timing() {
                related_pin : "CLK";
                timing_type : minimum_period;
                when : "D";
                rise_constraint(scalar) { values("1.597"); }
            }
        }''' + RESET
        self.assertEqual(cell_limits(cell, "RN", TEMPLATES, 3)["recovery"], 0.4)

    def test_missing_removal_rejected_even_if_other_pin_has_it(self):
        cell = RESET + RESET.replace("RN", "SETN").replace("removal_rising", "hold_rising")
        with self.assertRaisesRegex(ValueError, "Missing SETN characterization: removal"):
            cell_limits(cell, "SETN", TEMPLATES, 3)

    def test_insufficient_slew_characterization_is_rejected(self):
        table = '''index_1("0, 1"); index_2("0, 3");
                   values("0.2, 0.1", "0.4, 0.3");'''
        with self.assertRaisesRegex(ValueError, "does not cover the slew envelope"):
            constraint_bound("recovery", table, TEMPLATES, 3)

    def test_malformed_rows_and_non_slew_template_fail_closed(self):
        table = '''index_1("0, 3"); index_2("0, 3"); values("1", "2, 3, 4");'''
        with self.assertRaisesRegex(ValueError, "Malformed constraint table dimensions"):
            constraint_bound("recovery", table, TEMPLATES, 3)
        with self.assertRaisesRegex(ValueError, "Unsupported constraint axes"):
            constraint_bound("load", table, {"load": ("total_output_net_capacitance",)}, 3)

    def test_missing_pulse_table_polarity_fails_closed(self):
        cell = CLOCK.replace("rise_constraint(scalar) { values(\"1.9\"); }", "")
        with self.assertRaises(ValueError):
            cell_limits(cell, "CLK", TEMPLATES, 3)


if __name__ == "__main__":
    unittest.main()
