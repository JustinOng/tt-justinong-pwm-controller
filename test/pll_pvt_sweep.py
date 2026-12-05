# SPDX-License-Identifier: Apache-2.0
"""Replay characterized oscillator CSV rows against the reciprocal PLL RTL.

This is closed-loop RTL metrology, not extracted PLL timing or silicon data.
The source topology/RC profiles are selected explicitly and recorded in every
result. A CSV must contain topology, corner, high_ns, low_ns and first_rise_ns.
"""
import argparse
import csv
import itertools
import math
import subprocess
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
DEFAULT_REFS_PS = (1_000_000, 797_621, 503_936, 371_218, 297_808, 250_000)
MEASURE_FIELDS = ('lock_cycles', 'edge_err', 'err_min', 'err_max', 'period_ps', 'high_ps', 'low_ps')
FAULT_FIELDS = ('fault_cycles', 'reacquire_cycles')


@dataclass(frozen=True, slots=True)
class Plant:
    artifact: str
    csv_line: int
    corner: str
    voltage_v: str
    temperature_c: str
    topology: str
    measure_at: str
    sample: str
    high_ns: float
    low_ns: float
    start_ns: float


def positive(row, key):
    value = float(row[key])
    if not math.isfinite(value) or value <= 0:
        raise ValueError(f'{key} must be finite and positive')
    return value


def plants(path, topology, bounds, measure_at=None):
    with path.open(newline='') as source:
        for line, row in enumerate(csv.DictReader(source), 2):
            if row['topology'] != topology or row.get('switch_to'):
                continue
            if measure_at and row.get('measure_at') != measure_at:
                continue
            h, l, start = (positive(row, key) for key in ('high_ns', 'low_ns', 'first_rise_ns'))
            desc = (str(path), line, row['corner'], row.get('voltage_v', ''),
                    row.get('temperature_c', ''), topology, row.get('measure_at', ''))
            yield Plant(*desc, 'measured-halves', h, l, start)
            if bounds:
                for field in ('min_period_ns', 'max_period_ns'):
                    # Replay the measured period extrema at the measured
                    # median duty; these two waveforms are not measured pairs.
                    scale = positive(row, field) / (h + l)
                    yield Plant(*desc, field + '-median-duty', h * scale, l * scale, start)


def reference_points(plant, exponent, refs, probe_quota):
    if not probe_quota:
        return refs
    tick_ps = round(1000 * plant.high_ns) + round(1000 * plant.low_ns)
    # Two raw ticks per nominal half-cycle is the tightest pulse screen.
    # At three ticks, also probe half-raw-tick acquisition resonances.
    bounds = ((quota << (exponent + 1)) * tick_ps for quota in (2, 3))
    offsets = (-tick_ps, -(tick_ps // 2), -1, 0, 1, tick_ps // 2, tick_ps)
    return sorted(set(refs) | {center + off for center in bounds for off in offsets
                               if 250_000 <= center + off <= 1_000_000})


def fields(stdout, prefix):
    for line in stdout.splitlines():
        if line.startswith(prefix + ' '):
            return dict(item.split('=', 1) for item in line.split()[1:])
    return {}


def run_case(netlist, track, fault_ref_ps, plant, ref, exp, phase):
    cmd = ['vvp', str(netlist), f'+REF_PS={ref}', f'+MULT_EXP={exp}', f'+START_PS={phase}',
           f'+TRACK_CYCLES={track}', f'+RAW_HIGH_NS={plant.high_ns:.9f}',
           f'+RAW_LOW_NS={plant.low_ns:.9f}', f'+RAW_START_NS={plant.start_ns:.9f}']
    if fault_ref_ps:
        cmd.append(f'+FAULT_REF_PS={fault_ref_ps}')
    record = {name: getattr(plant, name) for name in Plant.__slots__}
    record.update(ref_ps=ref, multiplier=1 << exp, enable_offset_ps=phase,
                  track_cycles=track, fault_ref_ps=fault_ref_ps)
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=90, check=False)
    except subprocess.TimeoutExpired:
        record.update(passed=False, diagnostic='simulation timed out')
        return record
    metrology = fields(result.stdout, 'PLL_MEASURE')
    fault = fields(result.stdout, 'PLL_FAULT_STEP')
    problems = [line for line in (result.stdout + result.stderr).splitlines() if line.startswith('FATAL')]
    if result.returncode != 0 and not problems:
        problems.append((result.stderr or result.stdout).strip() or f'vvp exit {result.returncode}')
    if not all(name in metrology for name in MEASURE_FIELDS):
        problems.append('missing stationary metrology')
    elif abs(int(metrology['edge_err'])) * 1000 > track * (1 << exp):
        problems.append('stationary average frequency error exceeds 0.1%')
    if fault_ref_ps and result.returncode == 0 and not all(name in fault for name in FAULT_FIELDS):
        problems.append('missing fault/reacquisition metrology')
    record.update((name, metrology.get(name, '')) for name in MEASURE_FIELDS)
    record.update((name, fault.get(name, '')) for name in FAULT_FIELDS)
    record.update(passed=not problems, diagnostic=' | '.join(problems))
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('csv', type=Path, nargs='+', help='characterized raw oscillator tables')
    parser.add_argument('--topology', required=True, help='exact topology label in each CSV')
    parser.add_argument('--raw-measure-at', help='select the RTL oscillator output in a multi-node PEX table')
    parser.add_argument('--rtl', type=Path, default=ROOT / 'src/pll.v',
                        help='PLL RTL to replay (default: src/pll.v)')
    parser.add_argument('--output', required=True, type=Path, help='per-case metrology CSV')
    parser.add_argument('--ref-ps', action='append', type=int, help='reference period override; repeatable')
    parser.add_argument('--bounds', action='store_true', help='also replay measured period extrema at median duty')
    parser.add_argument('--probe-half-quota', action='store_true',
                        help='also test around two and three raw ticks per nominal half-cycle')
    parser.add_argument('--fault-ref-ps', type=int, default=0, help='optional slow invalid step, e.g. 12000000')
    parser.add_argument('--track-cycles', type=int, default=4096)
    parser.add_argument('--jobs', type=int, default=4)
    args = parser.parse_args()
    refs = args.ref_ps or DEFAULT_REFS_PS
    if any(not 250_000 <= ref <= 1_000_000 for ref in refs):
        parser.error('reference periods must be 250000..1000000 ps')
    if args.jobs < 1 or args.track_cycles < 2048:
        parser.error('need at least one worker and 2048 observation cycles')
    if args.fault_ref_ps and args.fault_ref_ps < 8_000_000:
        parser.error('fault reference period must be >=8000000 ps')
    source_plants = []
    for path in args.csv:
        try:
            rows = list(plants(path, args.topology, args.bounds, args.raw_measure_at))
        except (KeyError, TypeError, ValueError) as exc:
            parser.error(f'{path}: invalid metrology CSV: {exc}')
        if not rows:
            parser.error(f'{path}: no static rows for topology {args.topology!r} at {args.raw_measure_at or "any node"}')
        source_plants.extend(rows)
    cases = ((plant, ref, exp, phase)
             for plant, exp in itertools.product(source_plants, (1, 2, 3))
             for ref in reference_points(plant, exp, refs, args.probe_half_quota)
             for phase in (1, ref // 3, ref - 1))
    columns = (*Plant.__slots__, 'ref_ps', 'multiplier', 'enable_offset_ps', 'track_cycles',
               'fault_ref_ps', *MEASURE_FIELDS, *FAULT_FIELDS, 'passed', 'diagnostic')
    passed = count = 0
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=args.output.parent) as tmp:
        netlist = Path(tmp) / 'pll_pvt.vvp'
        subprocess.run(['iverilog', '-g2012', '-s', 'pll_pvt_tb', '-o', netlist,
                        args.rtl, ROOT / 'src/dco.v', HERE / 'pll_pvt_tb.sv'], check=True)
        with args.output.open('w', newline='') as output, ThreadPoolExecutor(max_workers=args.jobs) as pool:
            writer = csv.DictWriter(output, fieldnames=columns)
            writer.writeheader()
            for record in pool.map(lambda case: run_case(netlist, args.track_cycles, args.fault_ref_ps, *case), cases):
                writer.writerow(record)
                count += 1
                passed += record['passed']
    print(f'{passed}/{count} closed-loop RTL replay cases passed; per-case metrology: {args.output}')
    return 0 if passed == count else 1


if __name__ == '__main__':
    raise SystemExit(main())
