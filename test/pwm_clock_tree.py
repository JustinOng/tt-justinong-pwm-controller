# SPDX-License-Identifier: Apache-2.0
"""Distributed routed load model for the selected PLL-to-PWM clock path."""

from collections import defaultdict, deque
from dataclasses import dataclass
from functools import lru_cache
from math import isfinite
import re

from characterize_dco import LIB


ODDR_MUX = 'pll.pll_phase_mux'
ODDR_DRIVER = 'pll.pll_output_driver'
SOURCE_MUX = 'clock_source_mux'
NATIVE_CORNERS = ('ss_125C_3v00', 'ss_n40C_3v00', 'tt_025C_3v30', 'ff_125C_3v60', 'ff_n40C_3v60')


@lru_cache(maxsize=6)
def receiver_caps(liberty):
    """Index receiver capacitances in pF, not the similarly named arc tables."""
    text = liberty.read_text()
    if not re.search(r'\bcapacitive_load_unit\s*\(\s*1\s*,\s*pf\s*\)', text, re.I):
        raise ValueError(f'Expected Liberty capacitances in pF: {liberty}')
    caps = {}
    cell = pin = None
    for m in re.finditer(r'^\s*(?:(cell|pin|pg_pin)\s*\(\s*(\w+)\s*\)\s*\{|capacitance\s*:\s*([^\s;]+)\s*;)',
                         text, re.MULTILINE):
        kind, name, cap = m.groups()
        if kind == 'cell':
            cell, pin = name, None
        elif kind:
            pin = name if kind == 'pin' else None
        elif cell and pin:
            caps[cell, pin] = float(cap)
    return caps


@dataclass(frozen=True)
class ClockTree:
    lines: tuple[str, ...]
    probes: dict[str, str]
    loads_pf: dict[str, float]
    cells: tuple[str, ...]
    spice: tuple
    liberties: tuple
    nets: tuple[str, ...]

    def deck(self):
        ports = 'i0 i1 sel mux_z driver_z ' + ' '.join(self.probes.values())
        return [f'.subckt routed_pwm {ports} vdd', *self.lines, '.ends routed_pwm']


def routed_pwm_tree(cells, spef, liberties, miller, pex, mux_spice, driver_spice):
    """Build one analog tree, driving both the PWM and other PLL branches.

    SPEF connections must exactly match the mapped netlist on every visited
    net. Model external aggressors as Miller-scaled shunts as in the release
    study; retain each distributed resistance and terminal load at its pin.
    """
    text = spef.read_text()
    for pattern in (r'^\*C_UNIT\s+1\s+PF\s*$', r'^\*R_UNIT\s+1\s+OHM\s*$', r'"PIN_CAP NONE"'):
        if not re.search(pattern, text, re.MULTILINE):
            raise ValueError(f'Expected OpenRCX pF/ohm extraction without pin capacitances: {spef}')
    names = {key: name.replace('\\', '') for key, name in re.findall(r'^(\*\d+)\s+(\S+)$', text, re.M)}
    blocks = {names.get(key, key): body for key, body in
              re.findall(r'^\*D_NET\s+(\S+)[^\n]*\n(.*?)^\*END', text, re.M | re.S)}
    attached = defaultdict(set)
    for instance, (kind, pins) in cells.items():
        for pin, net in pins.items():
            attached[net].add((instance, pin, kind))
    source_type, source_ports = cells[SOURCE_MUX]
    if (source_type != LIB + '__mux2_2' or source_ports.get('S') != 'pll_selected'
            or source_ports.get('Z') != 'core.clk' or source_ports.get('I0') == source_ports.get('I1')):
        raise ValueError('Expected the frozen source mux with I1 selecting the PLL and Z driving core.clk')

    caps = [receiver_caps(p) for p in liberties]
    lines, bindings, active, probes, loads, nets = [], {}, {}, {}, {}, {}
    spice = {cells[ODDR_MUX][0]: mux_spice, cells[ODDR_DRIVER][0]: driver_spice}
    pending = deque([(ODDR_MUX, False)])
    seen_source = False

    def node(raw):
        if raw not in bindings:
            bindings[raw] = f'n{len(bindings)}'
        return bindings[raw]

    while pending:
        driver, pwm = pending.popleft()
        net = cells[driver][1]['Z']
        if net in nets:
            raise ValueError(f'Clock tree loops or repeats {net}')
        nets[net] = driver
        if net not in blocks:
            raise ValueError(f'Missing routed clock net {net} in {spef}')
        sections = {'*CONN': [], '*CAP': [], '*RES': []}
        section = None
        for line in blocks[net].splitlines():
            tokens = line.split()
            if not tokens:
                continue
            if tokens[0] in sections:
                section = tokens[0]
            elif section is None:
                raise ValueError(f'Missing SPEF section on {net}: {line}')
            else:
                sections[section].append(tokens)

        # Resolve aliases before creating elements so the driver observations
        # and the subcircuit ports name the actual physical pin nodes.
        pins = {}
        drivers = []
        for entry in sections['*CONN']:
            typ, raw, direction, device, cell, *_ = entry
            if typ != '*I' or device != '*D' or direction not in ('I', 'O'):
                raise ValueError(f'Unexpected clock connection on {net}: {entry}')
            number, pin = raw.rsplit(':', 1)
            instance = names[number]
            if raw in pins:
                raise ValueError(f'Duplicate clock pin on {net}: {raw}')
            pins[raw] = instance, pin, cell
            if direction == 'O':
                drivers.append((instance, pin))
                if instance == ODDR_MUX:
                    bindings[raw] = 'mux_z'
                elif instance == ODDR_DRIVER:
                    bindings[raw] = 'driver_z'
        if set(pins.values()) != attached[net] or drivers != [(driver, 'Z')]:
            missing = sorted(attached[net] - set(pins.values()))
            raise ValueError(f'SPEF/netlist mismatch or wrong driver on {net}; missing pins {missing}')

        graph = defaultdict(set)
        for _, a, b, value in sections['*RES']:
            r = float(value)
            if not isfinite(r) or r < 0:
                raise ValueError(f'Invalid routed resistance on {net}: {value}')
            lines.append(f'R{len(lines)} {node(a)} {node(b)} {max(r, .001):.12g}')
            graph[a].add(b)
            graph[b].add(a)
        root = next(raw for raw, (instance, pin, _) in pins.items() if (instance, pin) == (driver, 'Z'))
        own = {root}
        stack = [root]
        while stack:
            neighbours = graph[stack.pop()] - own
            own.update(neighbours)
            stack.extend(neighbours)
        if (graph.keys() | pins.keys()) - own:
            raise ValueError(f'Disconnected distributed clock nodes on {net}')
        for _, a, *rest in sections['*CAP']:
            if len(rest) == 1 and a in own:
                b, value, factor = '0', rest[0], 1.
            elif len(rest) == 2 and (a in own or rest[0] in own):
                b, value = rest
                if a in own and b in own:
                    b, factor = node(b), 1.
                else:
                    a, b, factor = (a if a in own else b), '0', miller
            else:
                raise ValueError(f'Could not locate routed capacitance on {net}: {a} {rest}')
            c = float(value) * factor
            if not isfinite(c) or c < 0:
                raise ValueError(f'Invalid routed capacitance on {net}: {value}')
            if c:
                lines.append(f'C{len(lines)} {node(a)} {b} {c:.12g}p')

        for raw, (instance, pin, cell) in pins.items():
            z = node(raw)
            kind = cell.removeprefix(LIB + '__').rsplit('_', 1)[0]
            if instance == driver:
                active.setdefault(instance, {})['Z'] = z
            elif (kind in ('clkbuf', 'buf') and pin == 'I') or (instance == SOURCE_MUX and pin == 'I1'):
                active.setdefault(instance, {})[pin] = z
                pending.append((instance, pwm or instance == SOURCE_MUX))
                seen_source |= instance == SOURCE_MUX
                spice.setdefault(cell, pex / f'{cell}.spice')
            else:
                ff_clock = kind in ('dffq', 'dffrnq', 'dffsnq', 'sdffq') and pin == 'CLK'
                if not (ff_clock or (kind == 'and3' and pin == 'A2' and pwm)):
                    raise ValueError(f'Unexpected routed clock load: {instance}/{pin} ({cell})')
                c = max(cap[cell, pin] for cap in caps)
                if not isfinite(c) or c <= 0:
                    raise ValueError(f'Invalid receiver capacitance at {instance}/{pin}: {c}')
                name = f'{instance}/{pin}'
                loads[name] = c
                lines.append(f'C{len(lines)} {z} 0 {c:.12g}p')
                if pwm and ff_clock:
                    probes[name] = z

    if not seen_source or not probes or len(set(probes.values())) != len(probes):
        raise ValueError('Missing or ambiguous PWM clock-sink coverage')
    active[ODDR_MUX].update(I0='i0', I1='i1', S='sel')
    active[SOURCE_MUX].update(I0='0', S='vdd')
    for index, (instance, pins) in enumerate(active.items()):
        cell = cells[instance][0]
        order = ('I0', 'I1', 'S', 'Z') if 'I1' in pins else ('I', 'Z')
        lines.append(f'X{index} ' + ' '.join(pins[p] for p in order) + f' vdd vdd 0 0 {cell}')
        path = spice[cell]
        decl = re.search(r'^\.subckt\s+' + re.escape(cell) + r'\s+([^\n]+)', path.read_text(), re.M | re.I)
        if not decl or tuple(decl[1].upper().split()) != (*order, 'VDD', 'VNW', 'VPW', 'VSS'):
            raise ValueError(f'Unexpected extracted port order for {cell} in {path}')
    return ClockTree(tuple(lines), probes, loads, tuple(active), tuple(spice.values()), tuple(liberties), tuple(nets))
