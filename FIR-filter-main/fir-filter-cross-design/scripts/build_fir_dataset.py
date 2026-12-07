
#!/usr/bin/env python3
"""Build the FIR ML dataset from downloaded run folders.

Reads run directories containing:
    run_conditions.csv
    preplacement_features.csv
    physical_targets.csv

Comparison copies are excluded to prevent duplicate run IDs.

Writes:
    fir_dataset.csv
    fir_dataset_columns.json

Unavailable values stay empty. Nothing is estimated or filled in.
Standard library only.
"""

from __future__ import annotations

import argparse
import csv
import json
import sys
from pathlib import Path

# Placement/routing outcomes taken from the main flow. These are targets.
PLACEMENT_TARGETS = (
    "wirelength_um",
    "via_count",
    "final_detailed_route_violations",
    "wns_setup_ns",
    "tns_setup_ns",
    "wns_hold_ns",
    "effective_place_density",
    "design_area_um2",
)

# Run conditions known before placement.
CONDITION_PREDICTORS = (
    "requested_utilization_percent",
    "floorplan_utilization_percent",
    "core_area_scale",
    "place_density_target",
    "place_density_used",
    "clock_period_ns",
    "die_width_um",
    "die_height_um",
    "die_area_um2",
    "core_width_um",
    "core_height_um",
    "core_area_um2",
    "netlist_area_um2",
    "core_utilization_netlist_percent",
    "grt_layer_adjustment",
)

IDENTIFIERS = (
    "run_id",
    "design_id",
    "design_family",
    "source",
    "grt_congestion_iterations",
    "grt_routing_layers",
    "floorplan_mode",
    "geometry_source",
)

# RTL parameters are recorded for traceability, never used as predictors.
RTL_PARAMETERS = ("taps", "data_width", "coeff_width", "acc_width")


def read_one_row(path: Path) -> dict[str, str]:
    try:
        with path.open(newline="", encoding="utf-8-sig") as handle:
            rows = list(csv.DictReader(handle))
    except (OSError, csv.Error, UnicodeError):
        return {}

    return rows[0] if rows else {}


def read_rows(path: Path) -> list[dict[str, str]]:
    try:
        with path.open(newline="", encoding="utf-8-sig") as handle:
            return list(csv.DictReader(handle))
    except (OSError, csv.Error, UnicodeError):
        return []


def is_number(text: str) -> bool:
    try:
        float(text)
        return True
    except (TypeError, ValueError):
        return False


def discover_run_dirs(root: Path) -> list[Path]:
    """Find primary run directories, excluding comparison copies."""

    run_dirs = set()

    for conditions_file in root.rglob("run_conditions.csv"):
        run_dir = conditions_file.parent

        relative_parts = run_dir.relative_to(root).parts

        # Comparison/baseline runs are copies of primary runs.
        if any(part.casefold() == "comparison"
               for part in relative_parts):
            continue

        run_dirs.add(run_dir)

    return sorted(run_dirs)


def grt_columns(row: dict[str, str]) -> dict[str, str]:
    """Return GRT metrics, excluding configuration fields."""

    excluded = {
        "grt_layer_adjustment",
        "grt_congestion_iterations",
        "grt_routing_layers",
    }

    return {
        key: value
        for key, value in row.items()
        if key.startswith("grt_") and key not in excluded
    }


def build_rows(run_dir: Path) -> list[dict[str, str]]:
    conditions = read_one_row(run_dir / "run_conditions.csv")
    netlist = read_one_row(run_dir / "preplacement_features.csv")
    targets = read_one_row(run_dir / "physical_targets.csv")
    config = read_one_row(run_dir / "fir_features.csv")

    if not (conditions and netlist and targets):
        return []

    base: dict[str, str] = {
        "design_family": "fir",
        "run_id": conditions.get("run_id") or run_dir.name,
        "design_id": conditions.get("design_id", ""),
        "floorplan_mode": conditions.get("floorplan_mode", ""),
        "geometry_source": conditions.get("geometry_source", ""),
    }

    for key in RTL_PARAMETERS:
        base[key] = config.get(key, "")

    base.update(netlist)

    for key in CONDITION_PREDICTORS:
        base[key] = conditions.get(key, "")

    for key in PLACEMENT_TARGETS:
        base[key] = targets.get(key, "")

    rows = []

    # Production global-routing result.
    main = dict(base)
    main["source"] = "main_flow"
    main["grt_congestion_iterations"] = "50"
    main["grt_routing_layers"] = (
        f"{conditions.get('route_min_layer', '')}-"
        f"{conditions.get('route_max_layer', '')}"
    )
    main.update(grt_columns(targets))
    rows.append(main)

    # Capacity-derating points on the saved placement.
    for sweep in read_rows(run_dir / "grt_sweep_summary.csv"):
        point = dict(base)
        point["source"] = "grt_sweep"
        point["grt_layer_adjustment"] = sweep.get(
            "grt_layer_adjustment", ""
        )
        point["grt_congestion_iterations"] = sweep.get(
            "grt_congestion_iterations", ""
        )
        point["grt_routing_layers"] = sweep.get(
            "grt_routing_layers", ""
        )
        point.update(grt_columns(sweep))
        rows.append(point)

    return rows


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__.splitlines()[0]
    )
    parser.add_argument(
        "--artifacts",
        required=True,
        help="Folder containing downloaded run folders",
    )
    parser.add_argument(
        "--output",
        default="fir_dataset.csv",
    )
    parser.add_argument(
        "--columns-output",
        default=None,
        help="Defaults to <output stem>_columns.json",
    )
    args = parser.parse_args()

    root = Path(args.artifacts)

    if not root.is_dir():
        print(f"ERROR: not a folder: {root}", file=sys.stderr)
        return 1

    # Discover primary runs only. Comparison copies are excluded.
    run_dirs = discover_run_dirs(root)

    if not run_dirs:
        print("ERROR: no run directories found.", file=sys.stderr)
        return 1

    all_rows: list[dict[str, str]] = []
    skipped = 0

    # Keep track of run IDs to prevent duplicate dataset entries.
    seen_run_ids: dict[str, Path] = {}

    for run_dir in run_dirs:
        rows = build_rows(run_dir)

        if not rows:
            skipped += 1
            print(
                f"WARNING: incomplete run skipped: {run_dir}",
                file=sys.stderr,
            )
            continue

        run_id = rows[0]["run_id"]

        if run_id in seen_run_ids:
            print(
                f"ERROR: duplicate run_id {run_id}\n"
                f"  First occurrence : {seen_run_ids[run_id]}\n"
                f"  Duplicate         : {run_dir}",
                file=sys.stderr,
            )
            return 2

        seen_run_ids[run_id] = run_dir
        all_rows.extend(rows)

    if not all_rows:
        print("ERROR: no complete runs found.", file=sys.stderr)
        return 1

    # Collect all output columns.
    fields: list[str] = []

    for row in all_rows:
        for key in row:
            if key not in fields:
                fields.append(key)

    output = Path(args.output)

    with output.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fields)
        writer.writeheader()
        writer.writerows(all_rows)

    targets = [
        key for key in fields
        if (
            key in PLACEMENT_TARGETS
            or (
                key.startswith("grt_")
                and key not in (
                    "grt_layer_adjustment",
                    "grt_congestion_iterations",
                    "grt_routing_layers",
                )
            )
        )
    ]

    netlist_features = [
        key for key in fields
        if key not in IDENTIFIERS
        and key not in RTL_PARAMETERS
        and key not in CONDITION_PREDICTORS
        and key not in targets
    ]

    columns = {
        "identifiers": [
            key for key in IDENTIFIERS if key in fields
        ],
        "rtl_parameters_do_not_use_as_predictors": [
            key for key in RTL_PARAMETERS if key in fields
        ],
        "netlist_features_predictors": netlist_features,
        "run_condition_predictors": [
            key for key in CONDITION_PREDICTORS if key in fields
        ],
        "targets": targets,
        "recommended_continuous_targets": [
            key for key in (
                "grt_usage_percent",
                "grt_total_demand",
                "grt_total_resource",
                "grt_total_overflow",
                "grt_max_horizontal_overflow",
                "grt_max_vertical_overflow",
            )
            if key in fields
        ],
        "group_column_for_cross_design_validation": "design_id",
    }

    columns_path = (
        Path(args.columns_output)
        if args.columns_output
        else output.with_name(output.stem + "_columns.json")
    )

    columns_path.write_text(
        json.dumps(columns, indent=2) + "\n",
        encoding="utf-8",
    )

    sweep_rows = sum(
        1 for row in all_rows if row["source"] == "grt_sweep"
    )

    overflow_rows = sum(
        1
        for row in all_rows
        if is_number(row.get("grt_total_overflow", ""))
        and float(row["grt_total_overflow"]) > 0
    )

    print(f"Run directories found : {len(run_dirs)}")
    print(f"Unique runs used      : {len(seen_run_ids)}")
    print(f"Skipped runs          : {skipped}")
    print(f"Rows written          : {len(all_rows)}")
    print(f"GRT sweep rows        : {sweep_rows}")
    print(f"Rows with overflow    : {overflow_rows}")
    print(f"Columns               : {len(fields)}")
    print(f"Wrote {output} and {columns_path}")

    if overflow_rows == 0:
        print(
            "NOTE: no row has positive overflow. "
            "Train on continuous usage targets, or extend the capacity sweep."
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
