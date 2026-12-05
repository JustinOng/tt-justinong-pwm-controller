# SPDX-License-Identifier: Apache-2.0
"""Screen stationary reciprocal-PLL pulses over the entire 1–4 MHz range.

Pair each raw-ring SPICE CSV with the matching routed lane report, or '-' when
latencies are unavailable. Raw and lane intervals must bound deployed hardware.
For the half grid, a delayed edge must be routed glitchlessly on the following
raw fall; this arithmetic does not prove lane switching, CTS, CDC coherence,
acquisition, silicon jitter, or the validity of the input envelopes.
"""
import argparse
import csv
from dataclasses import dataclass
from decimal import Decimal, ROUND_CEILING, ROUND_FLOOR
from functools import lru_cache
from pathlib import Path

FS_PER_NS = 1_000_000
REF_MIN, REF_MAX = 250 * FS_PER_NS, 1000 * FS_PER_NS
REPORT_TAG = 'PWM_PROOF_PLL_LANE_NS'
EDGES = 'rise', 'fall'
PULSE_KINDS = {'high': ('rise', 'fall'), 'low': ('fall', 'rise'),
               'rise_period': ('rise', 'rise'), 'fall_period': ('fall', 'fall')}


def fs(text, rounding):
    return int((Decimal(text) * FS_PER_NS).to_integral_value(rounding=rounding))


def show(time_fs):
    return f'{time_fs / FS_PER_NS:.9f}'


@dataclass(frozen=True)
class Bounds:
    early: int
    late: int

    def __post_init__(self):
        if self.early > self.late:
            raise ValueError(f'inverted interval: {self}')

    def plus(self, other):
        return Bounds(self.early + other.early, self.late + other.late)

    def minus(self, other):
        return Bounds(self.early - other.late, self.late - other.early)


@dataclass(frozen=True)
class Raw:
    period: Bounds
    high: Bounds
    low: Bounds

    def span(self, step, first_lane, last_lane, distance):
        whole, partial = divmod(distance, step)
        span = Bounds(whole * self.period.early, whole * self.period.late)
        if partial:
            assert first_lane != last_lane
            return span.plus(self.high if first_lane == 0 else self.low)
        assert first_lane == last_lane
        if first_lane == 1 and whole:
            # PEX min/max period measures rising edges. A fall-to-fall
            # span is one initial low, whole−1 rise-to-rise periods, and
            # a final high; duty variation need not cancel between cycles.
            inner = Bounds((whole - 1) * self.period.early, (whole - 1) * self.period.late)
            return inner.plus(self.low).plus(self.high)
        return span


def raw_bounds(row):
    p = Bounds(fs(row['min_period_ns'], ROUND_FLOOR), fs(row['max_period_ns'], ROUND_CEILING))
    min_h = fs(row['min_high_ns'], ROUND_FLOOR)
    min_l = fs(row['min_low_ns'], ROUND_FLOOR)
    # If an older PEX table omits isolated maxima, each half is at most a
    # whole period less the other half's minimum, including a straddling low.
    max_h = fs(row['max_high_ns'], ROUND_CEILING) if row.get('max_high_ns') else p.late - min_l
    max_l = fs(row['max_low_ns'], ROUND_CEILING) if row.get('max_low_ns') else p.late - min_h
    if min(min_h, min_l, p.early) <= 0 or min_h + min_l > p.late or max_h + max_l < p.early:
        raise ValueError('inconsistent or nonpositive raw-ring bounds')
    return Raw(p, Bounds(min_h, max_h), Bounds(min_l, max_l))


def raw_rows(path, topology, corner, voltage, temperature, measure_at):
    with path.open(newline='') as src:
        for line, row in enumerate(csv.DictReader(src), 2):
            if row['topology'] != topology or row.get('switch_to'):
                continue
            if corner != '*' and corner != row['corner']:
                continue
            if voltage != '*' and Decimal(voltage) != Decimal(row['voltage_v']):
                continue
            if temperature != '*' and Decimal(temperature) != Decimal(row['temperature_c']):
                continue
            if measure_at and row.get('measure_at') != measure_at:
                continue
            try:
                yield line, row, raw_bounds(row)
            except (ArithmeticError, KeyError, ValueError) as exc:
                raise ValueError(f'{path}:{line}: {exc}') from exc


def waveform_key(row):
    # The capture and launch rows describe two nodes of the same PEX run,
    # not equivalent but independent simulations at a nominally equal PVT.
    return tuple(row.get(key, '') for key in
                 ('case', 'topology', 'corner', 'voltage_v', 'temperature_c', 'code', 'cell_spice',
                  'wire_ff', 'wire_spef', 'wire_map', 'coupling_factor', 'clock_netlist',
                  'clock_roots', 'icg_enabled', 'max_step_ns', 'reltol', 'steady_from_ns', 'switch_at_ns'))


def launch_waveforms(path, topology, corner, voltage, temperature, measure_at):
    nodes = {}
    for line, row, launch in raw_rows(path, topology, corner, voltage, temperature, measure_at):
        key = waveform_key(row)
        if key in nodes:
            raise ValueError(f'{path}:{line}: ambiguous launch measurement at {measure_at}')
        nodes[key] = line, launch
    return nodes


def require_report_origin(path, pin):
    tag = ('ODDR_LANE_ORIGIN', pin)
    origins = [tuple(line.split()) for line in Path(path).read_text().splitlines()
               if line.startswith('ODDR_LANE_ORIGIN ')]
    if origins != [tag]:
        raise ValueError(f'{path}: expected a single lane origin {pin}; got {origins}')


def read_edge_offsets(path, step, observation):
    tags = {'root': 'ODDR_EDGE_OFFSET_NS', 'word_root': 'ODDR_EDGE_OFFSET_NS',
            'pwm_sinks': 'ODDR_PWM_SINK_EDGE_OFFSET_NS', 'word_pwm_sinks': 'ODDR_PWM_SINK_EDGE_OFFSET_NS'}
    if observation not in tags:
        raise ValueError(f'no characterized edge-offset group for {observation!r}')
    tag = tags[observation]
    found = {}
    for line, text in enumerate(Path(path).read_text().splitlines(), 1):
        fields = text.split()
        if not fields or fields[0] != tag:
            continue
        if len(fields) != 5 or fields[1] not in EDGES or fields[2] not in EDGES:
            raise ValueError(f'{path}:{line}: invalid {tag} record')
        _, launch, output, early, late = fields
        key = EDGES.index(launch), output
        if key in found:
            raise ValueError(f'{path}:{line}: duplicate edge offset {launch}->{output}')
        found[key] = Bounds(fs(early, ROUND_FLOOR), fs(late, ROUND_CEILING))
    need = {(lane, edge) for lane in range(step) for edge in EDGES}
    if not need <= found.keys():
        raise ValueError(f'{path}: missing {tag} lane/edge bounds: {sorted(need - found.keys())}')
    return found


def read_lane_report(path, observation, step):
    if path == '-':
        return None
    path = Path(path)
    found = {}
    for line, text in enumerate(path.read_text().splitlines(), 1):
        fields = text.split()
        if len(fields) < 2 or fields[:2] != [REPORT_TAG, observation]:
            continue
        if len(fields) != 6 or fields[2] not in EDGES or fields[3] not in EDGES:
            raise ValueError(f'{path}:{line}: invalid {REPORT_TAG} record')
        _, _, launch, output, early, late = fields
        key = EDGES.index(launch), output
        if key in found:
            raise ValueError(f'{path}:{line}: duplicate {observation} {launch}->{output}')
        found[key] = Bounds(fs(early, ROUND_FLOOR), fs(late, ROUND_CEILING))
    need = {(lane, edge) for lane in range(step) for edge in EDGES}
    if not need <= found.keys():
        raise ValueError(f'{path}: missing {observation} lane/edge bounds: {sorted(need - found.keys())}')
    return found


def read_paired_report(path, target, step):
    found = {}
    for line, text in enumerate(Path(path).read_text().splitlines(), 1):
        fields = text.split()
        if len(fields) < 2 or fields[0] not in ('ODDR_PAIR_NS', 'XOR_PAIR') or fields[1] != target:
            continue
        if len(fields) < 8 or any(edge not in EDGES for edge in fields[2:6]):
            raise ValueError(f'{path}:{line}: invalid ordered pair record')
        _, _, first_lane, last_lane, first_edge, last_edge, early, late, *_ = fields
        key = EDGES.index(first_lane), EDGES.index(last_lane), first_edge, last_edge
        if key in found:
            raise ValueError(f'{path}:{line}: duplicate ordered pair for {target} {key}')
        found[key] = Bounds(fs(early, ROUND_FLOOR), fs(late, ROUND_CEILING))
    required = {(a, b, e1, e2) for a in range(step) for b in range(step)
                for e1, e2 in (('rise', 'fall'), ('fall', 'rise'))}
    if not required <= found.keys():
        raise ValueError(f'{path}: missing ordered half-period pairs for {target}: {sorted(required-found.keys())}')
    return found


def reference_regimes(period, refinement=1):
    # Use femtoseconds, or half femtoseconds when joining two timestamps.
    # Between knots the conservative floor/ceil integer ranges are constant.
    lo, hi = REF_MIN*refinement, REF_MAX*refinement
    knots = {lo, hi}
    for p in {period.early, period.late}:
        knots.update(k*p for k in range(lo//p + 1, (hi-1)//p + 1))
    points = sorted(knots)
    for index, point in enumerate(points):
        yield point, point
        if index + 1 < len(points):
            yield point, points[index + 1]


def frames_for(ref_lo, ref_hi, period, hold, extra):
    twice_midpoint = ref_lo + ref_hi
    min_t = twice_midpoint // (2 * period.late) - extra
    max_t = -(-twice_midpoint // (2 * period.early)) + extra
    valid = {}
    rejected = False
    for t in range(min_t, max_t + 1):
        # Without a guaranteed sticky hold, allow neutrality as well as
        # either correction at any frame; some phase votes hold exact T.
        options = (t - 1, t, t + 1) if hold == 0 else (t - 1, t + 1) if t % hold else (t,)
        for n in options:
            if t >= 512 or not 16 <= n <= 511:
                rejected = True
            else:
                valid[n] = t
    return valid, rejected


def paired_frames_for(ref_lo, ref_hi, period, extra):
    """Return x8 words from adjacent captures; reference units are half fs."""
    mid4 = ref_lo + ref_hi
    first = mid4 // (4 * period.late) - extra
    last = -(-mid4 // (4 * period.early)) + extra
    # One extra-tick endpoint uncertainty is shared, not doubled: the
    # middle synchronized timestamp cancels in Tprev+Tcurr.
    sum_min = mid4 // (2 * period.late) - extra
    sum_max = -(-mid4 // (2 * period.early)) + extra
    valid = {}
    rejected = False
    for t in range(first, last + 1):
        for prev in range(max(first, sum_min-t), min(last, sum_max-t)+1):
            # An overflowed previous capture clears both RTL flags.
            prev_fit = prev < 512
            if t % 8 == 0:
                options = (t,)
            elif prev_fit and t % 8 == 1 and prev % 8 >= 5:
                options = (t - 1,)
            elif prev_fit and t % 8 == 7 and 1 <= prev % 8 <= 3:
                options = (t + 1,)
            else:
                options = (t - 1, t + 1)
            for n in options:
                if t >= 512 or not 16 <= n <= 511:
                    rejected = True
                else:
                    valid[n] = f'{t}:{prev}'
    return valid, rejected


@lru_cache(maxsize=512)
def scheduled_transitions(step, k, frames, full):
    # Any carried residue is possible in the relaxation. A new measured bank
    # can arrive between adjacent halves, so use all ordered pairs for full
    # periods; don't double a worst half or assume one bank lasts both halves.
    increments = {n: (n,) for n in frames}
    if full:
        increments = {a+b: (a, b) for a in frames for b in frames}
    seen = {}
    for increment, witness in increments.items():
        for residue in range(k):
            first = step * residue // k
            last = step * (residue + increment) // k
            key = first, last % step, last - first
            seen[key] = witness
    return tuple((*key, witness) for key, witness in seen.items())


@dataclass(frozen=True)
class Witness:
    slack_scaled: float
    ref_limit: float
    limit_side: str
    width: int
    lane_path: str
    frame_counts: str
    measured_counts: str


def screen(raw, lanes, step, multiplier, aligned, extra, pairs=None, capture_period=None,
           aperture=Bounds(0, 0), edge_offsets=None, paired_quota=False):
    k = 2 * multiplier
    capture_period = raw.period if capture_period is None else capture_period
    aperture_delta = aperture.minus(aperture)
    hold = {'none': 0, 'whole': k, 'half': multiplier}[aligned]
    results = {kind: [None, None] for kind in PULSE_KINDS}
    rejected = no_program = False
    use_pair = paired_quota and multiplier == 8
    ref_scale = 2 if use_pair else 1
    for ref_lo, ref_hi in reference_regimes(capture_period, ref_scale):
        if use_pair:
            frames, rejects = paired_frames_for(ref_lo, ref_hi, capture_period, extra)
        else:
            frames, rejects = frames_for(ref_lo, ref_hi, capture_period, hold, extra)
        rejected |= rejects
        if not frames:
            no_program = True
            continue
        for kind, (first_edge, last_edge) in PULSE_KINDS.items():
            full = kind.endswith('period')
            denom = k if full else 2*k
            for first, last, steps, n in scheduled_transitions(step, k, tuple(sorted(frames)), full):
                width = raw.span(step, first, last, steps).plus(aperture_delta)
                delta = pairs.get((first, last, first_edge, last_edge)) if pairs is not None else None
                if lanes is not None:
                    independent = lanes[(last, last_edge)].minus(lanes[(first, first_edge)])
                    # Do not credit path cancellation unless a physical
                    # proof supplies the ordered pair at the same receiver.
                    # Full periods without a signed pair retain full spread.
                    delta = independent if delta is None else \
                        Bounds(max(delta.early, independent.early), min(delta.late, independent.late))
                if delta is not None:
                    width = width.plus(delta)
                if edge_offsets is not None:
                    width = width.plus(edge_offsets[last, last_edge].minus(edge_offsets[first, first_edge]))
                for i, (slack, ref, width_value) in enumerate((
                        (denom*width.early*ref_scale-ref_hi, ref_hi, width.early),
                        (3*ref_lo-denom*width.late*ref_scale, ref_lo, width.late))):
                    if results[kind][i] is None or slack < ref_scale*results[kind][i].slack_scaled:
                        side = 'exact' if ref_lo == ref_hi else ('below' if i == 0 else 'above')
                        results[kind][i] = Witness(slack/ref_scale, ref/ref_scale, side, width_value,
                            f'{EDGES[first]}/{first_edge}->{EDGES[last]}/{last_edge}',
                            '+'.join(map(str, n)), '+'.join(str(frames[t]) for t in n))
    return results, rejected, no_program


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--case', action='append', nargs=6, required=True,
                        metavar=('ID', 'RAW_CSV', 'CORNER', 'VOLT', 'TEMP_C', 'LANE_REPORT'),
                        help='use * for raw row selectors; use - for unavailable routed latencies')
    parser.add_argument('--pairs', action='append', nargs=3, default=[],
                        metavar=('CASE_ID', 'PAIR_REPORT', 'RECEIVER_OR_GROUP'),
                        help='signed path deltas paired at each receiver, optionally grouped by worst sink')
    parser.add_argument('--topology', required=True)
    parser.add_argument('--grid', choices=('whole', 'half'), required=True)
    parser.add_argument('--aligned-hold', choices=('none', 'whole', 'half'), default='none',
                        help='post-acquisition sticky neutrality at frame counts divisible by 2M or M')
    parser.add_argument('--capture-extra', choices=(0, 1), type=int, default=1)
    parser.add_argument('--paired-quota', action='store_true',
                        help='bound the locked x8 paired-timestamp correction from the same two reference intervals')
    parser.add_argument('--raw-measure-at', help='select the PEX node that clocks the raw capture')
    parser.add_argument('--launch-measure-at', help='use this separate PEX node as the lane launch origin')
    parser.add_argument('--lane-origin', help='required ODDR_LANE_ORIGIN report pin for separate launch PEX')
    aperture_inputs = parser.add_mutually_exclusive_group()
    aperture_inputs.add_argument('--aperture-ns', nargs=2, metavar=('EARLY', 'LATE'),
                                 help='checkpoint-validated additional per-edge finite-aperture latency interval')
    aperture_inputs.add_argument('--edge-offsets', action='append', nargs=2, default=[],
                                 metavar=('CASE_ID', 'OFFSET_REPORT'), help='signed offsets measured at --observation')
    parser.add_argument('--observation', default='pwm_sinks', help='label in the lane report')
    parser.add_argument('--required-reserve-ns', default='0',
                        help='reject cases with any smaller width reserve (0 checks the specification only)')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if args.paired_quota and (args.grid != 'half' or args.aligned_hold != 'half'):
        parser.error('--paired-quota requires --grid half and --aligned-hold half')
    if args.launch_measure_at and not args.raw_measure_at:
        parser.error('--launch-measure-at requires --raw-measure-at to identify the capture clock')
    if args.launch_measure_at and not args.lane_origin and any(c[-1] != '-' for c in args.case):
        parser.error('--launch-measure-at with routed latencies requires --lane-origin')
    step = 2 if args.grid == 'half' else 1
    args.output.parent.mkdir(parents=True, exist_ok=True)
    screen_fails = unknown_lanes = False
    pair_specs = {}
    case_ids = {case[0] for case in args.case}
    offsets_by_case = dict(args.edge_offsets)
    if args.edge_offsets and (len(offsets_by_case) != len(args.edge_offsets) or offsets_by_case.keys() != case_ids):
        parser.error('--edge-offsets requires exactly one report per declared case')
    for case, pair_report, receiver in args.pairs:
        if case not in case_ids or case in pair_specs:
            parser.error(f'expected a single pair report for a declared case: {case!r}')
        pair_specs[case] = pair_report, receiver
    columns = ('case', 'raw_csv', 'raw_csv_line', 'raw_measure_at',
               'launch_csv_line', 'launch_measure_at', 'wire_spef', 'clock_netlist',
               'corner', 'voltage_v', 'temperature_c',
               'lane_report', 'lane_origin', 'observation', 'paired_report', 'paired_receiver',
               'edge_offset_report',
               'grid', 'aligned_hold', 'paired_quota', 'capture_extra', 'aperture_early_ns', 'aperture_late_ns',
               'required_reserve_ns', 'multiplier',
               'pulse', 'evidence', 'possible_rejected_frame', 'possible_no_valid_word')
    witness_columns = ('margin_ns', 'ref_ns', 'ref_side', 'width_ns', 'lane_path', 'frame_counts', 'measured_counts')
    try:
        early, late = args.aperture_ns or ('0', '0')
        aperture = Bounds(fs(early, ROUND_FLOOR), fs(late, ROUND_CEILING))
        if Decimal(args.required_reserve_ns) < 0:
            raise ValueError('required pulse reserve cannot be negative')
        required_reserve = fs(args.required_reserve_ns, ROUND_CEILING)
        with args.output.open('w', newline='') as dst:
            writer = csv.writer(dst)
            writer.writerow((*columns, *(f'{bound}_{name}' for bound in ('lower', 'upper') for name in witness_columns)))
            for case, file, corner, voltage, temp, report in args.case:
                offset_report = offsets_by_case.get(case)
                edge_offsets = read_edge_offsets(offset_report, step, args.observation) if offset_report else None
                lanes = read_lane_report(report, args.observation, step)
                pair_report, receiver = pair_specs.get(case, ('', ''))
                if args.lane_origin:
                    if lanes is not None:
                        require_report_origin(report, args.lane_origin)
                    if pair_report and pair_report != report:
                        require_report_origin(pair_report, args.lane_origin)
                pairs = read_paired_report(pair_report, receiver, step) if pair_report else None
                if pairs is not None and lanes is None:
                    raise ValueError(f'{case}: pairs require an independent lane envelope for other bounds')
                unknown_lanes |= lanes is None
                matched = False
                capture_path = Path(file)
                launch_at = args.launch_measure_at or args.raw_measure_at
                launches = (launch_waveforms(capture_path, args.topology, corner, voltage, temp, launch_at)
                            if args.launch_measure_at else None)
                for line, row, raw in raw_rows(capture_path, args.topology, corner, voltage, temp, args.raw_measure_at):
                    matched = True
                    worst = float('inf')
                    if launches is None:
                        launch_line, pulse_raw = line, raw
                    else:
                        try:
                            launch_line, pulse_raw = launches[waveform_key(row)]
                        except KeyError:
                            raise ValueError(f'{file}:{line}: missing matched launch measurement at {launch_at}') from None
                    for m in (2, 4, 8):
                        results, rejected, empty = screen(pulse_raw, lanes, step, m, args.aligned_hold,
                                                          args.capture_extra, pairs, raw.period, aperture, edge_offsets,
                                                          args.paired_quota)
                        screen_fails |= empty
                        for kind, witnesses in results.items():
                            values = []
                            denom = 2*m if kind.endswith('period') else 4*m
                            for w in witnesses:
                                if w is None:
                                    values.extend([''] * len(witness_columns))
                                    continue
                                margin = w.slack_scaled / denom
                                screen_fails |= w.slack_scaled < required_reserve*denom
                                worst = min(worst, margin)
                                values.extend((show(margin), show(w.ref_limit), w.limit_side, show(w.width),
                                               w.lane_path, w.frame_counts, w.measured_counts))
                            writer.writerow((case, file, line, row.get('measure_at', ''),
                                             launch_line, launch_at or row.get('measure_at', ''),
                                             row.get('wire_spef', ''), row.get('clock_netlist', ''),
                                             row['corner'], row['voltage_v'], row['temperature_c'],
                                             report, args.lane_origin or '', args.observation, pair_report, receiver,
                                             offset_report or '', args.grid, args.aligned_hold, args.paired_quota,
                                             args.capture_extra,
                                             show(aperture.early), show(aperture.late),
                                             show(required_reserve),
                                             m, kind, 'raw-only' if lanes is None else 'raw+route', rejected, empty, *values))
                    label = 'uniform differential-skew allowance at most' if lanes is None else 'conditional worst margin'
                    print(f'{case} {row["corner"]}/{row["voltage_v"]}V/{row["temperature_c"]}C ({file}:{line}): '
                          f'{label} {show(worst)} ns')
                if not matched:
                    raise ValueError(f'{file}: no static {args.topology!r} raw rows match {corner}/{voltage}/{temp}')
    except (OSError, ArithmeticError, KeyError, ValueError) as exc:
        parser.error(str(exc))
    requirement = f'{show(required_reserve)} ns required reserve'
    print(f'{args.output}: ' + (f'pulse envelope not accepted ({requirement})' if screen_fails else
                               'raw-only result; routed pulse envelope unknown' if unknown_lanes else
                               f'conditional pulse-envelope screen passed ({requirement}); not silicon qualification'))
    return 1 if screen_fails else 2 if unknown_lanes else 0


if __name__ == '__main__':
    raise SystemExit(main())
