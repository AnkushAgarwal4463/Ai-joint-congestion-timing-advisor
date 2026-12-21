
#!/usr/bin/env python3
"""
Combine FIR artifacts into an audit CSV and baseline-versus-AI report.

- Discovers actual runs from run_conditions.csv.
- Excludes comparison/ copies from primary-run discovery.
- Preserves timing-repair identity (_tr0 / _tr1).
- Reads configuration.json, fir_features.csv,
  preplacement_features.csv, physical_targets.csv and status JSON.
- Keeps missing measurements blank.
- Pairs baseline and AI runs only when configurations match.
- Marks density mismatches and incomplete comparisons invalid.
- Never fabricates missing runs or metric values.
"""

from __future__ import annotations

import argparse
import csv
import json
import re
import sys
from pathlib import Path
from typing import Any


CORE = [
    "run_id",
    "design_id",
    "design_family",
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
    "ai_mode",
    "timing_repair",
    "requested_place_density",
    "actual_place_density",
    "recommended_place_density",
    "ai_advice_match",
    "ai_advice_applied",
    "ai_placement_status",
    "run_directory",
    "physical_targets_status",
]


METRIC_ALIASES = {
    "wirelength": [
        "wirelength_um",
        "wirelength",
        "total_wirelength",
        "global_route_wirelength",
        "routed_wirelength",
        "estimated_wirelength",
    ],
    "wns": [
        "wns_setup_ns",
        "wns",
        "setup_wns",
        "setup_slack",
        "worst_negative_slack",
    ],
    "tns": [
        "tns_setup_ns",
        "tns",
        "setup_tns",
        "total_negative_slack",
    ],
    "hold_wns": [
        "wns_hold_ns",
        "hold_wns",
        "hold_slack",
        "worst_hold_slack",
    ],
    "congestion": [
        "grt_usage_percent",
        "grt_total_demand",
        "grt_total_resource",
        "congestion",
        "congestion_percent",
        "total_congestion",
        "congestion_usage_percent",
        "global_route_congestion",
    ],
    "drc_violations": [
        "final_detailed_route_violations",
        "drc_violations",
        "drc_count",
        "violation_count",
        "total_violations",
    ],
    "overflow": [
        "grt_total_overflow",
        "overflow",
        "global_route_overflow",
        "total_overflow",
    ],
}


MATCH_FIELDS = [
    "design_id",
    "taps",
    "data_width",
    "coeff_width",
    "acc_width",
    "utilization",
    "clock_period_ns",
    "timing_repair",
]


def read_csv_rows(path: Path) -> list[dict[str, str]]:
    try:
        with path.open(
            newline="",
            encoding="utf-8-sig",
        ) as file:
            return list(csv.DictReader(file))
    except (OSError, csv.Error, UnicodeError):
        return []


def read_one_csv(path: Path) -> dict[str, str]:
    result = read_csv_rows(path)
    return result[0] if result else {}


def read_json(path: Path) -> dict[str, Any] | None:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else None
    except (OSError, json.JSONDecodeError, UnicodeError):
        return None


def norm_run_id(value: Any) -> str:
    """
    Normalize whitespace only.

    Do not strip _tr0 / _tr1:
    timing-repair variants are different experiments.
    """
    return str(value or "").strip()


def key_name(value: Any) -> str:
    return re.sub(
        r"[^a-z0-9]+",
        "_",
        str(value or "").strip().lower(),
    ).strip("_")


def num(value: Any) -> float | None:
    if value is None:
        return None

    try:
        text = str(value).strip()

        if not text:
            return None

        result = float(text)

        if result != result:
            return None

        return result
    except (TypeError, ValueError):
        return None


def first_value(*values: Any) -> Any:
    for value in values:
        if value is not None and str(value).strip() != "":
            return value
    return ""


def lookup(mapping: dict, *names: str) -> Any:
    """
    Case-insensitive lookup supporting common naming variants.
    """
    normalized = {
        key_name(key): value
        for key, value in mapping.items()
    }

    for name in names:
        candidate = normalized.get(key_name(name))

        if candidate is not None and str(candidate).strip() != "":
            return candidate

    return ""


def is_comparison_path(path: Path, root: Path) -> bool:
    try:
        relative = path.relative_to(root)
    except ValueError:
        relative = path

    return any(
        part.casefold() == "comparison"
        for part in relative.parts
    )


def normalize_ai_mode(value: Any) -> str:
    if isinstance(value, bool):
        return "ai" if value else "baseline"

    text = str(value or "").strip().lower()

    if text in {"1", "true", "yes", "ai", "enabled", "on"}:
        return "ai"

    if text in {"0", "false", "no", "baseline", "disabled", "off"}:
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


def get_configuration(directory: Path) -> dict[str, Any]:
    """
    Read configuration metadata.

    Supports configuration.json and configuration.csv.
    """
    value = read_json(directory / "configuration.json")

    if value:
        return value

    return read_one_csv(directory / "configuration.csv")


def metric_value(
    mappings: list[dict],
    aliases: list[str],
) -> Any:
    for mapping in mappings:
        value = lookup(mapping, *aliases)

        if value != "":
            return value

    return ""


def get_run_field(
    name: str,
    conditions: dict,
    config: dict,
    metadata: dict,
    pre: dict,
    targets: dict,
) -> Any:
    sources = [
        config,
        conditions,
        metadata,
        pre,
        targets,
    ]

    aliases = {
        "design_id": ["design_id", "design_name", "design"],
        "design_family": ["design_family", "family"],
        "taps": ["taps", "num_taps", "tap_count"],
        "data_width": ["data_width", "width"],
        "coeff_width": ["coeff_width", "coefficient_width"],
        "acc_width": ["acc_width", "accumulator_width"],
        "utilization": [
            "requested_utilization_percent",
            "utilization",
            "util",
        ],
        "clock_period_ns": [
            "clock_period_ns",
            "clk_period",
            "clock_period",
        ],
        "timing_repair": [
            "enable_repair_timing",
            "timing_repair",
            "repair_timing",
        ],
        "ai_mode": [
            "ai_mode",
            "ai_enabled",
            "use_ai",
        ],
        "requested_place_density": [
            "requested_place_density",
            "place_density_target",
            "place_density",
        ],
        "actual_place_density": [
            "actual_place_density",
            "placement_density_used",
            "place_density_used",
        ],
        "recommended_place_density": [
            "recommended_place_density",
            "ai_recommended_place_density",
        ],
        "ai_advice_match": [
            "ai_advice_match",
            "advice_match",
        ],
        "ai_advice_applied": [
            "ai_advice_applied",
            "ai_applied",
        ],
        "ai_placement_status": [
            "ai_placement_status",
            "placement_status",
        ],
    }

    return first_value(
        *[
            lookup(source, *aliases[name])
            for source in sources
        ]
    )


def load_status_records(
    root: Path,
) -> tuple[dict, dict, int]:
    statuses = {}
    status_paths = {}
    skipped = 0

    for json_path in sorted(root.rglob("*.json")):
        if is_comparison_path(json_path, root):
            skipped += 1
            continue

        value = read_json(json_path)

        if not value:
            continue

        if not any(
            key in value
            for key in (
                "job_outcome",
                "last_completed_stage",
                "failure_reason",
            )
        ):
            continue

        run_id = norm_run_id(
            value.get("run_id") or json_path.stem
        )

        if run_id and run_id not in statuses:
            statuses[run_id] = value
            status_paths[run_id] = str(json_path)

    return statuses, status_paths, skipped


def discover_runs(root: Path) -> tuple[dict, int]:
    runs = {}
    skipped = 0

    for conditions_path in sorted(
        root.rglob("run_conditions.csv")
    ):
        directory = conditions_path.parent

        if is_comparison_path(directory, root):
            skipped += 1
            continue

        conditions = read_one_csv(conditions_path)
        metadata = read_one_csv(directory / "fir_features.csv")
        pre = read_one_csv(
            directory / "preplacement_features.csv"
        )
        targets = read_one_csv(
            directory / "physical_targets.csv"
        )
        config = get_configuration(directory)

        run_id = norm_run_id(
            first_value(
                lookup(conditions, "run_id"),
                lookup(config, "run_id"),
                lookup(metadata, "run_id"),
                directory.name,
            )
        )

        if not run_id:
            continue

        if run_id in runs:
            print(
                f"ERROR: duplicate primary run_id {run_id}: "
                f"{runs[run_id]['dir']} and {directory}",
                file=sys.stderr,
            )
            raise RuntimeError("Duplicate primary run ID")

        runs[run_id] = {
            "dir": directory,
            "conditions": conditions,
            "config": config,
            "meta": metadata,
            "pre": pre,
            "targets": targets,
        }

    return runs, skipped


def build_audit_row(
    run_id: str,
    data: dict,
    status: dict,
    status_path: str,
) -> dict:
    conditions = data["conditions"]
    config = data["config"]
    metadata = data["meta"]
    pre = data["pre"]
    targets = data["targets"]

    if pre and targets:
        state = "artifacts_complete"
    elif pre:
        state = "features_present_targets_missing"
    elif targets:
        state = "targets_present_features_missing"
    else:
        state = "run_conditions_only"

    period = num(
        get_run_field(
            "clock_period_ns",
            conditions,
            config,
            metadata,
            pre,
            targets,
        )
    )

    utilization = num(
        get_run_field(
            "utilization",
            conditions,
            config,
            metadata,
            pre,
            targets,
        )
    )

    ai_mode = normalize_ai_mode(
        get_run_field(
            "ai_mode",
            conditions,
            config,
            metadata,
            pre,
            targets,
        )
    )

    timing_repair = normalize_bool(
        get_run_field(
            "timing_repair",
            conditions,
            config,
            metadata,
            pre,
            targets,
        )
    )

    requested_density = get_run_field(
        "requested_place_density",
        conditions,
        config,
        metadata,
        pre,
        targets,
    )

    actual_density = get_run_field(
        "actual_place_density",
        conditions,
        config,
        metadata,
        pre,
        targets,
    )

    recommended_density = get_run_field(
        "recommended_place_density",
        conditions,
        config,
        metadata,
        pre,
        targets,
    )

    row = {
        "run_id": run_id,
        "design_id": get_run_field(
            "design_id", conditions, config, metadata, pre, targets
        ),
        "design_family": get_run_field(
            "design_family", conditions, config, metadata, pre, targets
        ),
        "configuration_status": state,
        "job_outcome": status.get("job_outcome", ""),
        "last_completed_stage": status.get(
            "last_completed_stage", ""
        ),
        "failure_reason": status.get("failure_reason", ""),
        "feature_artifact_status": (
            "received" if pre else "missing"
        ),
        "feature_source_file": (
            str(data["dir"] / "preplacement_features.csv")
            if pre else ""
        ),
        "status_source_file": status_path,
        "taps": get_run_field(
            "taps", conditions, config, metadata, pre, targets
        ),
        "data_width": get_run_field(
            "data_width", conditions, config, metadata, pre, targets
        ),
        "coeff_width": get_run_field(
            "coeff_width", conditions, config, metadata, pre, targets
        ),
        "acc_width": get_run_field(
            "acc_width", conditions, config, metadata, pre, targets
        ),
        "utilization": (
            utilization if utilization is not None else ""
        ),
        "place_density": requested_density,
        "clock_period": (
            period if period is not None else ""
        ),
        "clock_period_ns": (
            period if period is not None else ""
        ),
        "frequency_mhz": (
            1000.0 / period
            if period is not None and period > 0
            else ""
        ),
        "ai_mode": ai_mode,
        "timing_repair": timing_repair,
        "requested_place_density": requested_density,
        "actual_place_density": actual_density,
        "recommended_place_density": recommended_density,
        "ai_advice_match": get_run_field(
            "ai_advice_match",
            conditions, config, metadata, pre, targets
        ),
        "ai_advice_applied": get_run_field(
            "ai_advice_applied",
            conditions, config, metadata, pre, targets
        ),
        "ai_placement_status": get_run_field(
            "ai_placement_status",
            conditions, config, metadata, pre, targets
        ),
        "run_directory": str(data["dir"]),
        "physical_targets_status": (
            "received" if targets else "missing"
        ),
    }

    # Preserve all available source fields.
    for section in (
        "conditions",
        "config",
        "meta",
        "pre",
        "targets",
    ):
        for key, value in data[section].items():
            if key not in row:
                row[key] = value

    return row


def canonical_match_value(field: str, value: Any) -> str:
    if value is None or str(value).strip() == "":
        return ""

    if field in {
        "utilization",
        "clock_period_ns",
    }:
        number = num(value)
        return "" if number is None else f"{number:.8g}"

    if field == "timing_repair":
        return normalize_bool(value)

    return str(value).strip().lower()


def compare_pair(
    baseline: dict,
    ai: dict,
) -> dict:
    result = {}

    missing_match_fields = []
    mismatches = []

    for field in MATCH_FIELDS:
        base_value = canonical_match_value(
            field, baseline.get(field, "")
        )
        ai_value = canonical_match_value(
            field, ai.get(field, "")
        )

        result[f"baseline_{field}"] = base_value
        result[f"ai_{field}"] = ai_value

        if not base_value or not ai_value:
            missing_match_fields.append(field)
        elif base_value != ai_value:
            mismatches.append(field)

    density_base = num(
        baseline.get("actual_place_density")
    )
    density_ai = num(
        ai.get("actual_place_density")
    )

    density_match = (
        density_base is not None
        and density_ai is not None
        and abs(density_base - density_ai) <= 1e-6
    )

    result["baseline_run_id"] = baseline["run_id"]
    result["ai_run_id"] = ai["run_id"]

    result["baseline_actual_place_density"] = (
        density_base if density_base is not None else ""
    )
    result["ai_actual_place_density"] = (
        density_ai if density_ai is not None else ""
    )

    result["density_match"] = (
        "true" if density_match else "false"
    )

    requested_base = num(baseline.get("requested_place_density"))
    requested_ai = num(ai.get("requested_place_density"))
    requested_density_match = (
        requested_base is not None
        and requested_ai is not None
        and abs(requested_base - requested_ai) <= 1e-6
    )
    result["requested_density_match"] = str(
        requested_density_match
    ).lower()
    result["baseline_requested_place_density"] = (
        requested_base if requested_base is not None else ""
    )
    result["ai_requested_place_density"] = (
        requested_ai if requested_ai is not None else ""
    )
    result["ai_actual_density_changed_vs_baseline"] = (
        "unknown" if density_base is None or density_ai is None
        else ("true" if abs(density_base - density_ai) > 1e-6 else "false")
    )
    result["baseline_ai_advice_applied"] = baseline.get("ai_advice_applied", "")
    result["ai_ai_advice_applied"] = ai.get("ai_advice_applied", "")
    result["baseline_ai_placement_status"] = baseline.get("ai_placement_status", "")
    result["ai_ai_placement_status"] = ai.get("ai_placement_status", "")

    result["configuration_mismatches"] = ";".join(mismatches)
    result["missing_match_fields"] = ";".join(
        missing_match_fields
    )

    base_artifacts_complete = (
        baseline.get("configuration_status") == "artifacts_complete"
    )
    ai_artifacts_complete = (
        ai.get("configuration_status") == "artifacts_complete"
    )

    success_values = {"success", "succeeded", "completed", "complete", "passed", "true", "0"}
    base_outcome = str(baseline.get("job_outcome", "")).strip().lower()
    ai_outcome = str(ai.get("job_outcome", "")).strip().lower()
    base_success = base_outcome in success_values
    ai_success = ai_outcome in success_values
    base_complete = base_artifacts_complete and base_success
    ai_complete = ai_artifacts_complete and ai_success

    result["baseline_artifacts_complete"] = str(
        base_artifacts_complete
    ).lower()
    result["ai_artifacts_complete"] = str(
        ai_artifacts_complete
    ).lower()
    result["baseline_job_success"] = str(base_success).lower()
    result["ai_job_success"] = str(ai_success).lower()

    same_configuration = (
        not mismatches and not missing_match_fields
    )

    valid = (
        same_configuration
        and density_match
        and requested_density_match
        and base_complete
        and ai_complete
    )

    result["matched_configuration"] = (
        "true" if same_configuration else "false"
    )

    result["comparison_valid"] = (
        "true" if valid else "false"
    )

    if not same_configuration:
        result["comparison_reason"] = (
            "configuration_mismatch_or_missing_fields"
        )
    elif not requested_density_match:
        result["comparison_reason"] = (
            "requested_placement_density_missing_or_mismatched"
        )
    elif not density_match:
        result["comparison_reason"] = (
            "actual_placement_density_missing_or_mismatched"
        )
    elif not base_artifacts_complete or not ai_artifacts_complete:
        result["comparison_reason"] = "incomplete_artifacts"
    elif not base_success or not ai_success:
        result["comparison_reason"] = (
            "job_success_unverified_or_failed"
        )
    else:
        result["comparison_reason"] = "valid"

    # build_audit_row flattens target and metadata fields into each row;
    # there are no nested _targets/_meta objects in the audit records.
    metric_sources = {
        "baseline": [baseline],
        "ai": [ai],
    }

    for metric, aliases in METRIC_ALIASES.items():
        base_value = metric_value(
            metric_sources["baseline"], aliases
        )
        ai_value = metric_value(
            metric_sources["ai"], aliases
        )

        result[f"baseline_{metric}"] = base_value
        result[f"ai_{metric}"] = ai_value

        base_number = num(base_value)
        ai_number = num(ai_value)

        if valid and base_number is not None and ai_number is not None:
            difference = ai_number - base_number

            result[f"{metric}_difference_ai_minus_baseline"] = (
                difference
            )

            if base_number != 0:
                result[f"{metric}_change_percent"] = (
                    difference / abs(base_number) * 100.0
                )
            else:
                result[f"{metric}_change_percent"] = ""
        else:
            result[f"{metric}_difference_ai_minus_baseline"] = ""
            result[f"{metric}_change_percent"] = ""

    return result


def discover_comparison_pairs(
    audit_rows: list[dict],
) -> tuple[list[dict], list[dict]]:
    baselines = []
    ai_runs = []

    for row in audit_rows:
        if row.get("ai_mode") == "baseline":
            baselines.append(row)
        elif row.get("ai_mode") == "ai":
            ai_runs.append(row)

    pairs = []
    unmatched = []

    def config_key(row: dict) -> tuple:
        return tuple(
            canonical_match_value(
                field, row.get(field, "")
            )
            for field in MATCH_FIELDS
        )

    baseline_groups = {}

    for baseline in baselines:
        baseline_groups.setdefault(
            config_key(baseline), []
        ).append(baseline)

    used_ai_ids = set()

    for baseline in baselines:
        baseline_design = canonical_match_value(
            "design_id", baseline.get("design_id", "")
        )
        if not baseline_design:
            unmatched.append({
                "run_id": baseline["run_id"],
                "mode": "baseline",
                "reason": "missing_design_id_cannot_pair_safely",
            })
            continue

        candidates = [
            candidate
            for candidate in ai_runs
            if canonical_match_value(
                "design_id", candidate.get("design_id", "")
            )
            and config_key(candidate) == config_key(baseline)
            and candidate["run_id"] not in used_ai_ids
        ]

        if len(candidates) == 1:
            ai = candidates[0]
            used_ai_ids.add(ai["run_id"])

            comparison = compare_pair(baseline, ai)

            comparison["_baseline_run_id"] = baseline["run_id"]
            comparison["_ai_run_id"] = ai["run_id"]

            pairs.append(comparison)

        elif len(candidates) > 1:
            unmatched.append({
                "run_id": baseline["run_id"],
                "mode": "baseline",
                "reason": "multiple_matching_ai_runs",
            })

        else:
            unmatched.append({
                "run_id": baseline["run_id"],
                "mode": "baseline",
                "reason": "no_matching_ai_run",
            })

    for ai in ai_runs:
        if ai["run_id"] not in used_ai_ids:
            unmatched.append({
                "run_id": ai["run_id"],
                "mode": "ai",
                "reason": "no_unique_matching_baseline",
            })

    return pairs, unmatched


def write_csv(
    path: Path,
    output_rows: list[dict],
    initial_fields: list[str] | None = None,
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)

    fields = list(initial_fields or [])

    for row in output_rows:
        for key in row:
            if key not in fields:
                fields.append(key)

    if not fields:
        fields = ["run_id"]

    with path.open(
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


def write_summary(
    path: Path,
    audit_rows: list[dict],
    pairs: list[dict],
    unmatched: list[dict],
) -> dict:
    valid_pairs = [
        pair for pair in pairs
        if pair.get("comparison_valid") == "true"
    ]

    invalid_pairs = [
        pair for pair in pairs
        if pair.get("comparison_valid") != "true"
    ]

    summary = {
        "total_primary_runs": len(audit_rows),
        "baseline_runs": sum(
            row.get("ai_mode") == "baseline"
            for row in audit_rows
        ),
        "ai_runs": sum(
            row.get("ai_mode") == "ai"
            for row in audit_rows
        ),
        "paired_runs": len(pairs),
        "valid_comparisons": len(valid_pairs),
        "invalid_comparisons": len(invalid_pairs),
        "unmatched_runs": len(unmatched),
        "comparison_policy": (
            "Only comparisons with matching design and flow "
            "configuration, matching actual placement density, "
            "and complete feature/target artifacts are valid."
        ),
        "missing_measurements_policy": (
            "Missing values remain blank. No measurements "
            "or configurations are fabricated."
        ),
        "valid_comparisons_detail": valid_pairs,
        "invalid_comparisons_detail": invalid_pairs,
        "unmatched_runs_detail": unmatched,
    }

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(summary, indent=2, default=str),
        encoding="utf-8",
    )

    return summary


def write_markdown_report(
    path: Path,
    summary: dict,
    pairs: list[dict],
    unmatched: list[dict],
) -> None:
    lines = [
        "# FIR Baseline vs AI Comparison Report",
        "",
        "## Run summary",
        "",
        f"- Primary runs: {summary['total_primary_runs']}",
        f"- Baseline runs: {summary['baseline_runs']}",
        f"- AI runs: {summary['ai_runs']}",
        f"- Paired runs: {summary['paired_runs']}",
        f"- Valid comparisons: {summary['valid_comparisons']}",
        f"- Invalid comparisons: {summary['invalid_comparisons']}",
        f"- Unmatched runs: {summary['unmatched_runs']}",
        "",
        "## Comparison policy",
        "",
        summary["comparison_policy"],
        "",
        summary["missing_measurements_policy"],
        "",
        "A positive WNS/TNS difference means the AI value is "
        "numerically higher. For wirelength and congestion, "
        "a negative difference means the AI value is lower. "
        "Interpret each metric according to its definition.",
        "",
        "## Paired comparisons",
        "",
        "| Baseline run | AI run | Valid | Reason |",
        "|---|---|---|---|",
    ]

    for pair in pairs:
        lines.append(
            "| "
            + str(pair.get("_baseline_run_id", ""))
            + " | "
            + str(pair.get("_ai_run_id", ""))
            + " | "
            + str(pair.get("comparison_valid", ""))
            + " | "
            + str(pair.get("comparison_reason", ""))
            + " |"
        )

    lines.extend([
        "",
        "## Unmatched runs",
        "",
        "| Run ID | Mode | Reason |",
        "|---|---|---|",
    ])

    for item in unmatched:
        lines.append(
            f"| {item['run_id']} | {item['mode']} "
            f"| {item['reason']} |"
        )

    lines.extend([
        "",
        "## Important limitations",
        "",
        "- Only runs represented by downloaded artifacts are reported.",
        "- Missing runs are not synthesized.",
        "- Missing metric values remain blank.",
        "- Invalid comparisons do not receive improvement percentages.",
        "- AI and baseline results must use equivalent actual placement "
        "density and matching flow settings before claiming improvement.",
        "",
    ])

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines), encoding="utf-8")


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
    parser.add_argument(
        "--run-mode",
        choices=("sweep", "single"),
        default="sweep",
    )
    parser.add_argument("--single-taps", type=int, default=8)
    parser.add_argument("--single-data-width", type=int, default=8)
    parser.add_argument("--single-utilization", type=int, default=40)
    parser.add_argument("--single-clock-period", type=float, default=10.0)
    parser.add_argument("--clock-periods", default="5,7.5,10,12.5")

    args = parser.parse_args()

    if not args.artifacts.is_dir():
        parser.error(
            f"artifact directory does not exist: {args.artifacts}"
        )

    try:
        runs, skipped_comparison_runs = discover_runs(
            args.artifacts
        )
    except RuntimeError:
        return 2

    statuses, status_paths, skipped_statuses = (
        load_status_records(args.artifacts)
    )

    audit_rows = []

    for run_id, data in sorted(runs.items()):
        audit_rows.append(
            build_audit_row(
                run_id,
                data,
                statuses.get(run_id, {}),
                status_paths.get(run_id, ""),
            )
        )

    # Add status-only records.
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

        audit_rows.append(row)

    if not audit_rows:
        print(
            "ERROR: no primary run folders or status records found.",
            file=sys.stderr,
        )
        return 1

    # Write the original combined audit CSV.
    write_csv(
        args.output,
        audit_rows,
        CORE,
    )

    # Build baseline-versus-AI comparisons.
    pairs, unmatched = discover_comparison_pairs(
        audit_rows
    )

    comparison_output = (
        args.output.parent / "baseline_vs_ai_comparison.csv"
    )

    summary_output = (
        args.output.parent / "baseline_vs_ai_summary.json"
    )

    report_output = (
        args.output.parent / "baseline_vs_ai_report.md"
    )

    write_csv(
        comparison_output,
        pairs,
        [
            "baseline_run_id",
            "ai_run_id",
            "matched_configuration",
            "density_match",
            "comparison_valid",
            "comparison_reason",
        ],
    )

    summary = write_summary(
        summary_output,
        audit_rows,
        pairs,
        unmatched,
    )

    write_markdown_report(
        report_output,
        summary,
        pairs,
        unmatched,
    )

    complete = sum(
        row.get("configuration_status") == "artifacts_complete"
        for row in audit_rows
    )

    print(f"Primary run folders discovered: {len(runs)}")
    print(
        "Comparison run folders skipped: "
        f"{skipped_comparison_runs}"
    )
    print(f"Status records found: {len(statuses)}")
    print(
        "Comparison status JSON files skipped: "
        f"{skipped_statuses}"
    )
    print(f"Audit rows written: {len(audit_rows)}")
    print(f"Complete artifact sets: {complete}")
    print(f"Baseline runs: {summary['baseline_runs']}")
    print(f"AI runs: {summary['ai_runs']}")
    print(f"Paired runs: {summary['paired_runs']}")
    print(f"Valid comparisons: {summary['valid_comparisons']}")
    print(f"Invalid comparisons: {summary['invalid_comparisons']}")
    print(f"Unmatched runs: {summary['unmatched_runs']}")
    print(f"Configured sweep clock periods: {args.clock_periods}")
    print(f"Combined audit CSV: {args.output}")
    print(f"Comparison CSV: {comparison_output}")
    print(f"Summary JSON: {summary_output}")
    print(f"Markdown report: {report_output}")

    if args.run_mode == "sweep" and len(runs) != 576:
        print(
            "WARNING: expected 576 primary run folders, "
            f"but found {len(runs)}. Missing runs were not fabricated.",
            file=sys.stderr,
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
