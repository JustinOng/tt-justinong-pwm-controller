# SPDX-License-Identifier: Apache-2.0
import csv
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from pll_pulse_envelope import (Bounds, Raw, frames_for, paired_frames_for, read_edge_offsets,
                               read_lane_report, read_paired_report, require_report_origin,
                               scheduled_transitions, screen)


class PulseEnvelopeTest(unittest.TestCase):
    def test_raw_ordered_transition_intervals(self):
        raw = Raw(Bounds(100, 103), Bounds(43, 47), Bounds(54, 58))
        self.assertEqual(raw.span(2, 0, 1, 3), Bounds(143, 150))
        self.assertEqual(raw.span(2, 1, 0, 3), Bounds(154, 161))
        self.assertEqual(raw.span(2, 0, 0, 4), Bounds(200, 206))
        self.assertEqual(raw.span(2, 1, 1, 4), Bounds(197, 208))

    def test_pulse_launch_period_does_not_set_capture_rejections(self):
        launch = Raw(Bounds(16_000_000, 16_000_000), Bounds(8_000_000, 8_000_000),
                     Bounds(8_000_000, 8_000_000))
        capture = Bounds(10_000_000, 10_000_000)
        self.assertTrue(screen(launch, None, 2, 8, 'half', 1)[1])
        split, rejected, empty = screen(launch, None, 2, 8, 'half', 1, capture_period=capture)
        self.assertFalse(rejected or empty)
        self.assertGreater(split['high'][1].width, 16_000_000)

    def test_reject_wrong_launch_origin(self):
        with tempfile.TemporaryDirectory() as temporary:
            report = Path(temporary) / 'pll.rpt'
            report.write_text('ODDR_LANE_ORIGIN pll.oddr_word_driver/Z\n')
            require_report_origin(report, 'pll.oddr_word_driver/Z')
            with self.assertRaisesRegex(ValueError, 'expected a single lane origin pll.raw_driver/Z'):
                require_report_origin(report, 'pll.raw_driver/Z')

    def test_aperture_uses_signed_opposite_endpoint_extrema(self):
        raw = Raw(Bounds(10_000_000, 10_000_000), Bounds(5_000_000, 5_000_000),
                  Bounds(5_000_000, 5_000_000))
        baseline, _, _ = screen(raw, None, 2, 8, 'half', 1)
        perturbed, _, _ = screen(raw, None, 2, 8, 'half', 1, aperture=Bounds(-10_134, 93_435))
        for kind, base_pair in baseline.items():
            for base, changed in zip(base_pair, perturbed[kind]):
                self.assertEqual(base.slack_scaled-changed.slack_scaled,
                                 103_569*(16 if kind.endswith('period') else 32))

    def test_lane_polarity_offsets_keep_sign_and_require_coverage(self):
        with tempfile.TemporaryDirectory() as temporary:
            report = Path(temporary) / 'pll.rpt'
            report.write_text('ODDR_EDGE_OFFSET_NS rise rise 0.01 0.02\n'
                              'ODDR_EDGE_OFFSET_NS rise fall -0.02 -0.01\n')
            with self.assertRaisesRegex(ValueError, 'missing ODDR_EDGE_OFFSET_NS'):
                read_edge_offsets(report, 2, 'word_root')
            with self.assertRaisesRegex(ValueError, 'missing ODDR_PWM_SINK_EDGE_OFFSET_NS'):
                read_edge_offsets(report, 1, 'word_pwm_sinks')
            offsets = read_edge_offsets(report, 1, 'word_root')
        raw = Raw(Bounds(10_000_000, 10_000_000), Bounds(5_000_000, 5_000_000),
                  Bounds(5_000_000, 5_000_000))
        base, _, _ = screen(raw, None, 1, 8, 'whole', 1)
        bound, _, _ = screen(raw, None, 1, 8, 'whole', 1, edge_offsets=offsets)
        self.assertEqual(bound['high'][1].slack_scaled-base['high'][1].slack_scaled, 32*20_000)
        self.assertEqual(base['low'][1].slack_scaled-bound['low'][1].slack_scaled, 32*40_000)

    def test_integer_capture_boundary_and_sticky_hold(self):
        period = Bounds(10, 10)
        at_boundary, _ = frames_for(240, 240, period, 8, 0)
        below_boundary, _ = frames_for(230, 240, period, 8, 0)
        above_boundary, _ = frames_for(240, 250, period, 8, 0)
        uncertain, _ = frames_for(240, 240, period, 8, 1)
        self.assertEqual(set(at_boundary), {24})
        self.assertEqual(set(below_boundary), {22, 24})
        self.assertEqual(set(above_boundary), {24, 26})
        self.assertEqual(set(uncertain), {22, 24, 26})

    def test_pair_guard_closes_near_boundary_with_nonzero_period_spread(self):
        period = Bounds(12_350_000, 12_401_000)
        first = 23*period.early + 1
        independent, _ = frames_for(first, first, period, 8, 1)
        self.assertIn(26, independent)
        two_frame, _ = paired_frames_for(2*first, 2*first, period, 1)
        self.assertNotIn(26, two_frame)
        # The ceiling of two reference periods changes directly above 23.5.
        threshold = 47*period.early
        self.assertNotIn(26, paired_frames_for(threshold, threshold, period, 1)[0])
        self.assertEqual(paired_frames_for(threshold+1, threshold+1, period, 1)[0][26], '25:24')
        integer = 2*24*period.early
        self.assertEqual(paired_frames_for(integer, integer, Bounds(period.early, period.early), 0)[0],
                         {24: '24:24'})

    def test_release_reserve_rejects_a_small_specification_pass(self):
        with tempfile.TemporaryDirectory() as temporary:
            source, report, output = (Path(temporary) / name for name in ('plant.csv', 'lane.rpt', 'out.csv'))
            source.write_text('topology,corner,voltage_v,temperature_c,min_period_ns,max_period_ns,'
                              'min_high_ns,min_low_ns,max_high_ns,max_low_ns\n'
                              'fixed-c,ss,3,125,12.38,12.38,6.19,6.19,6.19,6.19\n')
            report.write_text(''.join(f'PWM_PROOF_PLL_LANE_NS pwm_sinks {lane} {edge} {delay} {delay}\n'
                                      for lane in ('rise', 'fall')
                                      for edge, delay in (('rise', '1'), ('fall', '2.923'))))
            cmd = [sys.executable, str(Path(__file__).with_name('pll_pulse_envelope.py')),
                   '--case', 'ss', str(source), 'ss', '3', '125', str(report), '--topology', 'fixed-c',
                   '--grid', 'half', '--aligned-hold', 'half', '--output', str(output)]
            for args, status in (([], 0), (['--required-reserve-ns', '0.25'], 1),
                                 (['--required-reserve-ns', '0.25', '--paired-quota'], 0)):
                with self.subTest(args=args):
                    case = subprocess.run(cmd + args, capture_output=True, text=True, timeout=15)
                    self.assertEqual(case.returncode, status, case.stdout + case.stderr)
                    with output.open() as artifact:
                        rows = list(csv.DictReader(artifact))
                    self.assertEqual({r['multiplier'] for r in rows}, {'2', '4', '8'})
                    self.assertEqual({float(r['required_reserve_ns']) for r in rows},
                                     {0.25 if args else 0.0})

    def test_even_full_period_and_odd_half_lane_order(self):
        halves = scheduled_transitions(2, 16, (24,), False)
        full = scheduled_transitions(2, 16, (24,), True)
        self.assertEqual(set(halves), {(0, 1, 3, (24,)), (1, 0, 3, (24,))})
        self.assertEqual(set(full), {(0, 0, 6, (24, 24)), (1, 1, 6, (24, 24))})

    def test_same_lane_period_keeps_latency_spread(self):
        raw = Raw(Bounds(10_000_000, 10_000_000), Bounds(5_000_000, 5_000_000),
                  Bounds(5_000_000, 5_000_000))
        no_route, _, _ = screen(raw, None, 1, 8, 'whole', 0)
        lanes = {(0, edge): Bounds(100_000, 150_000) for edge in ('rise', 'fall')}
        with_route, _, _ = screen(raw, lanes, 1, 8, 'whole', 0)
        for kind in ('rise_period', 'fall_period'):
            for ideal, routed in zip(no_route[kind], with_route[kind]):
                self.assertEqual(ideal.slack_scaled-routed.slack_scaled, 16*50_000)

    def test_measured_single_buffer_profile_needs_interpolation(self):
        raw = Raw(Bounds(12_414_555, 12_450_206), Bounds(6_042_802, 6_059_954),
                  Bounds(6_371_752, 6_397_350))
        whole, _, _ = screen(raw, None, 1, 8, 'whole', 1)
        interp, _, _ = screen(raw, None, 2, 8, 'half', 1)
        self.assertLess(whole['high'][1].slack_scaled, 0)
        self.assertGreater(min(w.slack_scaled for pair in interp.values() for w in pair), 0)

    def test_require_both_polarities_of_each_routed_lane(self):
        with tempfile.TemporaryDirectory() as temporary:
            report = Path(temporary) / 'pll.rpt'
            report.write_text('PWM_PROOF_PLL_LANE_NS root rise rise 0.10 0.20\n'
                              'PWM_PROOF_PLL_LANE_NS root rise fall 0.08 0.21\n')
            with self.assertRaisesRegex(ValueError, 'missing root lane/edge bounds'):
                read_lane_report(str(report), 'root', 2)
            self.assertEqual(read_lane_report(str(report), 'root', 1)[(0, 'rise')],
                             Bounds(100_000, 200_000))

    def test_explicit_pair_delta_does_not_cancel_period_path_spread(self):
        raw = Raw(Bounds(10_000_000, 10_000_000), Bounds(5_000_000, 5_000_000),
                  Bounds(5_000_000, 5_000_000))
        lanes = {(0, edge): Bounds(100_000, 150_000) for edge in ('rise', 'fall')}
        with tempfile.TemporaryDirectory() as temporary:
            report = Path(temporary) / 'pll.rpt'
            report.write_text('ODDR_PAIR_NS clk/S rise rise rise fall 0.01 0.02\n'
                              'ODDR_PAIR_NS clk/S rise rise fall rise -0.02 -0.01\n')
            pairs = read_paired_report(report, 'clk/S', 1)
        base, _, _ = screen(raw, lanes, 1, 8, 'whole', 0)
        matched, _, _ = screen(raw, lanes, 1, 8, 'whole', 0, pairs)
        self.assertEqual(matched['high'][0].slack_scaled-base['high'][0].slack_scaled,
                         32*60_000)
        self.assertEqual(matched['high'][1].slack_scaled-base['high'][1].slack_scaled,
                         32*30_000)
        self.assertEqual(matched['rise_period'], base['rise_period'])


if __name__ == '__main__':
    unittest.main()
