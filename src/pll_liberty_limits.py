# SPDX-License-Identifier: Apache-2.0
"""Envelope reset and clock checks on the exact signoff Liberty cell pins."""
import argparse
import math
import re
from bisect import bisect_left
from pathlib import Path


# Liberty strings can use backslash-newline continuations inside tables.
# Treat them as part of the quoted token when tracking nested braces.
TOKENS = re.compile(r'"(?:\\.|[^"\\])*"|/\*.*?\*/|//[^\n]*|[{}]', re.S)
NUMBER = re.compile(r'[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?')
IDENTIFIER = r"[A-Za-z0-9_]+"
TEMPLATE_VARIABLES = {"constrained_pin_transition", "related_pin_transition",
                      "input_net_transition"}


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


def groups(text, kind):
    """Yield named groups of this kind, without descending into other groups."""
    tail = 0
    for token in TOKENS.finditer(text):
        if token.start() < tail or token[0] != "{":
            continue
        header = re.search(rf'\b{kind}\s*\(\s*"?({IDENTIFIER})?"?\s*\)\s*$',
                           text[tail:token.start()])
        body = group_body(text, token.start())
        tail = token.start() + len(body) + 2
        if header:
            yield header[1], body


def attr(text, name):
    match = re.search(rf'\b{name}\s*:\s*(?:"([^"]*)"|([^;\s]+))\s*;', text)
    return (match[1] if match[1] is not None else match[2]) if match else None


def numbers(text):
    fields = [field.strip() for field in text.replace("\\", "").split(",")]
    if not all(NUMBER.fullmatch(field) for field in fields):
        raise ValueError(f"Invalid Liberty numbers: {text}")
    values = [float(field) for field in fields]
    if not all(map(math.isfinite, values)):
        raise ValueError("Nonfinite Liberty table entry")
    return values


def quoted_rows(table, name):
    group = re.search(rf'\b{name}\s*\((.*?)\)\s*;', table, re.S)
    if not group:
        raise ValueError(f"Missing Liberty {name}")
    rows = re.findall(r'"([^"]*)"', group[1])
    if not rows or re.sub(r'"[^"]*"|[\s,\\]', "", group[1]):
        raise ValueError(f"Invalid Liberty {name}")
    return [numbers(row) for row in rows]


def slew_vertices(axis, slew):
    # The upper limit can be inside a table segment. The lower limit can
    # require extrapolation, as in OpenSTA's NLDM table interpolation.
    hi = max(1, bisect_left(axis, slew))
    yield 0, 1, -axis[0] / (axis[1] - axis[0])
    for index in range(hi):
        if axis[index] <= slew:
            yield index, index, 0.0
    yield hi - 1, hi, (slew - axis[hi - 1]) / (axis[hi] - axis[hi - 1])


def interpolate(axis, values, slew):
    return [values[left] + fraction * (values[right] - values[left])
            for left, right, fraction in slew_vertices(axis, slew)]


def constraint_bound(template, table, templates, slew, related_slew=None):
    rows = quoted_rows(table, "values")
    if template == "scalar":
        if len(rows) != 1 or len(rows[0]) != 1 or re.search(r'\bindex_\d+\b', table):
            raise ValueError("Malformed scalar constraint")
        return rows[0][0]

    variables = templates.get(template, ())
    if not 1 <= len(variables) <= 2 or any(
            variable not in TEMPLATE_VARIABLES for variable in variables):
        raise ValueError(f"Unsupported constraint axes in {template}")
    ceilings = [related_slew if related_slew is not None and
                variable == "related_pin_transition" else slew for variable in variables]
    axes = []
    for dimension, ceiling in enumerate(ceilings, 1):
        (axis,) = quoted_rows(table, f"index_{dimension}")
        if len(axis) < 2 or axis[0] < 0 or axis[-1] < ceiling or any(
                right <= left for left, right in zip(axis, axis[1:])):
            raise ValueError("Liberty axis does not cover the slew envelope")
        axes.append(axis)
    if len(axes) == 1:
        if len(rows) != 1 or len(rows[0]) != len(axes[0]):
            raise ValueError("Malformed constraint table dimensions")
        bounds = interpolate(axes[0], rows[0], ceilings[0])
    else:
        if len(rows) != len(axes[0]) or any(len(row) != len(axes[1]) for row in rows):
            raise ValueError("Malformed constraint table dimensions")
        # A piecewise bilinear function reaches its extrema on vertices in
        # the closed box, including the interpolated ranges on both axes.
        columns = zip(*(interpolate(axes[1], row, ceilings[1]) for row in rows))
        bounds = [bound for column in columns for bound in interpolate(axes[0], column, ceilings[0])]
    if not all(map(math.isfinite, bounds)):
        raise ValueError("Nonfinite extrapolated Liberty constraint")
    return max(bounds)


def cell_limits(cell, name, templates, slew, related_slew=None, fall_slew=None):
    physical_name = "D" if name == "D_fall" else name
    matches = [body for pin_name, body in groups(cell, "pin") if physical_name == pin_name]
    if len(matches) != 1:
        raise ValueError(f"Expected one pin({physical_name}) group, found {len(matches)}")
    (pin,) = matches
    gate_clock = name == "CLK" and attr(pin, "clock_gate_clock_pin") == "true"
    if name in {"CLK", "CLKN"}:
        limits = {"low": [], "high": [], "period": []}
    elif name in {"D", "D_fall"}:
        limits = ({"setup_rise": [], "setup_fall": [], "hold_rise": [], "hold_fall": []}
                  if name == "D_fall" else {"setup": [], "hold": []})
    elif name in {"RN", "SETN"}:
        limits = {"low": [], "recovery": [], "removal": []}
    else:
        raise ValueError(f"Unsupported clock/reset pin: {name}")
    for key, attribute in (("low", "min_pulse_width_low"),
                           ("high", "min_pulse_width_high"), ("period", "min_period")):
        value = attr(pin, attribute)
        if key in limits and value is not None:
            (value,) = numbers(value)
            limits[key].append(value)

    for _, arc in groups(pin, "timing"):
        kind = attr(arc, "timing_type")
        related = attr(arc, "related_pin")
        if name in {"D", "D_fall"}:
            active = "falling" if name == "D_fall" else "rising"
            related_name = "CLKN" if name == "D_fall" else "CLK"
            if kind in {"setup_falling", "setup_rising", "hold_falling", "hold_rising"}:
                check, edge = kind.split("_")
                if edge != active:
                    raise ValueError(f"Unexpected {edge}-edge data constraint on D")
                if related != related_name:
                    raise ValueError(f"Unsupported related data clock: {related}")
                required = {edge: f"{check}_{edge}" if name == "D_fall" else check
                            for edge in ("rise", "fall")}
            else:
                continue
        elif kind in {"recovery_rising", "removal_rising"} and name in {"RN", "SETN"}:
            if related != "CLK":
                raise ValueError(f"Unsupported related clock for {name}: {related}")
            required = {"rise": kind.removesuffix("_rising")}
        elif kind in {"recovery_falling", "removal_falling"} and name in {"RN", "SETN"}:
            raise ValueError(f"Unexpected falling-edge reset constraint on {name}")
        elif kind == "min_pulse_width":
            if related != name:
                raise ValueError(f"Unexpected related pulse pin for {name}: {related}")
            required = {"fall": "low"}
            if gate_clock:
                # GF180's native latch-based ICG characterizes CLK's low
                # pulse only. Honor a high pulse when a library supplies it.
                required = {edge: width for edge, width in (("fall", "low"), ("rise", "high"))
                            if any(groups(arc, f"{edge}_constraint"))}
                if not required:
                    raise ValueError("Missing clock-gate pulse constraint")
            elif name in {"CLK", "CLKN"}:
                required["rise"] = "high"
        elif kind == "minimum_period" and name in {"CLK", "CLKN"}:
            if related != name:
                raise ValueError(f"Unexpected related period pin for {name}: {related}")
            required = {"rise" if name == "CLK" else "fall": "period"}
        else:
            continue
        for edge, key in required.items():
            (constraint,) = groups(arc, f"{edge}_constraint")
            ceiling = fall_slew if name == "D_fall" and edge == "fall" and fall_slew is not None else slew
            limits[key].append(constraint_bound(*constraint, templates, ceiling, related_slew))
        if kind == "minimum_period":
            other = "fall" if name == "CLK" else "rise"
            for constraint in groups(arc, f"{other}_constraint"):
                limits["period"].append(constraint_bound(*constraint, templates, slew, related_slew))

    missing = [key for key, values in limits.items()
               if not values and (not gate_clock or key == "low")]
    if missing:
        raise ValueError(f"Missing {name} characterization: " + ", ".join(missing))
    bounds = {key: max(values) for key, values in limits.items() if values}
    if any(value <= 0 for key, value in bounds.items() if key in {"low", "high", "period"}):
        raise ValueError(f"Nonpositive {name} pulse width or period")
    return bounds


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lib", action="append", required=True)
    parser.add_argument("--slew", type=float, required=True)
    parser.add_argument("--fall-slew", type=float, help="D_fall negative data transition envelope (ns)")
    parser.add_argument("--related-slew", type=float, help="Related clock transition envelope (ns)")
    parser.add_argument("pins", nargs="+")
    args = parser.parse_args()
    if any(not math.isfinite(value) or value <= 0
           for value in (args.slew, args.fall_slew, args.related_slew) if value is not None):
        parser.error("positive finite slew limits required")
    pins = {}
    for key in args.pins:
        if not re.fullmatch(rf"{IDENTIFIER}/(?:CLK|CLKN|D|D_fall|RN|SETN)", key):
            parser.error(f"unsupported physical pin: {key}")
        cell, pin = key.split("/")
        pins.setdefault(cell, set()).add(pin)

    found = {}
    for path in args.lib:
        text = TOKENS.sub(lambda m: "" if m[0].startswith(("//", "/*")) else m[0],
                          Path(path).read_text())
        (_, library), = groups(text, "library")
        if attr(library, "time_unit") != "1ns":
            raise ValueError(f"Unsupported Liberty time unit: {path}")
        templates = {}
        for name, body in groups(library, "lu_table_template"):
            variables = re.findall(r'\bvariable_(\d+)\s*:\s*(\w+)\s*;', body)
            if name in templates:
                raise ValueError(f"Ambiguous Liberty template: {name}")
            if [index for index, _ in variables] == [str(i + 1) for i in range(len(variables))]:
                templates[name] = tuple(variable for _, variable in variables)
        for name, cell in groups(library, "cell"):
            if name not in pins:
                continue
            for pin in pins[name]:
                key = f"{name}/{pin}"
                if key in found:
                    raise ValueError(f"Ambiguous Liberty pin: {key}")
                try:
                    found[key] = cell_limits(cell, pin, templates, args.slew,
                                             args.related_slew, args.fall_slew)
                except ValueError as error:
                    raise ValueError(f"{path}: {key}: {error}") from error
    for key in args.pins:
        if key not in found:
            raise ValueError(f"Missing Liberty pin: {key}")
        print(key, "{", *(f"{name} {value:.17g}" for name, value in found[key].items()), "}")


if __name__ == "__main__":
    main()
