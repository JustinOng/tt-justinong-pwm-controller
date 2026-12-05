#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Sweep a routed ODDR selector's extracted-cell 50%-crossing aperture.

The physical-proof log supplies directional center gaps and Liberty pin
slews. Use the netlist, SPEF, and Liberty from that exact proof corner.
With --tree-spice, native extracted cells drive the distributed SPEF tree
through the selected PLL source mux to each PWM clock pin. Otherwise the
mux output and clock root use the lumped release fixture. Signed offsets
measure each receiver against a stable-data replay at the same PVT, select
polarity and slew. The reported ranges enclose the
sampled grid, not unmodeled process variation or all analog trajectories.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
from hashlib import sha256
from itertools import product
import json
from math import ceil, floor, isfinite
import os
from pathlib import Path
import re
import subprocess

from characterize_dco import CORNER, LIB, crossings
from pwm_clock_tree import NATIVE_CORNERS, receiver_caps, routed_pwm_tree


EDGES = ('rise', 'fall')
OPPOSITE = dict(zip(EDGES, reversed(EDGES)))
APERTURE_TAG = 'ODDR_APERTURE_NS'
PWM_OFFSET_TAG = 'ODDR_PWM_SINK_EDGE_OFFSET_NS'
TREE_BATCH_LIMIT = 4
TREE_POST_SELECT_NS = 12.
SETTLED_WINDOW_NS = 1.
SETTLED_RAIL_FRACTION = .01


def read_aperture(path, *, require_clock_sweep=False):
    result, swept = {}, {}
    for line in path.read_text().splitlines():
        terms = line.split()
        if require_clock_sweep and terms[:1] == ['ODDR_CLKQ_SWEEP_NS']:
            _, pin, lane, edge, _, _, lo, hi, *_ = terms
            if (pin, lane) in {('pll.oddr_low_ff/CLK', 'rise'), ('pll.oddr_high_ff/CLKN', 'fall')}:
                if (lane, edge) in swept:
                    raise ValueError(f'Duplicate clock-to-Q sweep for {lane} {edge} in {path}')
                swept[lane, edge] = (float(lo), float(hi))
        if not terms or terms[0] != APERTURE_TAG:
            continue
        _, lane, edge, *values = terms
        values = tuple(map(float, values))
        if (lane not in EDGES or edge not in EDGES or (lane, edge) in result or len(values) != 8
                or any(not isfinite(v) or v <= 0 for v in values)
                or any(values[i] > values[i+1] for i in range(0, 8, 2))):
            raise ValueError(f'Invalid or duplicate directional aperture row: {line}')
        result[lane, edge] = values
    if set(result) != set(product(EDGES, repeat=2)):
        raise ValueError(f'Missing {APERTURE_TAG} rows in {path}')
    if require_clock_sweep and swept != {key: row[6:8] for key, row in result.items()}:
        raise ValueError(f'{path}: aperture data slews must match the corrected clock-to-Q sweeps')
    return result


def netlist_cells(path):
    cells = {}
    for cell, name, ports in re.findall(r'\b(\w+)\s+(\\?[^\s(]+)\s*\(([^;]+)\);', path.read_text()):
        pins = dict(re.findall(r'\.(\w+)\s*\(\s*(\\?[^\s)]+)\s*\)', ports))
        if pins:
            cells[name.lstrip('\\')] = cell, {p: n.lstrip('\\') for p, n in pins.items()}
    return cells


def routed_loads(nl, spef, liberty, miller=1.):
    cells = netlist_cells(nl)
    mux_type, mux = cells['pll.pll_phase_mux']
    driver_type, driver = cells['pll.pll_output_driver']
    if mux_type != LIB + '__mux2_1' or driver_type != LIB + '__clkbuf_2' or mux['Z'] != driver['I']:
        raise ValueError('Unsupported physical mux or driver connection')
    for pin, expected in [('I0', 'pll.oddr_low_ff'), ('I1', 'pll.oddr_high_ff')]:
        if mux[pin] != cells[expected][1]['Q']:
            raise ValueError(f'Unexpected ODDR data topology at {pin}')
    if mux['S'] != cells['pll.oddr_word_driver'][1]['Z']:
        raise ValueError('Expected selector on the routed ODDR word branch')
    text = spef.read_text()
    match = re.search(r'^\*C_UNIT\s+([\d.]+)\s+(PF|FF)\s*$', text, re.MULTILINE)
    if not match:
        raise ValueError('Expected a pF or fF SPEF capacitance unit')
    mult = float(match[1]) * (1000 if match[2] == 'PF' else 1)
    names = {key: name.replace('\\', '') for key, name in
             re.findall(r'^\*(\d+)\s+(\S+)$', text, re.MULTILINE)}
    numbers = {name: key for key, name in names.items()}
    caps = receiver_caps(liberty)

    def load(net, expected_driver):
        number = numbers[net]
        match = re.search(rf'^\*D_NET \*{number} (\S+)\s*\n(.*?)(?=^\*END)', text, re.MULTILINE | re.DOTALL)
        if not match:
            raise ValueError(f'Missing extracted net {net}')
        total = float(match[1]) * mult
        if miller != 1.:
            cap_block = match[2].partition('*CAP')[2].partition('*RES')[0]
            coupling = sum(float(tokens[3]) for line in cap_block.splitlines()
                           if len(tokens := line.split()) == 4)
            total = max(0., total + (miller-1.) * coupling * mult)
        pins = [(names[key], pin, direction, cell) for key, pin, direction, cell in
                re.findall(r'^\*I \*(\d+):(\w+) ([IO]) \*D (\w+)(?:[ \t].*)?$', match[2], re.MULTILINE)]
        drivers, sinks = [], []
        for instance, pin, direction, cell in pins:
            if cells.get(instance, (None, {}))[0] != cell or cells[instance][1].get(pin) != net:
                raise ValueError(f'Netlist/SPEF mismatch on {net}: {instance}/{pin}')
            (drivers if direction == 'O' else sinks).append((instance, pin, cell))
        if len(drivers) != 1 or drivers[0][:2] != expected_driver or not sinks:
            raise ValueError(f'Missing physical driver or loads on {net}')
        return total, sinks

    mux_wire, mux_sinks = load(mux['Z'], ('pll.pll_phase_mux', 'Z'))
    if [sink[:2] for sink in mux_sinks] != [('pll.pll_output_driver', 'I')]:
        raise ValueError('Expected exactly the extracted clock buffer on mux Z')
    driver_wire, driver_sinks = load(driver['Z'], ('pll.pll_output_driver', 'Z'))
    return dict(mux_wire_ff=mux_wire, driver_wire_ff=driver_wire,
                driver_load_ff=driver_wire + sum(1000 * caps[cell, pin] for _, pin, cell in driver_sinks),
                driver_sinks=driver_sinks, coupling_factor=miller)


def interpolated(interval, subdivisions):
    lo, hi = interval
    return sorted({lo + (hi - lo)*i/subdivisions for i in range(subdivisions+1)})


def liberty_ramp_scale(liberty):
    """Full linear ramp / table transition, separately for each polarity."""
    text = liberty.read_text().split('cell(', 1)[0]

    def attr(name):
        values = re.findall(rf'^\s*{name}\s*:\s*([^;]+);', text, re.M)
        if len(values) != 1 or not isfinite(value := float(values[0])):
            raise ValueError(f'{liberty}: expected one finite {name}')
        return value

    derate = attr('slew_derate_from_library')
    scales = {}
    for edge in EDGES:
        lo, hi = (attr(f'slew_{end}_threshold_pct_{edge}') for end in ('lower', 'upper'))
        if not 0 <= lo < hi <= 100 or derate <= 0:
            raise ValueError(f'{liberty}: invalid {edge} slew convention')
        scales[edge] = derate * 100 / (hi - lo)
    return scales


def ramp(name, old, new, at, *, duration):
    half = duration / 2
    return f'V{name} {name} 0 PWL(0 {old:g} {at-half:.9f}n {old:g} {at+half:.9f}n {new:g})'


def scenario_grid(aperture, lane, edge, subdivisions):
    incoming = aperture[OPPOSITE[lane], edge]
    for changes in (False, True):
        outgoing_edge = edge if changes else OPPOSITE[edge]
        outgoing = aperture[lane, outgoing_edge]
        before = interpolated(incoming[2:4], subdivisions)
        after = interpolated(outgoing[0:2], subdivisions)
        s_values = sorted(set(outgoing[4:6]))
        d_values = sorted(set(incoming[6:8]))
        old_values = sorted(set(outgoing[6:8]))
        for s_slew in s_values:
            yield changes, s_slew, 0., 0., 0., 0., 'stable'
            for b, d in product(before, d_values):
                yield changes, s_slew, b, 0., d, 0., 'incoming'
            for a, old in product(after, old_values):
                yield changes, s_slew, 0., a, 0., old, 'outgoing'
            for b, a, d, old in product(before, after, d_values, old_values):
                yield changes, s_slew, b, a, d, old, 'paired'


def simulate(args, loads, aperture, lane, edge, tree):
    model = CORNER[args.corner][0]
    voltage = args.voltage_v
    # Ramp starts no earlier than 0.5 ns; add quiet time after the last input
    # has reached its final rail so all output threshold crossings are observed.
    scale = args.ramp_scale
    largest_half = max(scale.values()) / 2
    incoming = max(row[3] + max(row[6:8]) * largest_half for row in aperture.values())
    outgoing = max(row[1] + max(row[6:8]) * largest_half for row in aperture.values())
    select_half = max(max(row[4:6]) * largest_half for row in aperture.values())
    center = .5 + max(incoming, select_half)
    duration = center + max(outgoing, select_half) + 5.
    if tree:
        duration = max(duration, center + TREE_POST_SELECT_NS)
    batch_size = min(args.batch_size, TREE_BATCH_LIMIT) if tree else args.batch_size
    nodes = ('mux_z', 'driver_z', *(tree.probes if tree else ()))
    includes = tree.spice if tree else (args.mux_spice, args.driver_spice)
    path = args.work / f'{lane}-{edge}'
    path.mkdir()
    scenarios = list(scenario_grid(aperture, lane, edge, args.subdivisions))
    rows, baseline = [], {}
    run_batches = {}
    for i, row in enumerate(scenarios):
        run_batches.setdefault(row[1], []).append((i, row))
    for batch_no, (s_slew, batch) in enumerate(run_batches.items()):
        # Stable-data cases come first within each select-slew group.
        for chunk_no, start in enumerate(range(0, len(batch), batch_size)):
            chunk = batch[start:start + batch_size]
            deck_dir = path / f'{batch_no}-{chunk_no}'
            deck_dir.mkdir()
            lines = ['* Extracted mux directional aperture', f'.include "{args.pdk}/libs.tech/ngspice/design.ngspice"',
                     f'.lib "{args.pdk}/libs.tech/ngspice/sm141064.ngspice" {model}', f'.temp {args.temperature_c:g}',
                     '.options method=gear klu' + (' reltol=.0001' if tree else ''),
                     f'Vdd vdd 0 {voltage:g}']
            lines.extend(f'.include "{p}"' for p in includes)
            if tree:
                lines.append(f'.include "{args.work / "pwm-tree.cir"}"')
            vs = voltage if lane == 'rise' else 0.
            lines.append(ramp('s', voltage-vs, vs, center, duration=s_slew * scale[lane]))
            bits = voltage if edge == 'rise' else 0.
            vectors = []
            for i, (changes, _, before, after, d_slew, old_slew, _) in chunk:
                old = voltage-bits if changes else bits
                lines.append(ramp(f'd{i}', voltage-bits, bits, center-before, duration=d_slew * scale[edge])
                             if before else f'Vd{i} d{i} 0 {bits:g}')
                old_edge = edge if changes else OPPOSITE[edge]
                lines.append(ramp(f'p{i}', old, voltage-old, center+after, duration=old_slew * scale[old_edge])
                             if after else f'Vp{i} p{i} 0 {old:g}')
                i0, i1 = (f'p{i}', f'd{i}') if lane == 'rise' else (f'd{i}', f'p{i}')
                outputs = [f'm{i}', f'o{i}']
                if tree:
                    outputs.extend(f'q{i}_{j}' for j in range(len(tree.probes)))
                    lines.append(f'Xtree{i} {i0} {i1} s {" ".join(outputs)} vdd routed_pwm')
                else:
                    lines.extend([f'Xm{i} {i0} {i1} s m{i} vdd vdd 0 0 {LIB}__mux2_1',
                                  f'Cm{i} m{i} 0 {loads["mux_wire_ff"]:g}f',
                                  f'Xb{i} m{i} o{i} vdd vdd 0 0 {LIB}__clkbuf_2',
                                  f'Co{i} o{i} 0 {loads["driver_load_ff"]:g}f'])
                vectors.extend(f'v({node})' for node in outputs)
            saved = ' '.join(vectors)
            lines.extend([f'.save v(s) {saved}', f'.tran {args.step_ps:g}p {duration:.9f}n 0 {args.step_ps:g}p',
                          '.control', 'set num_threads=1', 'set wr_singlescale', 'set wr_vecnames',
                          'set numdgt=12', 'run',
                          f'wrdata wave.tsv v(s) {saved}', 'quit', '.endc', '.end'])
            (deck_dir / 'aperture.cir').write_text('\n'.join(lines) + '\n')
            with (deck_dir / 'ngspice.log').open('w') as log:
                subprocess.run([args.ngspice, '-n', '-b', 'aperture.cir'], cwd=deck_dir, stdout=log,
                               stderr=subprocess.STDOUT, timeout=args.timeout, check=True,
                               env={**os.environ, 'OMP_NUM_THREADS': '1'})
            wave_path = deck_dir / 'wave.tsv'
            with wave_path.open() as raw:
                if raw.readline().split() != ['time', 'v(s)', *vectors]:
                    raise ValueError(f'Unexpected transient vectors in {deck_dir}')
                wave = [(float(t)*1e9, *map(float, values)) for t, *values in map(str.split, raw)]
            if (not wave or wave[-1][0] < duration-0.001
                    or any(len(row) != len(vectors) + 2 or not all(map(isfinite, row)) for row in wave)):
                raise ValueError(f'Incomplete or nonfinite transient in {deck_dir}')
            select = crossings(wave, 1, voltage/2)
            if len(select) != 1 or select[0][1] != (lane == 'rise'):
                raise ValueError(f'Invalid select stimulus in {deck_dir}')
            tail = [row for row in wave if row[0] >= duration - SETTLED_WINDOW_NS]
            batch_start = len(rows)
            for index, (_, (changes, ss, before, after, ds, old_slew, pattern)) in enumerate(chunk):
                for sub, node in enumerate(nodes):
                    col = 2 + len(nodes)*index + sub
                    edges = crossings(wave, col, voltage/2)
                    good = ((wave[0][col] >= voltage/2) == ((bits == 0) if changes else (bits != 0))
                            and [rise for _, rise in edges] == ([edge == 'rise'] if changes else []))
                    tail_error = max(abs(row[col] - bits) for row in tail)
                    good &= tail_error <= voltage * SETTLED_RAIL_FRACTION
                    delay = edges[0][0] - select[0][0] if good and changes else None
                    if delay is not None and pattern == 'stable':
                        baseline[node, ss] = delay
                    reference = baseline.get((node, ss))
                    good &= not changes or reference is not None
                    delta = delay - reference if delay is not None and reference is not None else None
                    margin = min((v[col]-voltage/2 if bits else voltage/2-v[col]) for v in wave) if not changes else None
                    rows.append(dict(select_edge=lane, output_edge=edge, node=node, toggles=changes, pattern=pattern,
                                     before_ns=before, after_ns=after, select_slew_ns=ss, incoming_slew_ns=ds,
                                     outgoing_slew_ns=old_slew, crossings=len(edges), passed=good,
                                     static_margin_v=margin, final_rail_error_v=tail_error, delay_ns=delay, delta_ns=delta))
            if not args.keep_waves and all(row['passed'] for row in rows[batch_start:]):
                wave_path.unlink()
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name, description in [('pdk', 'installed GF180 PDK directory'), ('proof', 'STA report with ODDR_APERTURE_NS'),
                              ('liberty', 'Liberty used by the directional proof'), ('netlist', 'routed Verilog netlist'),
                              ('spef', 'routed SPEF for the proof corner'), ('mux-spice', 'extracted GF180 mux2_1'),
                              ('driver-spice', 'extracted GF180 clkbuf_2'), ('work', 'new output directory')]:
        parser.add_argument(f'--{name}', type=Path, required=True, help=description)
    parser.add_argument('--corner', choices=CORNER, required=True)
    parser.add_argument('--tree-spice', type=Path, help='directory of the matching downstream cell-PEX variant')
    parser.add_argument('--miller', type=float, choices=(0., 1., 2.), default=1.,
                        help='scale SPEF external coupling to grounded shunt capacitance')
    parser.add_argument('--pwm-sink-count', type=int, default=62,
                        help='required number of PWM register clock pins with --tree-spice (default: frozen route)')
    parser.add_argument('--keep-waves', action='store_true', help='keep complete waveforms after successful batches')
    parser.add_argument('--temperature-c', type=float)
    parser.add_argument('--voltage-v', type=float)
    parser.add_argument('--subdivisions', type=int, default=3)
    parser.add_argument('--step-ps', type=float, default=10.)
    parser.add_argument('--round-ns', type=float, default=.001, help='signed outward rounding quantum')
    parser.add_argument('--ngspice', default='ngspice')
    parser.add_argument('--jobs', type=int, default=4)
    parser.add_argument('--batch-size', type=int, default=32)
    parser.add_argument('--timeout', type=float, default=240., help='maximum seconds per ngspice batch')
    args = parser.parse_args()
    source_names = ('proof', 'liberty', 'netlist', 'spef', 'mux_spice', 'driver_spice')
    for name in ('pdk', 'work', *source_names):
        setattr(args, name, getattr(args, name).resolve())
    model, voltage, temp = CORNER[args.corner]
    if args.temperature_c is None:
        args.temperature_c = temp
    if args.voltage_v is None:
        args.voltage_v = voltage
    if (min(args.jobs, args.subdivisions, args.batch_size, args.pwm_sink_count) < 1
            or any(not isfinite(v) or v <= 0 for v in (args.timeout, args.step_ps, args.round_ns, args.voltage_v))
            or not isfinite(args.temperature_c)):
        parser.error('invalid sweep grid, voltage, temperature or runtime limits')
    for name in source_names:
        if not getattr(args, name).is_file():
            parser.error(f'missing input --{name.replace("_", "-")}')
    model_files = [args.pdk / 'libs.tech/ngspice' / file for file in ('design.ngspice', 'sm141064.ngspice')]
    if not all(file.is_file() for file in model_files):
        parser.error('missing installed GF180 transistor model files')
    spice_version = subprocess.run([args.ngspice, '--version'], capture_output=True, text=True)
    if spice_version.returncode:
        parser.error('invalid ngspice executable')
    aperture = read_aperture(args.proof, require_clock_sweep=bool(args.tree_spice) and args.corner not in ('fs', 'sf'))
    args.ramp_scale = liberty_ramp_scale(args.liberty)
    loads = routed_loads(args.netlist, args.spef, args.liberty, args.miller)
    tree = None
    if args.tree_spice:
        pex = args.tree_spice.resolve()
        if not pex.is_dir():
            parser.error('missing downstream extracted cell directory --tree-spice')
        # No native Liberty exists for the FS/SF transistor corners. Use the
        # release mixed-corner policy: the maximum per pin across all five.
        lib_dir = args.pdk / 'libs.ref' / LIB / 'lib'
        liberties = (tuple(lib_dir / f'{LIB}__{name}.lib' for name in NATIVE_CORNERS)
                     if args.corner in ('fs', 'sf') else (args.liberty,))
        tree = routed_pwm_tree(netlist_cells(args.netlist), args.spef, liberties, args.miller,
                               pex, args.mux_spice, args.driver_spice)
        if len(tree.probes) != args.pwm_sink_count:
            parser.error(f'expected {args.pwm_sink_count} routed PWM clock sinks; found {len(tree.probes)}')
    args.work.mkdir(parents=True)
    inputs = {name: getattr(args, name) for name in source_names}
    inputs.update({p.name: p for p in model_files})
    if tree:
        (args.work / 'pwm-tree.cir').write_text('\n'.join(tree.deck()) + '\n')
        inputs.update({p.name: p for p in (*tree.spice, *tree.liberties)})
    provenance = dict(inputs={key: dict(path=str(p), sha256=sha256(p.read_bytes()).hexdigest()) for key, p in inputs.items()},
                      model=model, voltage_v=args.voltage_v, temperature_c=args.temperature_c, loads=loads,
                      ramp_duration_per_liberty_slew=args.ramp_scale,
                      subdivisions=args.subdivisions, step_ps=args.step_ps, round_ns=args.round_ns,
                      gap_inputs=list(aperture.items()), miller=args.miller,
                      batch_size=min(args.batch_size, TREE_BATCH_LIMIT) if tree else args.batch_size,
                      settled_window_ns=SETTLED_WINDOW_NS, settled_rail_fraction=SETTLED_RAIL_FRACTION,
                      ngspice_version=spice_version.stdout.strip())
    if tree:
        provenance['pwm_tree'] = dict(active_instances=tree.cells, routed_nets=tree.nets,
                                      terminal_loads_pf=tree.loads_pf, pwm_sinks=tuple(tree.probes),
                                      pwm_sink_count=len(tree.probes), selected_source='clock_source_mux/I1',
                                      unselected_input=0, select_tied_high=True, minimum_post_select_ns=TREE_POST_SELECT_NS,
                                      reltol=.0001, receiver_liberties=[str(p) for p in tree.liberties])
    (args.work / 'provenance.json').write_text(json.dumps(provenance, indent=2, sort_keys=True) + '\n')
    with ThreadPoolExecutor(args.jobs) as executor:
        futures = [executor.submit(simulate, args, loads, aperture, s, e, tree) for s, e in product(EDGES, repeat=2)]
        rows = [row for job in futures for row in job.result()]
    with (args.work / 'summary.csv').open('w', newline='') as out:
        writer = csv.DictWriter(out, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)
    errors = [row for row in rows if not row['passed']]
    if errors:
        raise SystemExit(f'{len(errors)} invalid clock cases; no margin report generated, see summary.csv')
    report = [f'ODDR_APERTURE_PROVENANCE {args.work / "provenance.json"}', f'ODDR_APERTURE_SAMPLES {len(rows)}']
    report.extend(f'{APERTURE_TAG} {s} {e} ' + ' '.join(map(str, aperture[s, e]))
                  for s, e in product(EDGES, repeat=2))
    groups = [('ODDR_EDGE_OFFSET_NS', {'driver_z'})]
    if tree:
        groups.append((PWM_OFFSET_TAG, tree.probes))
        report.append(f'ODDR_PWM_SINK_COUNT {len(tree.probes)}')
    for tag, nodes in groups:
        for s, e in product(EDGES, repeat=2):
            deltas = [r['delta_ns'] for r in rows if r['select_edge'] == s and r['output_edge'] == e
                      and r['node'] in nodes and r['delta_ns'] is not None]
            if not deltas:
                raise ValueError(f'Missing {tag} samples for {s}/{e}')
            lo = min(0., floor(min(deltas)/args.round_ns)*args.round_ns)
            hi = max(0., ceil(max(deltas)/args.round_ns)*args.round_ns)
            report.append(f'{tag} {s} {e} {lo:.9f} {hi:.9f}')
    text = '\n'.join(report) + '\n'
    (args.work / 'offsets.log').write_text(text)
    print(text, end='')


if __name__ == '__main__':
    main()
