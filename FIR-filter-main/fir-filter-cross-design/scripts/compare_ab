#!/usr/bin/env python3
"""Compare two finished runs of the SAME configuration: advisor off vs on.

    python3 compare_ab.py --without <run folder A> --with <run folder B>

Each argument can be a run folder, or any folder above it (for example an
unzipped artifact); the run folder is found by its flow_diagnostics.log.

The comparison answers three questions:
  1. Did the advisor actually run in B (and not in A)?
  2. What did it decide (verdict, level, reasons, placement density)?
  3. What changed in the measured result (routing usage, overflow, wirelength,
     timing, violations)?

One pair is an example, not evidence. Repeat over several configurations,
especially derated ones, before concluding anything.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path


def find_run(folder: Path) -> Path:
    if (folder / "flow_diagnostics.log").is_file():
        return folder

    hits = sorted(folder.rglob("flow_diagnostics.log"))

    if not hits:
        raise SystemExit(f"no flow_diagnostics.log found under {folder}")

    return hits[0].parent


def load_json(path: Path) -> dict:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def parse_log(run: Path) -> dict:
    text = (run / "flow_diagnostics.log").read_text(encoding="utf-8", errors="ignore")
    lines = text.splitlines()

    def last(prefix):
        hits = [l.split(":", 1)[1].strip() for l in lines if l.startswith(prefix + ":")]
        return hits[-1] if hits else None

    return {
        "source": last("AI_ADVICE_SOURCE"),
        "verdict": last("AI_VERDICT"),
        "level": last("AI_ADVICE_LEVEL"),
        "message": last("AI_ADVICE_MESSAGE"),
        "reasons": [l.split(":", 1)[1].strip() for l in lines if l.startswith("AI_REASON:")],
        "warning": next((l for l in lines if l.startswith("WARNING: AI advisor")), None),
        "density_used": last("PLACEMENT_DENSITY_USED"),
        "density_requested": last("PLACEMENT_DENSITY_REQUESTED"),
        "util_measured": last("PRE_PLACEMENT_CORE_UTILIZATION_PERCENT"),
    }


def number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


# (label, key in physical_targets.json, lower is better?)
METRICS = [
    ("routing usage (%)", "grt_usage_percent", True),
    ("routing demand (tracks)", "grt_total_demand", True),
    ("routing resource (tracks)", "grt_total_resource", None),
    ("total overflow", "grt_total_overflow", True),
    ("wirelength (um)", "wirelength_um", True),
    ("vias", "via_count", True),
    ("setup WNS (ns)", "wns_setup_ns", False),
    ("setup TNS (ns)", "tns_setup_ns", False),
    ("detailed-route violations", "final_detailed_route_violations", True),
]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--without", required=True, help="run with the advisor OFF")
    parser.add_argument("--with", dest="with_ai", required=True, help="run with the advisor ON")
    args = parser.parse_args()

    a_dir, b_dir = find_run(Path(args.without)), find_run(Path(args.with_ai))
    a_log, b_log = parse_log(a_dir), parse_log(b_dir)
    a_t, b_t = load_json(a_dir / "physical_targets.json"), load_json(b_dir / "physical_targets.json")
    a_c, b_c = load_json(a_dir / "run_conditions.json"), load_json(b_dir / "run_conditions.json")

    print(f"A (advisor off): {a_dir}")
    print(f"B (advisor on) : {b_dir}\n")

    problems = 0

    # ---- are they comparable? --------------------------------------------
    for key in ("design_id", "floorplan_mode", "requested_utilization_percent",
                "grt_layer_adjustment", "clock_period_ns"):
        if a_c.get(key) != b_c.get(key):
            print(f"WARNING: runs differ in {key}: {a_c.get(key)} vs {b_c.get(key)}; "
                  f"the comparison is not valid.")
            problems += 1

    # ---- did the advisor run? --------------------------------------------
    print("== Did the advisor run?")

    if a_log["verdict"] or a_log["level"]:
        print("  WARNING: A shows advisor lines, so it is not an advisor-off run.")
        problems += 1
    else:
        print("  A: no advisor lines (as expected)")

    if b_log["warning"]:
        print(f"  B: ADVISOR DID NOT RUN. {b_log['warning']}")
        problems += 1
    elif b_log["level"] or b_log["verdict"]:
        print(f"  B: yes. source: {b_log['source']}")
        print(f"     verdict: {b_log['verdict']}   level: {b_log['level']}")
        print(f"     decision: {b_log['message']}")

        for reason in b_log["reasons"]:
            print(f"     reason: {reason}")
    else:
        print("  B: no advisor lines found. The advisor was not requested "
              "(AI_ADVICE_DIR / use_ai_advice off) or the run used an older flow_fir.tcl.")
        problems += 1

    # ---- what changed ------------------------------------------------------
    print("\n== What changed")
    print(f"  {'quantity':32} {'A (off)':>14} {'B (on)':>14} {'change':>12}")
    print(f"  {'placement density used':32} {str(a_log['density_used']):>14} {str(b_log['density_used']):>14}")

    better = worse = 0

    for label, key, lower_better in METRICS:
        x, y = number(a_t.get(key)), number(b_t.get(key))

        if x is None or y is None:
            print(f"  {label:32} {str(a_t.get(key)):>14} {str(b_t.get(key)):>14} {'n/a':>12}")
            continue

        delta = y - x
        pct = f"{100 * delta / abs(x):+.1f}%" if x else f"{delta:+.2f}"
        print(f"  {label:32} {x:>14.4g} {y:>14.4g} {pct:>12}")

        if lower_better is not None and abs(delta) > 1e-9:
            improved = delta < 0 if lower_better else delta > 0

            if label in ("routing usage (%)", "total overflow"):
                better += improved
                worse += not improved

    print("\n== Reading")

    if problems:
        print("  Fix the warnings above first; the comparison is not reliable until they are resolved.")
    elif a_log["density_used"] == b_log["density_used"] and a_t.get("grt_usage_percent") == b_t.get("grt_usage_percent"):
        print("  The advisor ran but changed nothing measurable here. That is expected when the verdict is ZERO,\n"
              "  or when the density cannot be lowered (core-utilization limit). Try a derated or high-utilization run.")
    elif worse and not better:
        print("  Routing usage or overflow got worse with the advisor in this pair. Do not generalise from one pair;\n"
              "  repeat on several configurations before drawing a conclusion.")
    elif better:
        print("  Routing usage or overflow improved with the advisor in this pair. This is one example; repeat on\n"
              "  several configurations (especially derated ones) before claiming an effect.")
    else:
        print("  No clear change in routing usage or overflow.")

    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
