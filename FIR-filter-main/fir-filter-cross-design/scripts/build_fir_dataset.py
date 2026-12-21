
#!/usr/bin/env python3
"""
Build the FIR ML dataset from downloaded physical-design run folders.

Required per run:
    run_conditions.csv
    preplacement_features.csv
    physical_targets.csv

Optional:
    fir_features.csv
    configuration.json
    grt_sweep_summary.csv

Strict data separation:
    Predictors:
        - Synthesized/pre-placement netlist features
        - Approved pre-placement run conditions

    Targets:
        - Placement and routing measurements
        - Global-routing congestion measurements

    Metadata only:
        - RTL parameters
        - AI/baseline mode
        - Timing-repair setting
        - Actual/recommended placement density
        - GRT sweep settings

Comparison copies are excluded.
Missing values are never estimated or replaced with zero.
Standard library only.
"""

from __future__ import annotations

import argparse
import csv
import json
import re
import sys
from pathlib import Path
from typing import Any


# ------------------------------------------------------------
# TARGETS: placement/routing outcomes only
# ------------------------------------------------------------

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


# ------------------------------------------------------------
# PREDICTORS: values available before placement
# ------------------------------------------------------------

CONDITION_PREDICTORS = (
    "requested_utilization_percent",
    "floorplan_utilization_percent",
    "core_area_scale",
    "place_density_target",
    "clock_period_ns",
    "die_width_um",
    "die_height_um",
    "die_area_um2",
    "core_width_um",
    "core_height_um",
    "core_area_um2",
    "netlist_area_um2",
    "core_utilization_netlist_percent",
)

# Only these synthesized/pre-placement fields may enter the model.
# Unknown columns are retained nowhere in the training table.
NETLIST_PREDICTOR_ALLOWLIST = (
    "cell_count",
    "combinational_cell_count",
    "sequential_cell_count",
    "avg_bit_fanout",
    "max_bit_fanout",
    "std_bit_fanout",
    "netname_count",
    "total_net_bits",
    "unique_cell_type_count",
    "buffer_inverter_count",
    "netlist_area_um2",
    "port_bit_count",
)

# Density is excluded by default until the flow proves it is a
# requested pre-placement setting (not a post-placement observation).
CONDITION_PREDICTORS_EXCLUDED_PENDING_PROVENANCE = (
    "place_density_target",
    "floorplan_utilization_percent",
    "core_area_scale",
    "die_width_um",
    "die_height_um",
    "die_area_um2",
    "core_width_um",
    "core_height_um",
    "core_area_um2",
    "netlist_area_um2",
    "core_utilization_netlist_percent",
)


# ------------------------------------------------------------
# METADATA: never automatically used as model predictors
# ------------------------------------------------------------

IDENTIFIERS = (
    "run_id",
    "design_id",
    "design_family",
    "source",
    "floorplan_mode",
    "geometry_source",
    "ai_mode",
    "timing_repair",
    "grt_layer_adjustment",
    "grt_congestion_iterations",
    "grt_routing_layers",
    "place_density_used",
    "actual_place_density",
    "recommended_place_density",
    "ai_advice_match",
    "ai_advice_applied",
    "ai_placement_status",
)


# RTL parameters are retained for traceability only.
RTL_PARAMETERS = (
    "taps",
    "data_width",
    "coeff_width",
    "acc_width",
)


GRT_SWEEP_METADATA = (
    "grt_layer_adjustment",
    "grt_congestion_iterations",
    "grt_routing_layers",
)


# ------------------------------------------------------------
# CSV / JSON HELPERS
# ------------------------------------------------------------

def read_one_row(path: Path) -> dict[str, str]:
    try:
        with path.open(
            newline="",
            encoding="utf-8-sig",
        ) as handle:
            rows = list(csv.DictReader(handle))
    except (OSError, csv.Error, UnicodeError):
        return {}

    return rows[0] if rows else {}


def read_rows(path: Path) -> list[dict[str, str]]:
    try:
        with path.open(
            newline="",
            encoding="utf-8-sig",
        ) as handle:
            return list(csv.DictReader(handle))
    except (OSError, csv.Error, UnicodeError):
        return []


def read_json(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(
            path.read_text(encoding="utf-8")
        )
    except (OSError, json.JSONDecodeError, UnicodeError):
        return {}

    return value if isinstance(value, dict) else {}


def normalize_key(value: Any) -> str:
    return re.sub(
        r"[^a-z0-9]+",
        "_",
        str(value or "").strip().lower(),
    ).strip("_")


def lookup(mapping: dict, *names: str) -> Any:
    normalized = {
        normalize_key(key): value
        for key, value in mapping.items()
    }

    for name in names:
        value = normalized.get(normalize_key(name))

        if value is not None and str(value).strip() != "":
            return value

    return ""


def first_value(*values: Any) -> Any:
    for value in values:
        if value is not None and str(value).strip() != "":
            return value

    return ""


def normalize_ai_mode(value: Any) -> str:
    if isinstance(value, bool):
        return "ai" if value else "baseline"

    text = str(value or "").strip().lower()

    if text in {
        "1", "true", "yes", "on", "enabled", "ai"
    }:
        return "ai"

    if text in {
        "0", "false", "no", "off", "disabled", "baseline"
    }:
        return "baseline"

    return ""


def normalize_bool(value: Any) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"

    text = str(value or "").strip().lower()

    if text in {"1", "true", "yes", "on", "enabled"}:
        return "true"

    if text in {"0", "false", "no", "off", "disabled"}:
        return "false"

    return ""


def is_number(value: Any) -> bool:
    try:
        number = float(value)

        return (
            number == number
            and number not in (float("inf"), float("-inf"))
        )
    except (TypeError, ValueError):
        return False


# ------------------------------------------------------------
# RUN DISCOVERY
# ------------------------------------------------------------

def is_comparison_path(
    path: Path,
    root: Path,
) -> bool:
    try:
        relative_parts = path.relative_to(root).parts
    except ValueError:
        relative_parts = path.parts

    return any(
        part.casefold() == "comparison"
        for part in relative_parts
    )


def discover_run_dirs(root: Path) -> tuple[list[Path], int]:
    """
    Find primary run directories.

    Any directory under a comparison/ path is excluded.
    """
    run_dirs = set()
    skipped = 0

    for conditions_file in root.rglob("run_conditions.csv"):
        run_dir = conditions_file.parent

        if is_comparison_path(run_dir, root):
            skipped += 1
            continue

        run_dirs.add(run_dir)

    return sorted(run_dirs), skipped


# ------------------------------------------------------------
# GRT METRICS
# ------------------------------------------------------------

def grt_columns(
    row: dict[str, str],
) -> dict[str, str]:
    """
    Extract GRT result fields only.

    Configuration fields are excluded because they are
    metadata, not congestion measurements.
    """
    excluded = {
        "grt_layer_adjustment",
        "grt_congestion_iterations",
        "grt_routing_layers",
    }

    return {
        key: value
        for key, value in row.items()
        if key.startswith("grt_")
        and key not in excluded
    }


def grt_target_columns(
    target_rows: list[dict[str, str]],
    sweep_rows: list[dict[str, str]],
) -> list[str]:
    fields = []

    for row in target_rows + sweep_rows:
        for key in grt_columns(row):
            if key not in fields:
                fields.append(key)

    return fields


# ------------------------------------------------------------
# RUN METADATA
# ------------------------------------------------------------

def get_run_metadata(
    conditions: dict[str, str],
    config_csv: dict[str, str],
    config_json: dict[str, Any],
    run_dir: Path,
) -> dict[str, str]:
    """
    Collect metadata without treating it as a predictor.
    """
    sources = [
        config_json,
        config_csv,
        conditions,
    ]

    def value(*names: str) -> Any:
        return first_value(
            *[
                lookup(source, *names)
                for source in sources
            ]
        )

    run_id = value("run_id") or run_dir.name

    metadata = {
        "run_id": str(run_id),
        "design_id": str(value("design_id")),
        "design_family": str(
            value("design_family") or "fir"
        ),
        "floorplan_mode": str(value("floorplan_mode")),
        "geometry_source": str(value("geometry_source")),
        "ai_mode": normalize_ai_mode(
            value("ai_mode", "ai_enabled", "use_ai")
        ),
        "timing_repair": normalize_bool(
            value(
                "enable_repair_timing",
                "timing_repair",
                "repair_timing",
            )
        ),
        "place_density_used": str(
            value("place_density_used")
        ),
        "actual_place_density": str(
            value(
                "actual_place_density",
                "placement_density_used",
            )
        ),
        "recommended_place_density": str(
            value(
                "recommended_place_density",
                "ai_recommended_place_density",
            )
        ),
        "ai_advice_match": str(
            value("ai_advice_match", "advice_match")
        ),
        "ai_advice_applied": str(
            value("ai_advice_applied", "ai_applied")
        ),
        "ai_placement_status": str(
            value(
                "ai_placement_status",
                "placement_status",
            )
        ),
    }

    # RTL parameters are metadata only.
    for key in RTL_PARAMETERS:
        metadata[key] = str(value(key))

    return metadata


# ------------------------------------------------------------
# BUILD DATASET ROWS
# ------------------------------------------------------------

def build_rows(
    run_dir: Path,
    dynamic_grt_targets: list[str],
) -> list[dict[str, str]]:
    conditions = read_one_row(
        run_dir / "run_conditions.csv"
    )

    netlist = read_one_row(
        run_dir / "preplacement_features.csv"
    )

    targets = read_one_row(
        run_dir / "physical_targets.csv"
    )

    config_csv = read_one_row(
        run_dir / "fir_features.csv"
    )

    config_json = read_json(
        run_dir / "configuration.json"
    )

    if not conditions:
        return []

    if not netlist:
        return []

    if not targets:
        return []

    metadata = get_run_metadata(
        conditions,
        config_csv,
        config_json,
        run_dir,
    )

    # --------------------------------------------------------
    # Base row: metadata only
    # --------------------------------------------------------

    base: dict[str, str] = {
        "design_family": metadata["design_family"],
        "run_id": metadata["run_id"],
        "design_id": metadata["design_id"],
        "floorplan_mode": metadata["floorplan_mode"],
        "geometry_source": metadata["geometry_source"],
        "ai_mode": metadata["ai_mode"],
        "timing_repair": metadata["timing_repair"],
        "place_density_used": metadata["place_density_used"],
        "actual_place_density": metadata["actual_place_density"],
        "recommended_place_density": (
            metadata["recommended_place_density"]
        ),
        "ai_advice_match": metadata["ai_advice_match"],
        "ai_advice_applied": metadata["ai_advice_applied"],
        "ai_placement_status": metadata["ai_placement_status"],
    }

    for key in RTL_PARAMETERS:
        base[key] = metadata[key]

    # --------------------------------------------------------
    # Predictors: ONLY pre-placement netlist features
    # --------------------------------------------------------

    excluded_netlist_metadata = {
        "run_id",
        "design_id",
        "design_family",
        "source",
        "ai_mode",
        "taps",
        "data_width",
        "coeff_width",
        "acc_width",
    }

    approved_netlist = {
        normalize_key(name): name
        for name in NETLIST_PREDICTOR_ALLOWLIST
    }
    for key, value in netlist.items():
        normalized = normalize_key(key)
        if normalized in excluded_netlist_metadata:
            continue
        if normalized not in approved_netlist:
            continue
        # Canonical names keep schemas stable across runs.
        base[approved_netlist[normalized]] = value

    # --------------------------------------------------------
    # Predictors: explicitly approved run conditions
    # --------------------------------------------------------

    for key in CONDITION_PREDICTORS:
        base[key] = lookup(conditions, key)

    # --------------------------------------------------------
    # Targets: placement and routing outcomes only
    # --------------------------------------------------------

    for key in PLACEMENT_TARGETS:
        base[key] = lookup(targets, key)

    # Keep any additional GRT result fields as targets.
    main_grt = grt_columns(targets)

    for key in dynamic_grt_targets:
        base[key] = main_grt.get(key, "")

    rows = []

    # --------------------------------------------------------
    # Main production global-routing result
    # --------------------------------------------------------

    main = dict(base)

    main["source"] = "main_flow"

    main["grt_congestion_iterations"] = lookup(
        conditions,
        "grt_congestion_iterations",
    )

    main["grt_layer_adjustment"] = str(
        lookup(
            conditions,
            "grt_layer_adjustment",
        )
    )

    min_layer = lookup(
        conditions,
        "route_min_layer",
    )

    max_layer = lookup(
        conditions,
        "route_max_layer",
    )

    main["grt_routing_layers"] = (
        f"{min_layer}-{max_layer}"
        if min_layer and max_layer
        else ""
    )

    rows.append(main)

    # --------------------------------------------------------
    # GRT capacity-derating sweep
    # --------------------------------------------------------

    sweep_rows = read_rows(
        run_dir / "grt_sweep_summary.csv"
    )

    for sweep in sweep_rows:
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

        sweep_metrics = grt_columns(sweep)

        for key in dynamic_grt_targets:
            point[key] = sweep_metrics.get(key, "")

        rows.append(point)

    return rows


# ------------------------------------------------------------
# COLUMN CLASSIFICATION
# ------------------------------------------------------------

def classify_columns(
    fields: list[str],
    dynamic_grt_targets: list[str],
) -> dict[str, Any]:
    """
    Explicit classification prevents accidental target leakage.
    """
    target_names = set(PLACEMENT_TARGETS)
    target_names.update(dynamic_grt_targets)

    metadata_names = set(IDENTIFIERS)
    metadata_names.update(RTL_PARAMETERS)

    predictor_condition_names = set(
        CONDITION_PREDICTORS
    )

    netlist_predictors = [
        key for key in NETLIST_PREDICTOR_ALLOWLIST
        if key in fields
    ]

    return {
        "identifiers_and_metadata": [
            key for key in fields
            if key in metadata_names
        ],
        "rtl_parameters_do_not_use_as_predictors": [
            key for key in RTL_PARAMETERS
            if key in fields
        ],
        "netlist_features_predictors": netlist_predictors,
        "run_condition_predictors": [
            key for key in CONDITION_PREDICTORS
            if key in fields
            and key not in CONDITION_PREDICTORS_EXCLUDED_PENDING_PROVENANCE
        ],
        "targets": [
            key for key in fields
            if key in target_names
        ],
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
        "source_column": "source",
        "ai_mode_policy": (
            "Metadata only. Do not use as an ordinary predictor "
            "when training a model intended to generalize across "
            "baseline and AI-assisted runs."
        ),
        "density_policy": (
            "Density-related fields are excluded from predictors until "
            "the flow proves they are selected before placement. "
            "Actual/effective/recommended density are metadata or targets."
        ),
        "netlist_predictor_allowlist": list(NETLIST_PREDICTOR_ALLOWLIST),
        "excluded_condition_predictors_pending_provenance": list(
            CONDITION_PREDICTORS_EXCLUDED_PENDING_PROVENANCE
        ),
    }


# ------------------------------------------------------------
# MAIN
# ------------------------------------------------------------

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
        print(
            f"ERROR: not a folder: {root}",
            file=sys.stderr,
        )
        return 1

    # --------------------------------------------------------
    # Discover primary runs
    # --------------------------------------------------------

    run_dirs, comparison_dirs_skipped = (
        discover_run_dirs(root)
    )

    if not run_dirs:
        print(
            "ERROR: no primary run directories found.",
            file=sys.stderr,
        )
        return 1

    # --------------------------------------------------------
    # Discover dynamic GRT target columns
    # --------------------------------------------------------

    target_rows = []
    sweep_rows_all = []

    for run_dir in run_dirs:
        target_rows.append(
            read_one_row(
                run_dir / "physical_targets.csv"
            )
        )

        sweep_rows_all.extend(
            read_rows(
                run_dir / "grt_sweep_summary.csv"
            )
        )

    dynamic_grt_targets = grt_target_columns(
        target_rows,
        sweep_rows_all,
    )

    # --------------------------------------------------------
    # Build dataset
    # --------------------------------------------------------

    all_rows: list[dict[str, str]] = []
    skipped = 0

    seen_run_ids: dict[str, Path] = {}

    netlist_predictor_fields = set()

    for run_dir in run_dirs:
        netlist = read_one_row(
            run_dir / "preplacement_features.csv"
        )

        allowed = {normalize_key(x) for x in NETLIST_PREDICTOR_ALLOWLIST}
        for key in netlist:
            if normalize_key(key) in allowed:
                canonical = next(
                    x for x in NETLIST_PREDICTOR_ALLOWLIST
                    if normalize_key(x) == normalize_key(key)
                )
                netlist_predictor_fields.add(canonical)

        rows = build_rows(
            run_dir,
            dynamic_grt_targets,
        )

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
        print(
            "ERROR: no complete runs found.",
            file=sys.stderr,
        )
        return 1

    # --------------------------------------------------------
    # Collect CSV fields
    # --------------------------------------------------------

    fields: list[str] = []

    for row in all_rows:
        for key in row:
            if key not in fields:
                fields.append(key)

    # --------------------------------------------------------
    # Write dataset CSV
    # --------------------------------------------------------

    output = Path(args.output)
    output.parent.mkdir(
        parents=True,
        exist_ok=True,
    )

    with output.open(
        "w",
        newline="",
        encoding="utf-8",
    ) as handle:
        writer = csv.DictWriter(
            handle,
            fieldnames=fields,
            extrasaction="ignore",
        )

        writer.writeheader()
        writer.writerows(all_rows)

    # --------------------------------------------------------
    # Explicit feature/target classification
    # --------------------------------------------------------

    columns = classify_columns(
        fields,
        dynamic_grt_targets,
    )

    columns["netlist_features_predictors"] = sorted(
        key for key in netlist_predictor_fields
        if key in fields
    )

    columns["missingness_by_column"] = {
        key: sum(
            1 for row in all_rows
            if str(row.get(key, "")).strip() == ""
        )
        for key in fields
    }
    columns["row_count"] = len(all_rows)
    columns["training_source_policy"] = (
        "Filter source == main_flow for primary model training. "
        "GRT sweep rows are separate experiments and must be grouped "
        "with their parent run_id if used."
    )

    # Ensure predictor and target groups do not overlap.
    predictor_set = set(
        columns["netlist_features_predictors"]
    )
    predictor_set.update(
        columns["run_condition_predictors"]
    )

    target_set = set(columns["targets"])

    overlap = predictor_set.intersection(target_set)

    if overlap:
        print(
            "ERROR: predictor/target leakage detected: "
            + ", ".join(sorted(overlap)),
            file=sys.stderr,
        )
        return 3

    columns_path = (
        Path(args.columns_output)
        if args.columns_output
        else output.with_name(
            output.stem + "_columns.json"
        )
    )

    columns_path.parent.mkdir(
        parents=True,
        exist_ok=True,
    )

    columns_path.write_text(
        json.dumps(columns, indent=2) + "\n",
        encoding="utf-8",
    )

    # --------------------------------------------------------
    # Summary
    # --------------------------------------------------------

    main_flow_rows = sum(
        row.get("source") == "main_flow"
        for row in all_rows
    )

    sweep_count = sum(
        row.get("source") == "grt_sweep"
        for row in all_rows
    )

    overflow_rows = sum(
        1
        for row in all_rows
        if is_number(
            row.get("grt_total_overflow", "")
        )
        and float(row["grt_total_overflow"]) > 0
    )

    baseline_runs = sum(
        1
        for row in all_rows
        if row.get("source") == "main_flow"
        and row.get("ai_mode") == "baseline"
    )

    ai_runs = sum(
        1
        for row in all_rows
        if row.get("source") == "main_flow"
        and row.get("ai_mode") == "ai"
    )

    print(f"Run directories found       : {len(run_dirs)}")
    print(
        "Comparison directories skipped: "
        f"{comparison_dirs_skipped}"
    )
    print(f"Unique runs used            : {len(seen_run_ids)}")
    print(f"Skipped incomplete runs     : {skipped}")
    print(f"Main-flow rows              : {main_flow_rows}")
    print(f"GRT sweep rows              : {sweep_count}")
    print(f"Total rows written          : {len(all_rows)}")
    print(f"Baseline main-flow runs     : {baseline_runs}")
    print(f"AI main-flow runs           : {ai_runs}")
    print(f"Rows with positive overflow : {overflow_rows}")
    print(
        "Netlist predictor columns  : "
        f"{len(columns['netlist_features_predictors'])}"
    )
    print(
        "Condition predictor columns: "
        f"{len(columns['run_condition_predictors'])}"
    )
    print(
        f"Target columns             : {len(columns['targets'])}"
    )
    print(f"Total CSV columns           : {len(fields)}")
    print(f"Dataset CSV                 : {output}")
    print(f"Column definition JSON      : {columns_path}")

    if overflow_rows == 0:
        print(
            "NOTE: no row has positive GRT overflow. "
            "Continuous congestion usage/demand/resource targets "
            "may still provide useful variation. Verify their "
            "availability before training."
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
