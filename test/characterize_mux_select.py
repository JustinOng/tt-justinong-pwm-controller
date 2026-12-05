#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""GF180 mux S→Z metrology with stable data inputs and extracted cell RC.

A linear source sets the 30–70% select slew, and a lumped shunt represents
output wire capacitance. Each settled data pair is applied in turn to the
same mux, so seeded mismatch compares transitions through one physical cell.
An optional extracted clock buffer is measured too.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
from itertools import product
import os
from pathlib import Path
import subprocess

from characterize_dco import CORNER, LIB, crossings


PAIRS = ("00", "01", "10", "11")
SLOT_NS = 40


def make_deck(args, model, voltage, temperature, slew, load, mismatch):
    model_dir = args.pdk / "libs.tech/ngspice"
    rise_ramp = slew / 0.4
    fall_ramp = (args.fall_slew_ns or slew) / 0.4
    select = ["0 0"]
    data = [[f"0 {int(bit) * voltage:g}"] for bit in PAIRS[0]]
    for index, pair in enumerate(PAIRS):
        start = index * SLOT_NS
        select.extend((f"{start + 5}n 0", f"{start + 5 + rise_ramp:g}n {voltage:g}",
                       f"{start + 18}n {voltage:g}", f"{start + 18 + fall_ramp:g}n 0"))
        if index:
            for j, bit in enumerate(pair):
                data[j].extend((f"{start - 5}n {int(PAIRS[index - 1][j]) * voltage:g}",
                                f"{start - 4}n {int(bit) * voltage:g}"))
    lines = ["* GF180 extracted mux select transitions with held data",
             f'.include "{model_dir / "design.ngspice"}"',
             f'.lib "{model_dir / "sm141064.ngspice"}" {model}', f'.include "{args.cell_spice}"',
             f".temp {temperature:g}", ".option method=gear klu", f"Vrail vdd 0 {voltage:g}",
             f"Vselect sel 0 PWL({' '.join(select)})",
             *(f"Vi{i} i{i} 0 PWL({' '.join(point)})" for i, point in enumerate(data)),
             f"Xmux i0 i1 sel z vdd vdd 0 0 {LIB}__{args.cell}"]
    if args.driver_spice:
        lines.append(f'.include "{args.driver_spice}"')
    if mismatch:
        # Keep process at its selected section; sample only local devices.
        lines.append(".param sw_stat_global=0 sw_stat_mismatch=1")
    if load:
        lines.append(f"Cz z 0 {load:g}f")
    vectors = "v(sel) v(z)"
    if args.driver_spice:
        lines.append(f"Xdriver z clk vdd vdd 0 0 {LIB}__clkbuf_2")
        if args.driver_load_ff:
            lines.append(f"Cdriver clk 0 {args.driver_load_ff:g}f")
        vectors += " v(clk)"
    step = min(slew / 4, (args.fall_slew_ns or slew) / 4, .04)
    lines.extend([f".save {vectors}", f".tran 0.01n {SLOT_NS * len(PAIRS)}n 0 {step:g}n",
                  ".control", "set wr_singlescale", "set wr_vecnames", "run",
                  f"wrdata wave.tsv {vectors}", "quit", ".endc", ".end"])
    return "\n".join(lines) + "\n"


def check_case(wave, voltage, use_driver):
    with wave.open() as f:
        next(f, None)
        samples = [(float(t) * 1e9, *map(float, v)) for t, *v in map(str.split, f)]
    if not samples or samples[-1][0] < SLOT_NS * len(PAIRS) - .001:
        raise ValueError("transient did not reach requested duration")
    threshold = voltage / 2
    select = crossings(samples, 1, threshold)
    if [rise for _, rise in select] != [True, False] * len(PAIRS):
        raise ValueError(f"expected four rising/falling select pairs, got {select}")
    nodes = ("mux_z", "driver_z") if use_driver else ("mux_z",)
    for i, node in enumerate(nodes, 2):
        output = crossings(samples, i, threshold)
        for j, pair in enumerate(PAIRS):
            t0 = j * SLOT_NS
            for s_time, s_rise in select[2 * j:2 * j + 2]:
                start, stop = (t0 + 5, t0 + 18) if s_rise else (t0 + 18, t0 + 35)
                points = [s[i] for s in samples if start <= s[0] <= stop]
                edges = [(t, r) for t, r in output if start <= t < stop]
                expectation = (pair == "01") == s_rise
                is_static = pair[0] == pair[1]
                delay = edges[0][0] - s_time if not is_static and len(edges) == 1 else None
                yield dict(measurement=node, pair=pair, select_edge="rise" if s_rise else "fall",
                           output_edge="held" if is_static else "rise" if expectation else "fall",
                           delay_ns=delay, output_crossings=len(edges),
                           min_volts=min(points), max_volts=max(points),
                           rail_excursion_v=(max(points) if pair == "00" else voltage - min(points))
                           if is_static else None,
                           matches_expected=(not edges and (points[0] >= threshold) == (pair[0] == "1"))
                           if is_static else [r for _, r in edges] == [expectation])


def run_point(args, point):
    process, voltage, temperature, slew, load, seed = point
    suffix = f"-seed{seed}" if seed is not None else ""
    run = args.work / f"{process}-{voltage:g}V-{temperature:g}C-{slew:g}ns-{load:g}ff{suffix}"
    run.mkdir()
    (run / "select.cir").write_text(make_deck(args, CORNER[process][0], voltage, temperature,
                                              slew, load, seed is not None))
    command = [args.ngspice, "-n", "-b"]
    if seed is None:
        command.append("select.cir")
    else:
        # `.options seed` can run after numparam evaluates agauss. Set the
        # seed in a separate control deck before sourcing the device deck.
        (run / "seed.cir").write_text("* local mismatch runner\n.control\n"
                                      "setseed $seed\nsource select.cir\nquit\n.endc\n.end\n")
        command.extend(["-D", f"seed={seed}", "seed.cir"])
    with (run / "ngspice.log").open("w") as log:
        result = subprocess.run(command, cwd=run, stdout=log, stderr=subprocess.STDOUT, check=False)
    if result.returncode:
        raise RuntimeError(f"ngspice failed, see {run / 'ngspice.log'}")
    return [dict(process=process, voltage_v=voltage, temperature_c=temperature,
                 cell=args.cell, select_slew_ns=slew, select_fall_slew_ns=args.fall_slew_ns or slew,
                 output_ff=load, cell_spice=args.cell_spice,
                 driver_spice=args.driver_spice, driver_load_ff=args.driver_load_ff if args.driver_spice else None,
                 mismatch_seed=seed, **row)
            for row in check_case(run / "wave.tsv", voltage, args.driver_spice is not None)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pdk", type=Path, required=True, help="installed gf180mcuD directory")
    parser.add_argument("--cell", choices=("mux2_1", "mux2_2"), default="mux2_2")
    parser.add_argument("--cell-spice", type=Path, required=True, help="Magic-extracted mux SPICE file")
    parser.add_argument("--driver-spice", type=Path, help="optional Magic-extracted clkbuf_2 load on each mux output")
    parser.add_argument("--driver-load-ff", type=float, default=10.0)
    parser.add_argument("--work", type=Path, required=True, help="new directory for decks, logs, waveforms and CSV")
    parser.add_argument("--corner", nargs="+", choices=CORNER, default=["ff", "tt", "ss"])
    parser.add_argument("--voltage-v", nargs="+", type=float, help="optional supplies independent of corner")
    parser.add_argument("--temperature-c", nargs="+", type=float, help="optional temperatures independent of corner")
    parser.add_argument("--slew-ns", nargs="+", type=float, default=[.05, .1, .25, .5, 1],
                        help="select slew (30–70%% of supply)")
    parser.add_argument("--fall-slew-ns", type=float, help="override falling slew independently (30–70%%)")
    parser.add_argument("--load-ff", nargs="+", type=float, default=[1, 3, 6, 12, 20, 40])
    parser.add_argument("--mismatch-seeds", nargs="+", type=int,
                        help="run only a local mismatch sample at these explicit ngspice seeds")
    parser.add_argument("--ngspice", default="ngspice")
    parser.add_argument("--jobs", type=int, default=min(8, os.cpu_count() or 1))
    args = parser.parse_args()
    args.pdk, args.cell_spice, args.work = (p.resolve() for p in (args.pdk, args.cell_spice, args.work))
    if args.driver_spice:
        args.driver_spice = args.driver_spice.resolve()
        if not args.driver_spice.is_file() or args.driver_load_ff < 0:
            parser.error("provide an extracted clkbuf_2 file and a nonnegative driver load")
    if not args.cell_spice.is_file() or not (args.pdk / "libs.tech/ngspice/sm141064.ngspice").is_file():
        parser.error("provide an extracted mux netlist and installed GF180D model directory")
    if min(args.slew_ns) <= 0 or max(args.slew_ns) > 4 or min(args.load_ff) < 0:
        parser.error("require select slew in (0, 4] ns and load >=0 fF")
    if args.fall_slew_ns is not None and not 0 < args.fall_slew_ns <= 4:
        parser.error("require falling select slew in (0, 4] ns")
    if args.mismatch_seeds and min(args.mismatch_seeds) <= 0:
        parser.error("mismatch seeds must be positive")
    points = []
    for corner in args.corner:
        _, vdd, temp = CORNER[corner]
        points.extend((corner, *x) for x in product(args.voltage_v or [vdd], args.temperature_c or [temp],
                                                   args.slew_ns, args.load_ff, args.mismatch_seeds or [None]))
    args.work.mkdir(parents=True)
    with ThreadPoolExecutor(args.jobs) as executor, (args.work / "summary.csv").open("w") as out:
        writer = None
        for rows in executor.map(lambda point: run_point(args, point), points):
            if writer is None:
                writer = csv.DictWriter(out, fieldnames=rows[0])
                writer.writeheader()
            writer.writerows(rows)


if __name__ == "__main__":
    main()
