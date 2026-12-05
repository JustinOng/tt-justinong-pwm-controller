# SPDX-License-Identifier: Apache-2.0
import re
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from characterize_mux_aperture import liberty_ramp_scale, ramp


class ApertureRampTest(unittest.TestCase):
    def test_threshold_crossings_match_derated_slew_and_center(self):
        # Use different threshold spans to catch accidentally using rise for fall.
        with TemporaryDirectory() as tmp:
            lib = Path(tmp) / 'corner.lib'
            lib.write_text('library(test) {\n  slew_derate_from_library : 0.5;\n'
                           '  slew_lower_threshold_pct_rise : 30;\n  slew_upper_threshold_pct_rise : 70;\n'
                           '  slew_lower_threshold_pct_fall : 20;\n  slew_upper_threshold_pct_fall : 80;\n}\n')
            scale = liberty_ramp_scale(lib)
        for edge, old, new, lo, hi in [('rise', 0, 3.6, .3, .7), ('fall', 3.6, 0, .2, .8)]:
            with self.subTest(edge=edge):
                line = ramp('s', old, new, 2, duration=.119035 * scale[edge])
                start, end = map(float, re.findall(r' ([\d.]+)n ', line))

                def crossing(fraction):
                    return start + (fraction * 3.6 - old) / (new - old) * (end - start)

                self.assertAlmostEqual(crossing(.5), 2, places=9)
                self.assertAlmostEqual(abs(crossing(hi) - crossing(lo)), .0595175, places=9)
