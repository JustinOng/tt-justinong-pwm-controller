# SPDX-License-Identifier: Apache-2.0
"""Conservative full-table async-reset limits for the exact signoff Liberty cells.

Recovery is not monotonic in reset or clock slew in the GF180 libraries. Taking
its maximum over every characterized table entry avoids combining a late arrival
with an optimistically chosen recovery slew. Include the zero-slew boundary
extrapolation as well; the resulting bound covers the entire 0..3 ns envelope.
"""
import argparse
import math
import re
from pathlib import Path


# Ignore braces in quoted strings and comments while finding a Liberty group.
TOKENS = re.compile(r'"(?:\\.|[^"\\])*"|/\*[\s\S]*?\*/|//[^\n]*|[{}]')
NUMBER = re.compile(r'[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?')


def group_body(text, start):
    opening = text.index("{", start)
    depth = 0
    for token in TOKENS.finditer(text, opening):
        if token[0] == "{":
            depth += 1
        elif token[0] == "}":
            depth -= 1
            if depth == 0:
                return text[opening + 1:token.start()]
    raise ValueError("Unterminated Liberty group")


def recovery_bound(arc):
    bounds = []
    for match in re.finditer(r'\b(?:rise|fall)_constraint\s*\([^)]*\)\s*\{', arc):
        table = group_body(arc, match.start())
        axes = []
        for dimension in (1, 2):
            index = re.search(rf'\bindex_{dimension}\s*\((.*?)\)\s*;', table, re.S)
            if not index:
                raise ValueError("Recovery table lacks explicit two-dimensional indices")
            axis = [float(number) for number in NUMBER.findall(index[1])]
            if not all(map(math.isfinite, axis)):
                raise ValueError("Nonfinite recovery axis")
            if len(axis) < 2 or axis[0] < 0 or axis[-1] < 3 or any(
                    right <= left for left, right in zip(axis, axis[1:])):
                raise ValueError("Recovery axis does not cover the slew envelope")
            axes.append(axis)
        values = [float(number)
                  for group in re.findall(r'\bvalues\s*\((.*?)\)\s*;', table, re.S)
                  for number in NUMBER.findall(group)]
        if not all(map(math.isfinite, values)):
            raise ValueError("Nonfinite recovery table")
        x, y = axes
        if len(values) != len(x) * len(y):
            raise ValueError("Malformed recovery table dimensions")
        rows = [values[start:start + len(y)] for start in range(0, len(values), len(y))]
        # Piecewise bilinear tables reach their extrema at grid/boundary
        # vertices. Add the x=0 row and y=0 column, including their intersection.
        fraction = -x[0] / (x[1] - x[0])
        rows.append([a + fraction * (b - a) for a, b in zip(rows[0], rows[1])])
        fraction = -y[0] / (y[1] - y[0])
        bounds.extend(value for row in rows for value in row)
        bounds.extend(row[0] + fraction * (row[1] - row[0]) for row in rows)
    if not bounds:
        raise ValueError("Missing recovery constraint table")
    return max(bounds)


def cell_limits(cell):
    recovery = []
    pulse = []
    for match in re.finditer(r'\btiming\s*\([^)]*\)\s*\{', cell):
        arc = group_body(cell, match.start())
        kind = re.search(r'\btiming_type\s*:\s*(\w+)\s*;', arc)
        if not kind:
            continue
        if kind[1] in ("recovery_rising", "recovery_falling"):
            recovery.append(recovery_bound(arc))
            continue
        elif kind[1] == "min_pulse_width" and re.search(
                r'\brelated_pin\s*:\s*"(?:RN|SETN)"', arc):
            target = pulse
        else:
            continue
        for values in re.findall(r'\bvalues\s*\((.*?)\)\s*;', arc, re.S):
            target.extend(float(number) for number in NUMBER.findall(values))
    for match in re.finditer(r'\bpin\s*\(\s*"?(?:RN|SETN)"?\s*\)\s*\{', cell):
        pin = group_body(cell, match.start())
        pulse.extend(float(value) for value in re.findall(
            r'\bmin_pulse_width_low\s*:\s*([-+\deE.]+)\s*;', pin))
    if not recovery or not pulse or not all(map(math.isfinite, recovery + pulse)):
        raise ValueError("Missing/nonfinite async-reset characterization")
    return max(recovery), max(pulse)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lib", action="append", required=True)
    parser.add_argument("cells", nargs="+")
    args = parser.parse_args()
    found = {}
    for path in args.lib:
        text = Path(path).read_text()
        if not re.search(r'\btime_unit\s*:\s*(?:"1ns"|1ns)\s*;', text):
            raise ValueError(f"Unsupported Liberty time unit: {path}")
        for name in args.cells:
            pattern = r'\bcell\s*\(\s*"?' + re.escape(name) + r'"?\s*\)\s*\{'
            matches = list(re.finditer(pattern, text))
            if not matches:
                continue
            if len(matches) != 1 or name in found:
                raise ValueError(f"Ambiguous Liberty cell: {name}")
            found[name] = cell_limits(group_body(text, matches[0].start()))
    for name in args.cells:
        if not re.fullmatch(r"[A-Za-z0-9_]+", name) or name not in found:
            raise ValueError(f"Missing/unsupported Liberty reset cell: {name}")
        recovery, pulse = found[name]
        # A flat Tcl list: identifiers and finite decimal numbers need no quoting.
        print(name, format(recovery, ".9g"), format(pulse, ".9g"))


if __name__ == "__main__":
    main()
