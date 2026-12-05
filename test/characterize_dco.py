#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Enabled-ring transient metrology with GF180D device and 7t5v0 cell SPICE.

A wire load adds shunt capacitance to intrinsic cell/input loads. Cell PEX
adds internal parasitics separately. Even with measured SPEF net totals,
these fixtures do not reproduce routed coupling or distributed resistance.

For a routed fixed-ring wire profile, map local nodes `enable`, `tap_0`
(feedback gate output), `tap_1` onward (delay outputs), `inv0`–`inv2`,
`out_gate`, `out`, and any `out_rootN` to the corresponding SPEF net names.
The maps dco_fixed_spef.json and dco_fixed_ba_spef.json cover the raw ring.
Pass the same route's mapped Verilog to --clock-netlist and --measure-at all
to observe noninverting CTS branches and add terminal clock/select-pin loads.
Data inputs are held constant. An ICG branch may be held inactive or active,
or its enable can toggle at specified times with the branch connected.
This is not a PLL simulation.

Periods and pulse widths are measured at half supply. Startup is recorded
from the local buffer output and from the external enable, both at half supply.
"""

import argparse
import csv
from collections import Counter, defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import itertools
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys


CORNER = {
    "ff": ("ff", 3.60, -40),
    "tt": ("typical", 3.30, 25),
    "ss": ("ss", 3.00, 125),
    "fs": ("fs", 3.00, 125),
    "sf": ("sf", 3.00, 125),
}
LIB = "gf180mcu_fd_sc_mcu7t5v0"
IDLE_NS = 20
ENABLE_EDGE_NS = 0.2


@dataclass(frozen=True)
class Topology:
    fixed: tuple[str, ...]
    tunable: tuple[str, ...]


TOPOLOGY = {
    "baseline": Topology(("dlyc_1",) * 4, ("dlyb_1",) * 15),
    "fixed-b": Topology(("dlyb_1",), ()),
    "fixed-ba": Topology(("dlyb_1", "dlya_1"), ()),
    "fixed-c": Topology(("dlyc_1",), ()),
}


def gray(code):
    return code ^ (code >> 1)


def spef_wire_caps(spef, coupling_factor=1.0):
    """Read SPEF wire totals as shunts, optionally rescaling explicit coupling."""
    text = spef.read_text().replace("\\", "")
    if not re.search(r"^\*C_UNIT\s+1\s+PF$", text, re.MULTILINE):
        raise ValueError("expected SPEF capacitance units of 1 PF")
    names = dict(re.findall(r"^(\*\d+)\s+(\S+)$", text, re.MULTILINE))
    if coupling_factor == 1.0:
        return {names.get(net, net): 1000 * float(value)
                for net, value in re.findall(r"^\*D_NET\s+(\S+)\s+(\S+)$", text, re.MULTILINE)}
    caps = {}
    for net, value, section in re.findall(
            r"^\*D_NET\s+(\S+)\s+(\S+)[^\n]*\n(.*?)^\*END", text, re.MULTILINE | re.DOTALL):
        _, cap_header, body = section.partition("*CAP\n")
        explicit = (row.split() for row in body.split("*RES", 1)[0].splitlines()) if cap_header else ()
        coupling = sum(float(row[-1]) for row in explicit if len(row) == 4)
        caps[names.get(net, net)] = 1000 * max(0.0, float(value) + (coupling_factor - 1) * coupling)
    return caps


def baseline_wire_caps(spef):
    caps = spef_wire_caps(spef)
    required = {"enable": "pll.dco.oscillator_enable", "guard": "pll.dco.guard_clock",
                "guard_root": "clknet_0_pll.dco.guard_clock",
                "guard_leaf": "clknet_1_0__leaf_pll.dco.guard_clock",
                "guard_other": "clknet_1_1__leaf_pll.dco.guard_clock",
                "out_gate": "_0031_", "out": "pll.clk_pll"}
    required.update({f"tap_{i}": f"pll.dco.delay_chain[{i}]" for i in range(20)})
    required.update({f"inv{i}": f"pll.dco.ring_stage[{i}]" for i in range(3)})
    required.update({f"sel{i}": f"pll.dco.tune_active[{i}]" for i in range(4)})
    required.update({f"mux_{level}_{i}": f"pll.dco.mux_l{level + 1}[{i}]"
                     for level in range(3) for i in range(8 >> level)})
    required["mux_3_0"] = "pll.dco.mux_l4"
    return {local: caps[net] for local, net in required.items()}


def routed_clock_tree(netlist, raw_net, icg_enabled=False, depth_limit=None, icg_enable_node="vdd"):
    """Model routed branches, including their electrical loading with ICGs held off."""
    source = netlist.read_text().replace("\\", "")
    inst_re = rf"\b{LIB}__(\w+)\s+(\S+)\s*\(([^;]+)\);"
    users = defaultdict(list)
    for kind, inst, connections in re.findall(inst_re, source):
        pins = dict(re.findall(r"\.(\w+)\(\s*(\S+?)\s*\)", connections))
        for port, net in pins.items():
            users[net].append((kind, inst, port, pins))
    nets = {raw_net: "out"}
    pending = deque([(raw_net, 0, True)])
    loads = []
    terminal = {
        "dffq": ("CLK", "0"),
        "dffnq": ("CLKN", "0"),
        "dffrnq": ("CLK", "0", "vdd"),
        "dffsnq": ("CLK", "0", "vdd"),
        "sdffq": ("CLK", "0", "0", "0"),
        "mux2": ("S", "0", "0"),
    }
    def drives_clock(kind, port):
        return port == "Z" or (kind.startswith("icgtp_") and port == "Q")

    while pending:
        net, depth, active = pending.popleft()
        local = nets[net]
        sinks = Counter()
        attached = users[net]
        if sum(drives_clock(kind, port) for kind, _, port, _ in attached) != 1 or len(attached) < 2:
            raise ValueError(f"expected one clock driver and clock loads on {net}")
        for kind, inst, port, pins in attached:
            if drives_clock(kind, port):
                continue
            family = kind.rsplit("_", 1)[0]
            is_buffer = port == "I" and family in ("clkbuf", "buf")
            is_gate = port == "CLK" and family == "icgtp"
            if is_buffer or is_gate:
                output = pins["Z" if is_buffer else "Q"]
                if output in nets:
                    raise ValueError(f"clock cell {inst} loops or drives an existing clock net")
                output_active = active and (is_buffer or icg_enabled)
                prefix = "rclk" if output_active else "rhalt"
                dest = f"{prefix}{len(nets)}"
                nets[output] = dest
                if depth_limit is None or depth < depth_limit:
                    pending.append((output, depth + 1, output_active))
                enable = icg_enable_node if icg_enabled else "0"
                pins = (local, dest) if is_buffer else (local, enable, "0", dest)
                loads.append((kind, pins, 1))
            elif family in terminal and port == terminal[family][0]:
                sinks[kind] += 1
            else:
                raise ValueError(f"unsupported clock load {inst}/{port} ({kind}) on {net}")
        for kind, count in sinks.items():
            pins = (*terminal[kind.rsplit("_", 1)[0]][1:], local, f"unused{len(loads)}")
            loads.append((kind, pins, count))
    return nets, loads


def ring_deck(pdk, topology, pvt, code, wire_ff, output_ff, duration, change, caps,
              cell_spice, klu, clock_roots, root_sinks, observations, clock_tree, max_step, reltol,
              icg_toggle):
    """Generate the enabled ring and its observation path using PDK subcircuits."""
    corner, model, vdd, temp = pvt
    cells = pdk / "libs.ref" / LIB / "spice" / f"{LIB}.spice"
    models = pdk / "libs.tech/ngspice"
    load_desc = "SPEF net totals" if caps else f"{wire_ff:g} fF shunt per ring net"
    deck = [f"* {corner}, code {code}, {load_desc}",
            f'.include "{models / "design.ngspice"}"',
            f'.lib "{models / "sm141064.ngspice"}" {model}', f".temp {temp}",
            f".option method=gear{' klu' if klu else ''} reltol={reltol:g}", f"Vrail vdd 0 {vdd}",
            f"Venable en 0 PWL(0 0 {IDLE_NS}n 0 {IDLE_NS + ENABLE_EDGE_NS}n {vdd})"]
    if icg_toggle:
        points = [f"0 {vdd}"]
        value = vdd
        for at in icg_toggle:
            points.extend((f"{at:g}n {value}", f"{at + ENABLE_EDGE_NS:g}n {vdd - value}"))
            value = vdd - value
        deck.append(f"Vicg_enable icg_enable 0 PWL({' '.join(points)})")
    if not cell_spice:
        deck.append(f'.include "{cells}"')
    included = set()

    def cell(cell_type, name, *ports, copies=1):
        if cell_spice and cell_type not in included:
            path = cell_spice / f"{LIB}__{cell_type}.spice"
            if not path.is_file():
                raise RuntimeError(f"missing extracted cell netlist {path}")
            deck.append(f'.include "{path}"')
            included.add(cell_type)
        multiplier = f" m={copies}" if copies > 1 else ""
        deck.append(f"X{name} {' '.join(ports)} vdd vdd 0 0 {LIB}__{cell_type}{multiplier}")

    def load(net, ff=wire_ff):
        if caps:
            ff = caps.get(net, ff)
        if ff:
            deck.append(f"C{net} {net} 0 {ff:g}f")

    def logic_source(name, old, new):
        if old == new:
            deck.append(f"V{name} {name} 0 {vdd * old}")
        else:
            at = change[1]
            deck.append(f"V{name} {name} 0 PWL(0 {vdd * old} {at:g}n {vdd * old} "
                        f"{at + 0.2:g}n {vdd * new})")

    cell("buf_8", "enable", "en", "enable")
    cell("and2_1", "feedback", "enable", "inv2", "tap_0")
    load("enable", wire_ff)
    load("tap_0")
    for i, delay in enumerate(itertools.chain(topology.fixed, topology.tunable), 1):
        dest = f"tap_{i}"
        cell(delay, dest, f"tap_{i - 1}", dest)
        load(dest)
    tap_count = len(topology.tunable) + 1
    assert tap_count & (tap_count - 1) == 0
    taps = [f"tap_{len(topology.fixed) + i}" for i in range(tap_count)]
    mux_inputs = [""] * tap_count
    for index, tap in enumerate(taps):
        mux_inputs[gray(index)] = tap
    for bit in range(tap_count.bit_length() - 1):
        old = (gray(code) >> bit) & 1
        new = (gray(change[0]) >> bit) & 1 if change else old
        sel = f"sel{bit}"
        if change:
            logic_source(f"data{bit}", old, new)
            reset_cell = "dffsnq_1" if old else "dffrnq_1"
            guard = "guard_leaf" if bit & 1 else "guard_other"
            cell(reset_cell, f"meta{bit}", f"data{bit}", "enable", guard, f"meta{bit}")
            cell(reset_cell, f"active{bit}", f"meta{bit}", "enable", guard, sel)
            load(sel, wire_ff * max(1, len(mux_inputs) / 4))
        else:
            logic_source(sel, old, old)
        dests = []
        for index in range(len(mux_inputs) // 2):
            dest = f"mux_{bit}_{index}"
            cell("mux2_1", dest, *mux_inputs[2 * index:2 * index + 2], sel, dest)
            load(dest)
            dests.append(dest)
        mux_inputs = dests
    node = mux_inputs[0]
    for i in range(3):
        dest = f"inv{i}"
        cell("inv_1", dest, node, dest)
        load(dest)
        node = dest
    if topology.tunable:
        cell("dlyc_1", "guard", "inv2", "guard")
        cell("clkbuf_4", "guard_root", "guard", "guard_root")
        cell("clkbuf_4", "guard_leaf", "guard_root", "guard_leaf")
        cell("clkbuf_4", "guard_other", "guard_root", "guard_other")
        load("guard")
        load("guard_root")
        load("guard_leaf")
        load("guard_other")
    cell("and2_1", "gate_output", "inv1", "enable", "out_gate")
    load("out_gate")
    cell("buf_2", "drive_output", "out_gate", "out")
    for i, clock in enumerate(clock_roots):
        root = f"out_root{i}"
        cell(clock, root, "out", root)
        load(root, 0)
        # These identical loads share an input, and their outputs are not
        # observed or connected. One multiplicity groups them in the solver.
        for j, (sink, count) in enumerate(Counter(root_sinks).items()):
            cell(sink, f"root{i}_sink{j}", root, f"out_root{i}_sink{j}", copies=count)
    for i, (kind, ports, count) in enumerate(clock_tree):
        cell(kind, f"clock_tree{i}", *ports, copies=count)
        if ports[-1].startswith(("rclk", "rhalt")):
            load(ports[-1], 0)
    load("out", output_ff)
    vectors = ["v(enable)", "v(inv1)", "v(inv2)", *(f"v({node})" for node in observations.values())]
    if change:
        vectors += [f"v(sel{bit})" for bit in range(tap_count.bit_length() - 1)]
    deck.extend([f".save {' '.join(vectors)}", f".tran 0.2n {duration:g}n 0 {max_step:g}n",
                 ".control", "set wr_singlescale", "set wr_vecnames", "run",
                 f"wrdata wave.tsv {' '.join(vectors)}", "quit", ".endc", ".end"])
    return "\n".join(deck) + "\n"


def crossings(samples, column, threshold):
    edges = []
    for prev, cur in itertools.pairwise(samples):
        before, after = prev[column], cur[column]
        if (before < threshold) != (after < threshold):
            when = prev[0] + (cur[0] - prev[0]) * (threshold - before) / (after - before)
            edges.append((when, after >= threshold))
    return edges


def measure(samples, vdd, change, output_col, select_col, steady_from):
    threshold = vdd / 2
    enabled = crossings(samples, 1, threshold)
    if len(enabled) != 1:
        raise ValueError(f"expected one enable crossing, observed {enabled}")
    enable = enabled[0]
    output = crossings(samples, output_col, threshold)
    if samples[0][output_col] >= threshold or any(t < enable[0] for t, _ in output):
        raise ValueError("unexpected disabled output level or crossing")
    select_times = [t for bit in range(select_col, len(samples[0]))
                    for t, _ in crossings(samples, bit, threshold) if t > IDLE_NS + 1]
    rises = [t for t, rising in output if rising]
    if len(rises) < 5:
        raise ValueError(f"only {len(rises)} output rises; extend the transient or investigate startup")
    periods = [b - a for a, b in itertools.pairwise(rises)]
    stable_start = rises[-4]
    settled = [(t, direction) for t, direction in output if t >= stable_start]
    high = [b - a for (a, rise), (b, _) in itertools.pairwise(settled) if rise]
    low = [b - a for (a, rise), (b, _) in itertools.pairwise(settled) if not rise]
    widths = [(b - a, rising) for (a, rising), (b, _) in itertools.pairwise(output)]
    all_high = [width for width, rising in widths if rising]
    all_low = [width for width, rising in widths if not rising]
    stable_span = [s[output_col] for s in samples if stable_start <= s[0] <= rises[-1]]
    period = statistics.mean(periods[-3:])
    result = dict(frequency_mhz=1000 / period, period_ns=period, complete_cycles=len(periods),
                  first_rise_ns=rises[0] - enable[0], first_high_ns=output[1][0] - output[0][0],
                  first_rise_external_ns=rises[0] - IDLE_NS - ENABLE_EDGE_NS / 2,
                  high_ns=statistics.mean(high), low_ns=statistics.mean(low),
                  duty_pct=100 * statistics.mean(high) / period,
                  high_ps=round(statistics.mean(high) * 1000), low_ps=round(statistics.mean(low) * 1000),
                  min_volts=min(stable_span), max_volts=max(stable_span),
                  min_high_ns=min(all_high), max_high_ns=max(all_high),
                  min_low_ns=min(all_low), max_low_ns=max(all_low),
                  min_period_ns=min(periods), max_period_ns=max(periods),
                  min_transition_period_ns="", max_transition_period_ns="",
                  min_transition_high_ns="", min_transition_low_ns="", select_time_ns="")
    if steady_from is not None:
        late_edges = [(t, rising) for t, rising in output if t >= steady_from]
        late_rises = [t for t, rising in late_edges if rising]
        if len(late_rises) < 4:
            raise ValueError("late window contains fewer than three complete periods")
        late_periods = [b - a for a, b in itertools.pairwise(late_rises)]
        late_widths = {
            side: [b - a for (a, rising), (b, _) in itertools.pairwise(late_edges) if rising == high]
            for side, high in (("high", True), ("low", False))
        }
        result.update(steady_from_ns=steady_from, late_complete_cycles=len(late_periods))
        for key, values in (("period", late_periods), *late_widths.items()):
            result[f"late_min_{key}_ns"] = min(values)
            result[f"late_max_{key}_ns"] = max(values)
    if change:
        if len(select_times) != 1:
            raise ValueError(f"expected one active select crossing, observed {select_times}")
        when = select_times[0]
        transition = [b - a for a, b in itertools.pairwise(rises)
                      if a <= when + 2 * period and b >= when - period]
        widths = [(b - a, rising) for (a, rising), (b, _) in itertools.pairwise(output)
                  if a <= when + 2 * period and b >= when - period]
        result.update(select_time_ns=when, min_transition_period_ns=min(transition),
                      max_transition_period_ns=max(transition),
                      min_transition_high_ns=min(width for width, rising in widths if rising),
                      min_transition_low_ns=min(width for width, rising in widths if not rising))
    return result


def simulate(job):
    args, name, pvt, code, wire = job
    corner, _, vdd, temperature = pvt
    change = (args.switch_to, args.switch_at_ns) if args.switch_to is not None else None
    load_tag = "spef" if args.caps else f"{wire:g}ff"
    directory = args.work / f"{name}-{corner}-{vdd:g}V-{temperature:g}C-{code:02d}-{load_tag}"
    directory.mkdir()
    deck = directory / "ring.cir"
    deck.write_text(ring_deck(args.pdk, args.fixtures[name], pvt, code, wire, args.output_ff,
                              args.duration_ns, change, args.caps, args.cell_spice, args.klu,
                              args.clock_roots, args.root_sinks, args.observations, args.clock_tree,
                              args.max_step_ns, args.reltol, args.icg_toggle_at_ns))
    with (directory / "ngspice.log").open("w") as log:
        result = subprocess.run([args.ngspice, "-n", "-b", deck.name], cwd=directory,
                                stdout=log, stderr=subprocess.STDOUT, check=False)
    if result.returncode:
        raise RuntimeError(f"ngspice failed ({result.returncode}); see {directory / 'ngspice.log'}")
    try:
        with (directory / "wave.tsv").open() as file:
            next(file, None)
            samples = [(float(t) * 1e9, *(float(v) for v in voltages))
                       for t, *voltages in (line.split() for line in file)]
        if not samples or samples[-1][0] < args.duration_ns - 0.001:
            raise ValueError("transient did not reach requested duration")
        rows = [(net, measure(samples, vdd, change, index, 4 + len(args.observations), args.steady_from_ns))
                for index, net in enumerate(args.observations, 4)]
    except (ValueError, FileNotFoundError) as error:
        raise RuntimeError(f"{directory}: {error}") from error
    return [dict(topology=name, corner=corner, voltage_v=vdd, temperature_c=temperature,
                 code=code, cell_spice=args.cell_spice, wire_ff=None if args.caps else wire,
                 wire_spef=args.baseline_spef or args.routed_spef,
                 wire_map=args.spef_net_map, unmapped_wire_ff=args.unmapped_wire_ff if args.routed_spef else None,
                 coupling_factor=args.coupling_factor, output_ff=args.caps.get("out", args.output_ff),
                 measure_at=net, clock_netlist=args.clock_netlist, clock_roots=" ".join(args.clock_roots),
                 root_sinks=" ".join(args.root_sinks),
                 clock_depth=args.clock_depth,
                 icg_enabled=args.icg_enabled,
                 icg_toggle_at_ns=" ".join(map(str, args.icg_toggle_at_ns)),
                 max_step_ns=args.max_step_ns, reltol=args.reltol,
                 switch_to=args.switch_to, switch_at_ns=change[1] if change else None, **measured)
            for net, measured in rows]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    default_root = os.environ.get("PDK_ROOT")
    parser.add_argument("--pdk", type=Path, default=Path(default_root) / "gf180mcuD" if default_root else None,
                        help="installed gf180mcuD directory (default: $PDK_ROOT/gf180mcuD)")
    parser.add_argument("--ngspice", default="ngspice")
    parser.add_argument("--work", type=Path, required=True, help="new directory for decks, logs and CSV")
    fixtures = dict(TOPOLOGY)
    parser.add_argument("--topology", nargs="+", choices=fixtures)
    parser.add_argument("--fixed-chain", nargs="+",
                        choices=[f"{cell}_{drive}" for cell in ("buf", "dlya", "dlyb", "dlyc", "dlyd")
                                 for drive in (1, 2, 4)],
                        help="evaluate this non-inverting delay sequence without a trim mux")
    parser.add_argument("--corner", nargs="+", choices=CORNER, default=["ff", "tt", "ss"])
    parser.add_argument("--voltage-v", nargs="+", type=float, help="sweep these supplies independently of process")
    parser.add_argument("--temperature-c", nargs="+", type=float,
                        help="sweep these temperatures independently of process")
    parser.add_argument("--codes", nargs="+", type=int, help="default: all codes")
    parser.add_argument("--wire-ff", nargs="+", type=float, default=[0, 3])
    parser.add_argument("--output-ff", type=float, default=10.23,
                        help="output wire shunt in addition to first-stage clock sink gates")
    drivers = [f"buf_{drive}" for drive in (1, 2, 4, 8, 16)]
    drivers += [f"clkbuf_{drive}" for drive in (1, 2, 3, 4, 8, 16)]
    parser.add_argument("--clock-roots", nargs="*", default=["clkbuf_4", "clkbuf_4"],
                        choices=drivers, help="first-stage buffer cells loading the output")
    parser.add_argument("--root-sinks", nargs="*", default=[], choices=drivers,
                        help="buffer inputs loading each specified first-stage output")
    parser.add_argument("--measure-at", default="out",
                        help="observe driver out, a particular clock net, or all routed clock nets")
    parser.add_argument("--baseline-spef", type=Path, help="apply bounded-5 SPEF D_NET totals as shunt caps")
    parser.add_argument("--routed-spef", type=Path, help="apply ring wire shunts from a candidate SPEF")
    parser.add_argument("--spef-net-map", type=Path,
                        help="JSON object mapping SPICE nodes (tap_0, inv0, out, etc.) to routed net names")
    parser.add_argument("--clock-netlist", type=Path,
                        help="model routed clock buffers and clock-pin loads with data/control pins held constant")
    parser.add_argument("--clock-depth", type=int,
                        help="truncate after this many downstream stages, retaining the next receivers and wire caps")
    parser.add_argument("--icg-enabled", action="store_true",
                        help="hold ICG E high/TE low and follow its output clock branch (default: hold both low)")
    parser.add_argument("--icg-toggle-at-ns", nargs="+", type=float, default=[],
                        help="override held-high ICG E with 0.2 ns transitions at these times (first falling)")
    parser.add_argument("--coupling-factor", type=float, default=1.0,
                        help="rescale SPEF coupling before grounding it (0..2 sensitivity, not crosstalk)")
    parser.add_argument("--unmapped-wire-ff", type=float, default=0.0,
                        help="fallback shunt for ring nodes not present in a routed net map")
    parser.add_argument("--cell-spice", type=Path, help="use per-cell SPICE extracted by extract_dco_cells.tcl")
    parser.add_argument("--klu", action="store_true", help="use ngspice's KLU direct solver when available")
    parser.add_argument("--duration-ns", type=float, default=800)
    parser.add_argument("--max-step-ns", type=float, default=.5, help="maximum ngspice transient timestep")
    parser.add_argument("--reltol", type=float, default=.001, help="ngspice relative tolerance")
    parser.add_argument("--steady-from-ns", type=float, help="report additional pulse extrema after this simulator time")
    parser.add_argument("--switch-to", type=int, help="live switch to an adjacent tap using transistor DFFs")
    parser.add_argument("--switch-at-ns", type=float, default=250)
    parser.add_argument("--jobs", type=int, default=min(8, os.cpu_count() or 1))
    args = parser.parse_args()
    if args.max_step_ns <= 0 or not 0 < args.reltol < 1:
        parser.error("require positive timestep and relative tolerance in (0, 1)")
    if args.steady_from_ns is not None and not IDLE_NS < args.steady_from_ns < args.duration_ns:
        parser.error("steady window must start after oscillator enable and before the transient ends")
    args.clock_tree = []
    args.observations = {args.measure_at: args.measure_at}
    if not args.clock_netlist and args.measure_at not in {
            "out", *(f"out_root{i}" for i in range(len(args.clock_roots)))}:
        parser.error("--measure-at must be out or a specified clock buffer output")
    if args.fixed_chain:
        if args.topology:
            parser.error("--fixed-chain and --topology are mutually exclusive")
        name = "fixed-" + "-".join(args.fixed_chain)
        fixtures[name] = Topology(tuple(args.fixed_chain), ())
        args.topology = [name]
    elif not args.topology:
        args.topology = ["baseline"]
    args.fixtures = fixtures
    if not args.pdk or not (args.pdk / "libs.tech/ngspice/sm141064.ngspice").is_file():
        parser.error("supply the installed GF180D models with --pdk")
    args.pdk = args.pdk.resolve()
    args.work = args.work.resolve()
    if args.cell_spice:
        args.cell_spice = args.cell_spice.resolve()
    args.caps = {}
    if bool(args.routed_spef) != bool(args.spef_net_map):
        parser.error("--routed-spef and --spef-net-map must be used together")
    if args.baseline_spef and args.routed_spef:
        parser.error("choose either --baseline-spef or --routed-spef")
    if not 0 <= args.coupling_factor <= 2 or args.unmapped_wire_ff < 0:
        parser.error("require 0 <= coupling factor <= 2 and nonnegative unmapped wire shunt")
    if (args.coupling_factor != 1 or args.unmapped_wire_ff != 0) and not args.routed_spef:
        parser.error("coupling and unmapped wire options require --routed-spef")
    if args.clock_netlist and not args.routed_spef:
        parser.error("--clock-netlist requires --routed-spef")
    if args.icg_enabled and not args.clock_netlist:
        parser.error("--icg-enabled requires --clock-netlist")
    if args.icg_toggle_at_ns:
        points = args.icg_toggle_at_ns
        if (not args.icg_enabled or points[0] <= IDLE_NS or points[-1] + ENABLE_EDGE_NS >= args.duration_ns
                or any(b - a <= ENABLE_EDGE_NS for a, b in itertools.pairwise(points))):
            parser.error("ICG toggle times require --icg-enabled, increasing nonoverlapping transitions after enable")
    if args.clock_depth is not None and (not args.clock_netlist or args.clock_depth < 0):
        parser.error("--clock-depth requires --clock-netlist and a nonnegative depth")
    if args.routed_spef:
        try:
            caps = spef_wire_caps(args.routed_spef, args.coupling_factor)
            names = json.loads(args.spef_net_map.read_text())
            if not isinstance(names, dict) or not names:
                raise ValueError("expected a nonempty JSON net-name object")
            args.caps = {local: caps[net] for local, net in names.items()}
            if args.clock_netlist:
                nets, args.clock_tree = routed_clock_tree(args.clock_netlist, names["out"],
                                                          args.icg_enabled, args.clock_depth,
                                                          "icg_enable" if args.icg_toggle_at_ns else "vdd")
                args.caps.update({local: caps[net] for net, local in nets.items()})
                args.clock_roots = []
                args.root_sinks = []
                active_nets = {net: local for net, local in nets.items() if not local.startswith("rhalt")}
                if args.measure_at == "all":
                    args.observations = active_nets
                else:
                    selected = names["out"] if args.measure_at == "out" else args.measure_at
                    args.observations = {selected: active_nets[selected]}
        except (OSError, ValueError, KeyError, TypeError) as error:
            parser.error(f"cannot apply routed SPEF loads: {error}")
        args.wire_ff = [args.unmapped_wire_ff]
    if args.baseline_spef:
        if any(name != "baseline" and fixtures[name].tunable for name in args.topology):
            parser.error("--baseline-spef can model the baseline or provide a wire-load proxy for fixed rings")
        try:
            args.caps = baseline_wire_caps(args.baseline_spef)
        except (OSError, ValueError, KeyError) as error:
            parser.error(f"cannot use --baseline-spef: {error}")
        args.wire_ff = [0.0]
    if args.switch_to is not None and not IDLE_NS < args.switch_at_ns < args.duration_ns:
        parser.error("switch time must follow enable and precede transient end")
    jobs = []
    corners = []
    for corner in args.corner:
        model, default_vdd, default_temp = CORNER[corner]
        for vdd, temperature in itertools.product(args.voltage_v or (default_vdd,),
                                                 args.temperature_c or (default_temp,)):
            corners.append((corner, model, vdd, temperature))
    for name, pvt, wire in itertools.product(args.topology, corners, args.wire_ff):
        limit = len(fixtures[name].tunable) + 1
        for code in args.codes if args.codes is not None else range(limit):
            if not 0 <= code < limit:
                parser.error(f"invalid code {code} for {name} ({limit} taps)")
            if args.switch_to is not None and not (0 <= args.switch_to < limit and abs(args.switch_to - code) == 1):
                parser.error("switch target must be a valid adjacent code")
            jobs.append((args, name, pvt, code, wire))
    args.work.mkdir(parents=True)
    failed = False
    with ThreadPoolExecutor(max_workers=args.jobs) as pool, (args.work / "summary.csv").open("w") as out:
        writer = None
        futures = [pool.submit(simulate, job) for job in jobs]
        for future in futures:
            try:
                result = future.result()
            except RuntimeError as error:
                print(error, file=sys.stderr)
                failed = True
                continue
            if writer is None:
                writer = csv.DictWriter(out, fieldnames=result[0])
                writer.writeheader()
            writer.writerows(result)
            out.flush()
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
