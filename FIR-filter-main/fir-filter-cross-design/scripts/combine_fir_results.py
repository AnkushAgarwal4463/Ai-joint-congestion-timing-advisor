
#!/usr/bin/env python3
"""Combine actual FIR artifacts into an audit CSV; never invent matrix rows.

Discovers primary runs from run_conditions.csv and merges available
pre-placement, configuration and physical-target fields.

Comparison copies are excluded from primary-run discovery to prevent
baseline copies from being counted as duplicate experiments.

Missing measurements remain blank. The 576-run sweep is defined by
the workflow; this script reports only runs represented by downloaded
artifacts, so missing/failed configurations are not fabricated as rows.
"""

from __future__ import annotations

import argparse
import csv
import json
import re
import sys
from pathlib import Path


CORE = [
    "run_id",
    "configuration_status",
    "job_outcome",
    "last_completed_stage",
    "failure_reason",
    "feature_artifact_status",
    "feature_source_file",
    "status_source_file",
    "taps",
    "data_width",
    "coeff_width",
    "acc_width",
    "utilization",
    "place_density",
    "clock_period",
    "clock_period_ns",
    "frequency_mhz",
]


def rows(path: Path) -> list[dict[str, str]]:
    try:
        with Path(path).open(
            newline="",
            encoding="utf-8-sig",
        ) as f:
            return list(csv.DictReader(f))
    except (OSError, csv.Error, UnicodeError):
        return []


def one(path: Path) -> dict[str, str]:
    result = rows(path)
    return result[0] if result else {}


def read_json(path: Path):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else None
    except (OSError, json.JSONDecodeError, UnicodeError):
        return None


def norm(value) -> str:
    return re.sub(r"_tr[01]$", "", str(value or "").strip())


def num(value):
    try:
        return float(value) if str(value).strip() else None
    except (TypeError, ValueError):
        return None


def is_comparison_path(path: Path, root: Path) -> bool:
    """Return True if any path component below root is 'comparison'."""
    try:
        relative = path.relative_to(root)
    except ValueError:
        relative = path

    return any(
        part.casefold() == "comparison"
        for part in relative.parts
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__.splitlines()[0]
    )

    parser.add_argument(
        "--artifacts",
        required=True,
        type=Path,
    )
    parser.add_argument(
        "--output",
        required=True,
        type=Path,
    )

    # Retained for compatibility with the workflow CLI.
    # Artifact files drive the CSV rows; missing configurations
    # are never synthesized.
    parser.add_argument(
        "--run-mode",
        choices=("sweep", "single"),
        default="sweep",
    )
    parser.add_argument(
        "--single-taps",
        type=int,
        default=8,
    )
    parser.add_argument(
        "--single-data-width",
        type=int,
        default=8,
    )
    parser.add_argument(
        "--single-utilization",
        type=int,
        default=40,
    )
    parser.add_argument(
        "--single-clock-period",
        type=float,
        default=10.0,
    )
    parser.add_argument(
        "--clock-periods",
        default="5,7.5,10,12.5",
    )

    args = parser.parse_args()

    if not args.artifacts.is_dir():
        parser.error(
            f"artifact directory does not exist: {args.artifacts}"
        )

    # ---------------------------------------------------------
    # Discover primary run directories.
    # Comparison/baseline copies are deliberately excluded.
    # ---------------------------------------------------------

    runs = {}

    conditions_files = sorted(
        args.artifacts.rglob("run_conditions.csv")
    )

    skipped_comparison_runs = 0

    for conditions_path in conditions_files:
        directory = conditions_path.parent

        if is_comparison_path(directory, args.artifacts):
            skipped_comparison_runs += 1
            continue

        conditions = one(conditions_path)
        metadata = one(directory / "fir_features.csv")
        preplacement = one(
            directory / "preplacement_features.csv"
        )
        targets = one(directory / "physical_targets.csv")

        run_id = norm(
            conditions.get("run_id")
            or metadata.get("run_id")
            or directory.name
        )

        if not run_id:
            continue

        if run_id in runs:
            print(
                f"ERROR: duplicate primary run_id {run_id}: "
                f"{runs[run_id]['dir']} and {directory}",
                file=sys.stderr,
            )
            return 2

        runs[run_id] = {
            "dir": directory,
            "conditions": conditions,
            "meta": metadata,
            "pre": preplacement,
            "targets": targets,
        }

    # ---------------------------------------------------------
    # Discover status records.
    # Comparison copies are excluded here too, so a baseline
    # status record cannot override a primary run's status.
    # ---------------------------------------------------------

    statuses = {}
    status_paths = {}
    skipped_comparison_statuses = 0

    for json_path in sorted(args.artifacts.rglob("*.json")):

        if is_comparison_path(json_path, args.artifacts):
            skipped_comparison_statuses += 1
            continue

        value = read_json(json_path)

        if not value or not any(
            key in value
            for key in (
                "job_outcome",
                "last_completed_stage",
                "failure_reason",
            )
        ):
            continue

        run_id = norm(
            value.get("run_id") or json_path.stem
        )

        if run_id and run_id not in statuses:
            statuses[run_id] = value
            status_paths[run_id] = str(json_path)

    # ---------------------------------------------------------
    # Build CSV rows from discovered primary runs.
    # ---------------------------------------------------------

    output_rows = []
    extra_fields = set()

    for run_id, data in sorted(runs.items()):

        conditions = data["conditions"]
        metadata = data["meta"]
        preplacement = data["pre"]
        targets = data["targets"]
        status = statuses.get(run_id, {})

        if preplacement and targets:
            state = "artifacts_complete"
        elif preplacement:
            state = "features_present_targets_missing"
        elif targets:
            state = "targets_present_features_missing"
        else:
            state = "run_conditions_only"

        period = num(
            conditions.get("clock_period_ns")
            or metadata.get("clock_period_ns")
        )

        utilization = num(
            conditions.get("requested_utilization_percent")
        )

        row = {
            "run_id": (
                conditions.get("run_id")
                or metadata.get("run_id")
                or run_id
            ),
            "configuration_status": state,
            "job_outcome": status.get("job_outcome", ""),
            "last_completed_stage": status.get(
                "last_completed_stage", ""
            ),
            "failure_reason": status.get(
                "failure_reason", ""
            ),
            "feature_artifact_status": (
                "received" if preplacement else "missing"
            ),
            "feature_source_file": (
                str(data["dir"] / "preplacement_features.csv")
                if preplacement
                else ""
            ),
            "status_source_file": status_paths.get(
                run_id, ""
            ),
            "taps": metadata.get("taps", ""),
            "data_width": metadata.get("data_width", ""),
            "coeff_width": metadata.get("coeff_width", ""),
            "acc_width": metadata.get("acc_width", ""),
            "utilization": (
                utilization if utilization is not None else ""
            ),
            "place_density": conditions.get(
                "place_density_target", ""
            ),
            "clock_period": (
                period if period is not None else ""
            ),
            "clock_period_ns": (
                period if period is not None else ""
            ),
            "frequency_mhz": (
                1000.0 / period
                if period and period > 0
                else ""
            ),
            "run_directory": str(data["dir"]),
            "physical_targets_status": (
                "received" if targets else "missing"
            ),
        }

        for section in ("conditions", "pre", "targets"):
            for key, value in data[section].items():
                if key not in row:
                    row[key] = value
                    extra_fields.add(key)

        output_rows.append(row)

    # ---------------------------------------------------------
    # Include status-only records from primary artifact paths.
    # ---------------------------------------------------------

    for run_id, status in sorted(statuses.items()):

        if run_id in runs:
            continue

        row = {key: "" for key in CORE}

        row.update({
            "run_id": status.get("run_id", run_id),
            "configuration_status": (
                "status_only_no_run_conditions"
            ),
            "job_outcome": status.get("job_outcome", ""),
            "last_completed_stage": status.get(
                "last_completed_stage", ""
            ),
            "failure_reason": status.get(
                "failure_reason", ""
            ),
            "feature_artifact_status": "missing",
            "status_source_file": status_paths.get(
                run_id, ""
            ),
        })

        output_rows.append(row)

    if not output_rows:
        print(
            "ERROR: no primary run folders or status records found.",
            file=sys.stderr,
        )
        return 1

    # ---------------------------------------------------------
    # Write combined audit CSV.
    # ---------------------------------------------------------

    fields = CORE + sorted(extra_fields - set(CORE))

    for row in output_rows:
        for key in row:
            if key not in fields:
                fields.append(key)

    args.output.parent.mkdir(
        parents=True,
        exist_ok=True,
    )

    with args.output.open(
        "w",
        newline="",
        encoding="utf-8",
    ) as output_file:

        writer = csv.DictWriter(
            output_file,
            fieldnames=fields,
            extrasaction="ignore",
        )

        writer.writeheader()
        writer.writerows(output_rows)

    complete = sum(
        row["configuration_status"] == "artifacts_complete"
        for row in output_rows
    )

    print(f"Run folders discovered: {len(runs)}")
    print(
        "Comparison run folders skipped: "
        f"{skipped_comparison_runs}"
    )
    print(f"Status records found: {len(statuses)}")
    print(
        "Comparison status JSON files skipped: "
        f"{skipped_comparison_statuses}"
    )
    print(f"Rows written: {len(output_rows)}")
    print(f"Complete artifact sets: {complete}")
    print(
        "Configured sweep clock periods (ns): "
        f"{args.clock_periods}"
    )

    if args.run_mode == "sweep" and len(runs) != 576:
        print(
            "WARNING: expected 576 sweep configurations from "
            "the updated workflow; found artifacts for "
            f"{len(runs)} primary run folders. "
            "No missing rows were fabricated.",
            file=sys.stderr,
        )

    print(f"Combined CSV: {args.output}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
