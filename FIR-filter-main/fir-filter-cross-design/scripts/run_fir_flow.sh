
#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

echo "run_fir_flow.sh invoked (pid $$) by: $(tr '\0' ' ' < "/proc/$PPID/cmdline" 2>/dev/null || echo unknown)"

source config/sky130_example.env

: "${LIBERTY:?LIBERTY is not configured}"
: "${TECH_LEF:?TECH_LEF is not configured}"
: "${CELL_LEF:?CELL_LEF is not configured}"

export TAPS="${TAPS:-8}"
export DATA_WIDTH="${DATA_WIDTH:-8}"
export COEFF_WIDTH="${COEFF_WIDTH:-8}"
export ACC_WIDTH="${ACC_WIDTH:-$((DATA_WIDTH + COEFF_WIDTH + 8))}"
export UTIL="${UTIL:-40}"
export CLK_PERIOD="${CLK_PERIOD:-${CLK_PERIOD_NS:-10.0}}"
export ENABLE_REPAIR_TIMING="${ENABLE_REPAIR_TIMING:-0}"
export CORE_AREA_SCALE="${CORE_AREA_SCALE:-1.0}"
export FLOORPLAN_MODE="${FLOORPLAN_MODE:-utilization}"

export AI_MODE="${AI_MODE:-0}"
# Resolve advisor assets from explicit overrides first, then common repository layouts.
REPO_ROOT="$(cd "$PROJECT_DIR/../.." 2>/dev/null && pwd || true)"
export AI_ADVISOR_TCL="${AI_ADVISOR_TCL:-}"
export AI_ADVICE_DIR="${AI_ADVICE_DIR:-}"
if [[ -z "$AI_ADVISOR_TCL" ]]; then
    for candidate in ../ai_joint_advisor.tcl ../../ai_joint_advisor.tcl; do
        [[ -s "$candidate" ]] && { AI_ADVISOR_TCL="$candidate"; break; }
    done
fi
if [[ -z "$AI_ADVICE_DIR" ]]; then
    for candidate in ../tcl ../../tcl; do
        [[ -d "$candidate" ]] && { AI_ADVICE_DIR="$candidate"; break; }
    done
fi
export AI_ADVISOR_TCL AI_ADVICE_DIR
export AI_EXPERIMENT_MODE="${AI_EXPERIMENT_MODE:-density_optimization}"

export DIE_WIDTH="${DIE_WIDTH:-250}"
export DIE_HEIGHT="${DIE_HEIGHT:-250}"
export CORE_LL_X="${CORE_LL_X:-5}"
export CORE_LL_Y="${CORE_LL_Y:-5}"
export CORE_UR_X="${CORE_UR_X:-245}"
export CORE_UR_Y="${CORE_UR_Y:-245}"
export FIXED_PLACE_DENSITY="${FIXED_PLACE_DENSITY:-0.80}"

export ROUTE_MIN_LAYER="${ROUTE_MIN_LAYER:-met1}"
export ROUTE_MAX_LAYER="${ROUTE_MAX_LAYER:-met5}"
export GRT_ADJ="${GRT_ADJ:-0}"

# ------------------------------------------------------------
# 1. Validate configuration
# ------------------------------------------------------------

case "$FLOORPLAN_MODE" in
    utilization|fixed) ;;
    *) echo "ERROR: FLOORPLAN_MODE must be utilization or fixed."; exit 2 ;;
esac

case "$AI_EXPERIMENT_MODE" in
    flag_only|density_optimization) ;;
    *) echo "ERROR: AI_EXPERIMENT_MODE must be flag_only or density_optimization."; exit 2 ;;
esac

[[ "$AI_MODE" == 0 || "$AI_MODE" == 1 ]] || {
    echo "ERROR: AI_MODE must be 0 or 1."
    exit 2
}

if [[ "$AI_MODE" == 1 ]]; then
    [[ "$FLOORPLAN_MODE" == utilization ]] || {
        echo "ERROR: AI_MODE=1 supports utilization mode only."
        exit 2
    }

    awk -v s="$CORE_AREA_SCALE" \
        'BEGIN { exit !(s ~ /^[0-9]+([.][0-9]+)?$/ && s == 1.0) }' || {
        echo "ERROR: AI_MODE=1 requires CORE_AREA_SCALE=1.0."
        exit 2
    }

    [[ -s "$AI_ADVISOR_TCL" ]] || {
        echo "ERROR: AI advisor Tcl not found: $AI_ADVISOR_TCL"
        exit 2
    }

    if [[ -n "${AI_ADVICE_TCL:-}" ]]; then
        [[ -s "$AI_ADVICE_TCL" ]] || {
            echo "ERROR: AI advice Tcl not found: $AI_ADVICE_TCL"
            exit 2
        }
    fi
fi

if ! [[ "$TAPS" =~ ^[0-9]+$ ]] || (( TAPS < 4 || TAPS > 32 || TAPS % 4 != 0 )); then
    echo "ERROR: TAPS must be a multiple of 4 between 4 and 32."
    exit 2
fi

case "$DATA_WIDTH" in
    8|16|24|32|40|48) ;;
    *) echo "ERROR: DATA_WIDTH must be 8, 16, 24, 32, 40, or 48."; exit 2 ;;
esac

[[ "$COEFF_WIDTH" == 8 ]] || {
    echo "ERROR: COEFF_WIDTH must be 8."
    exit 2
}

if [[ "$FLOORPLAN_MODE" == utilization ]]; then
    case "$UTIL" in
        20|30|40|50|60|70|80) ;;
        *) echo "ERROR: UTIL must be 20, 30, 40, 50, 60, 70, or 80."; exit 2 ;;
    esac
else
    export UTIL=""
fi

[[ "$ACC_WIDTH" =~ ^[0-9]+$ ]] || {
    echo "ERROR: ACC_WIDTH must be an integer."
    exit 2
}

(( ACC_WIDTH == DATA_WIDTH + COEFF_WIDTH + 8 )) || {
    echo "ERROR: ACC_WIDTH must equal DATA_WIDTH + COEFF_WIDTH + 8."
    exit 2
}

[[ "$ENABLE_REPAIR_TIMING" == 0 || "$ENABLE_REPAIR_TIMING" == 1 ]] || {
    echo "ERROR: ENABLE_REPAIR_TIMING must be 0 or 1."
    exit 2
}

case "$CLK_PERIOD" in
    5|5.0|7.5|10|10.0|12.5) ;;
    *) echo "ERROR: CLK_PERIOD must be 5, 7.5, 10, or 12.5 ns."; exit 2 ;;
esac

case "$ROUTE_MIN_LAYER" in
    met1|met2) ;;
    *) echo "ERROR: ROUTE_MIN_LAYER must be met1 or met2."; exit 2 ;;
esac

case "$ROUTE_MAX_LAYER" in
    met3|met4|met5) ;;
    *) echo "ERROR: ROUTE_MAX_LAYER must be met3, met4, or met5."; exit 2 ;;
esac

awk -v a="$GRT_ADJ" \
    'BEGIN { exit !(a ~ /^[0-9]+([.][0-9]+)?$/ && a >= 0 && a < 1) }' || {
    echo "ERROR: GRT_ADJ must satisfy 0 <= GRT_ADJ < 1."
    exit 2
}

# ------------------------------------------------------------
# 2. Configure floorplan and requested placement density
# ------------------------------------------------------------

case "$FLOORPLAN_MODE" in
    utilization)
        echo "NOTE: DIE_*/CORE_* settings are ignored in utilization mode."

        awk -v s="$CORE_AREA_SCALE" \
            'BEGIN { exit !(s >= 0.60 && s <= 1.00) }' || {
            echo "ERROR: CORE_AREA_SCALE must be between 0.60 and 1.00."
            exit 2
        }

        export FLOORPLAN_UTIL
        FLOORPLAN_UTIL="$(awk -v u="$UTIL" -v s="$CORE_AREA_SCALE" \
            'BEGIN { printf "%.4f", u / s }')"

        awk -v u="$FLOORPLAN_UTIL" \
            'BEGIN { exit !(u > 0 && u <= 80) }' || {
            echo "ERROR: Effective floorplan utilization must be > 0 and <= 80%."
            exit 2
        }

        if [[ -z "${PLACE_DENSITY:-}" ]]; then
            PLACE_DENSITY="$(awk -v u="$FLOORPLAN_UTIL" \
                'BEGIN { printf "%.4f", u / 100.0 }')"
        else
            awk -v d="$PLACE_DENSITY" \
                'BEGIN { exit !(d ~ /^[0-9]+([.][0-9]+)?$/ && d > 0 && d <= 1) }' || {
                echo "ERROR: PLACE_DENSITY must be > 0 and <= 1."
                exit 2
            }
        fi
        export PLACE_DENSITY

        export CORE_AREA_UM2=""
        export CORE_WIDTH_UM=""
        export CORE_HEIGHT_UM=""
        export FIXED_CORE_UTILIZATION=""
        ;;

    fixed)
        echo "NOTE: UTIL and CORE_AREA_SCALE are ignored in fixed mode."

        for var in DIE_WIDTH DIE_HEIGHT CORE_LL_X CORE_LL_Y CORE_UR_X CORE_UR_Y FIXED_PLACE_DENSITY; do
            value="${!var}"
            awk -v v="$value" \
                'BEGIN { exit !(v ~ /^[0-9]+([.][0-9]+)?$/ && v > 0) }' || {
                echo "ERROR: $var must be a positive numeric value."
                exit 2
            }
        done

        awk \
            -v dw="$DIE_WIDTH" -v dh="$DIE_HEIGHT" \
            -v llx="$CORE_LL_X" -v lly="$CORE_LL_Y" \
            -v urx="$CORE_UR_X" -v ury="$CORE_UR_Y" \
            'BEGIN { exit !(llx < urx && lly < ury && llx >= 0 && lly >= 0 && urx <= dw && ury <= dh) }' || {
            echo "ERROR: Core coordinates must define a positive area inside the die."
            exit 2
        }

        export CORE_WIDTH_UM CORE_HEIGHT_UM CORE_AREA_UM2

        CORE_WIDTH_UM="$(awk -v x1="$CORE_LL_X" -v x2="$CORE_UR_X" \
            'BEGIN { printf "%.4f", x2-x1 }')"
        CORE_HEIGHT_UM="$(awk -v y1="$CORE_LL_Y" -v y2="$CORE_UR_Y" \
            'BEGIN { printf "%.4f", y2-y1 }')"
        CORE_AREA_UM2="$(awk -v w="$CORE_WIDTH_UM" -v h="$CORE_HEIGHT_UM" \
            'BEGIN { printf "%.4f", w*h }')"

        PLACE_DENSITY="${PLACE_DENSITY:-$FIXED_PLACE_DENSITY}"

        awk -v d="$PLACE_DENSITY" \
            'BEGIN { exit !(d > 0 && d <= 1) }' || {
            echo "ERROR: PLACE_DENSITY must be > 0 and <= 1."
            exit 2
        }
        export PLACE_DENSITY

        export FIXED_CORE_UTILIZATION=""
        export FLOORPLAN_UTIL=""
        ;;
esac

# Preserve the original requested value separately.
export PLACE_DENSITY_REQUESTED="$PLACE_DENSITY"

# ------------------------------------------------------------
# 3. Resolve advice file and create unique run identity
# ------------------------------------------------------------

export CLK_PERIOD_NS="$CLK_PERIOD"

CLK_TAG="$(awk -v c="$CLK_PERIOD" 'BEGIN { printf "%g", c + 0 }')"
CORE_AREA_TAG="$(awk -v s="$CORE_AREA_SCALE" 'BEGIN { printf "%g", s + 0 }')"

if [[ "$FLOORPLAN_MODE" == fixed ]]; then
    DIE_TAG="$(awk -v w="$DIE_WIDTH" -v h="$DIE_HEIGHT" \
        'BEGIN { printf "%gx%g", w, h }')"
    CORE_TAG="$(awk -v x1="$CORE_LL_X" -v y1="$CORE_LL_Y" \
        -v x2="$CORE_UR_X" -v y2="$CORE_UR_Y" \
        'BEGIN { printf "%gx%g", x2-x1, y2-y1 }')"

    RUN_TAG_BASE="fir_t${TAPS}_dw${DATA_WIDTH}_cw${COEFF_WIDTH}_aw${ACC_WIDTH}_fixed_die${DIE_TAG}_core${CORE_TAG}_pd${PLACE_DENSITY}_clk${CLK_TAG}"
else
    RUN_TAG_BASE="fir_t${TAPS}_dw${DATA_WIDTH}_cw${COEFF_WIDTH}_aw${ACC_WIDTH}_u${UTIL}_ca${CORE_AREA_TAG}_clk${CLK_TAG}"
fi

ROUTE_TAG=""

if [[ "$ROUTE_MIN_LAYER" != met1 || "$ROUTE_MAX_LAYER" != met5 ]]; then
    ROUTE_TAG="${ROUTE_TAG}_rl${ROUTE_MIN_LAYER#met}-${ROUTE_MAX_LAYER#met}"
fi

if awk -v a="$GRT_ADJ" 'BEGIN { exit !(a > 0) }'; then
    ADJ_TAG="$(awk -v a="$GRT_ADJ" 'BEGIN { printf "%g", a + 0 }')"
    ROUTE_TAG="${ROUTE_TAG}_adj${ADJ_TAG}"
fi

RUN_TAG_BASE="${RUN_TAG_BASE}${ROUTE_TAG}"

if [[ "$ENABLE_REPAIR_TIMING" == 0 ]]; then
    RUN_TAG_BASE="${RUN_TAG_BASE}_tr0"
fi

# Critical: baseline and AI runs must never share a run directory.
if [[ "$AI_MODE" == 1 ]]; then
    export RUN_TAG="${RUN_TAG_BASE}_ai"
else
    export RUN_TAG="${RUN_TAG_BASE}_baseline"
fi

[[ -z "${RUN_TAG_OVERRIDE:-}" ]] || {
    echo "ERROR: RUN_TAG_OVERRIDE is not supported."
    exit 2
}

export DESIGN_ID="fir_filter_t${TAPS}_dw${DATA_WIDTH}"

if [[ "$AI_MODE" == 1 && -z "${AI_ADVICE_TCL:-}" ]]; then
    ADVICE_UTIL_TAG="$(awk -v v="$UTIL" 'BEGIN { printf "%g", v + 0 }')"
    ADVICE_CLOCK_TAG="$(awk -v v="$CLK_PERIOD" 'BEGIN { printf "%g", v + 0 }')"
    ADVICE_DERATE_TAG="$(awk -v v="$GRT_ADJ" 'BEGIN { printf "%g", v + 0 }')"

    ADVICE_UTIL_TAG="${ADVICE_UTIL_TAG//./p}"
    ADVICE_CLOCK_TAG="${ADVICE_CLOCK_TAG//./p}"
    ADVICE_DERATE_TAG="${ADVICE_DERATE_TAG//./p}"

    EXPECTED_ADVICE_FILE="$AI_ADVICE_DIR/advice_${DESIGN_ID}_u${ADVICE_UTIL_TAG}_c${ADVICE_CLOCK_TAG}_d${ADVICE_DERATE_TAG}.tcl"

    [[ -s "$EXPECTED_ADVICE_FILE" ]] || {
        echo "ERROR: Matching advice file not found: $EXPECTED_ADVICE_FILE"
        exit 2
    }

    export AI_ADVICE_TCL="$EXPECTED_ADVICE_FILE"
fi

export RUN_DIR="fir_project/runs/${RUN_TAG}"

SYNTH_TAG="t${TAPS}_dw${DATA_WIDTH}_cw${COEFF_WIDTH}_aw${ACC_WIDTH}"

export NETLIST="fir_project/synth/fir_filter_${SYNTH_TAG}.v"
export NETLIST_JSON="fir_project/synth/fir_filter_${SYNTH_TAG}.json"
export SYNTH_METADATA="fir_project/synth/fir_filter_${SYNTH_TAG}_metadata.json"
export SDC="fir_project/synth/fir_filter_${RUN_TAG}.sdc"

# ------------------------------------------------------------
# 4. Print configuration
# ------------------------------------------------------------

printf '%s\n' \
    "TAPS=$TAPS" \
    "DATA_WIDTH=$DATA_WIDTH" \
    "COEFF_WIDTH=$COEFF_WIDTH" \
    "ACC_WIDTH=$ACC_WIDTH" \
    "FLOORPLAN_MODE=$FLOORPLAN_MODE" \
    "REQUESTED_UTIL=${UTIL:-not_applicable}" \
    "CORE_AREA_SCALE=$([[ "$FLOORPLAN_MODE" == utilization ]] && echo "$CORE_AREA_SCALE" || echo not_applicable)" \
    "FLOORPLAN_UTIL=${FLOORPLAN_UTIL:-not_applicable}" \
    "PLACE_DENSITY_REQUESTED=$PLACE_DENSITY_REQUESTED" \
    "CLK_PERIOD=$CLK_PERIOD ns" \
    "ENABLE_REPAIR_TIMING=$ENABLE_REPAIR_TIMING" \
    "ROUTE_LAYERS=${ROUTE_MIN_LAYER}-${ROUTE_MAX_LAYER}" \
    "GRT_ADJ=$GRT_ADJ" \
    "AI_MODE=$AI_MODE" \
    "RUN_TAG=$RUN_TAG"

# ------------------------------------------------------------
# 5. Check required files and tools
# ------------------------------------------------------------

required_files=(
    "$LIBERTY"
    "$TECH_LEF"
    "$CELL_LEF"
    rtl/fir_filter.v
    scripts/synth_fir.ys
    scripts/flow_fir.tcl
    scripts/extract_fir_features.py
    constraints/fir_filter.sdc.in
)

for file in "${required_files[@]}"; do
    [[ -s "$file" ]] || {
        echo "ERROR: Required file missing/empty: $file"
        exit 2
    }
done

for tool in yosys openroad python3 awk; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "ERROR: Tool not found: $tool"
        exit 2
    }
done

mkdir -p fir_project/synth

if [[ -e "$RUN_DIR" ]]; then
    echo "ERROR: Run directory already exists: $RUN_DIR"
    echo "Use a new configuration or archive the previous run."
    exit 2
fi

mkdir -p "$RUN_DIR"
rm -f "$SDC"

# ------------------------------------------------------------
# 6. Generate Yosys script
# ------------------------------------------------------------

python3 - <<'PY'
import os
import re
from pathlib import Path

source = Path("scripts/synth_fir.ys").read_text(encoding="utf-8")

replacements = {
    "__DATA_WIDTH__": os.environ["DATA_WIDTH"],
    "__COEFF_WIDTH__": os.environ["COEFF_WIDTH"],
    "__TAPS__": os.environ["TAPS"],
    "__ACC_WIDTH__": os.environ["ACC_WIDTH"],
    "__LIB_FILE__": os.environ["LIBERTY"],
    "__NETLIST_JSON__": os.environ["NETLIST_JSON"],
    "__NETLIST_VERILOG__": os.environ["NETLIST"],
}

for token, value in replacements.items():
    source = source.replace(token, value)

remaining = sorted(set(re.findall(r"__[A-Z0-9_]+__", source)))
if remaining:
    raise SystemExit("Unresolved Yosys placeholders: " + ", ".join(remaining))

Path("fir_project/synth/synth_fir.generated.ys").write_text(
    source, encoding="utf-8"
)
PY

# ------------------------------------------------------------
# 7. Synthesis cache validation
# ------------------------------------------------------------

REUSE_NETLIST=0

if [[ -s "$NETLIST" && -s "$NETLIST_JSON" && -s "$SYNTH_METADATA" ]]; then
    if python3 - "$SYNTH_METADATA" "$LIBERTY" "$DESIGN_ID" <<'PY'
import json
import sys
from pathlib import Path

try:
    metadata = json.loads(Path(sys.argv[1]).read_text())
    valid = (
        metadata.get("design_id") == sys.argv[3]
        and metadata.get("liberty") == str(Path(sys.argv[2]).resolve())
    )
except (OSError, ValueError):
    valid = False

sys.exit(0 if valid else 1)
PY
    then
        REUSE_NETLIST=1
    fi
fi

if [[ "$REUSE_NETLIST" -eq 1 ]]; then
    echo "Reusing validated synthesized netlist."
else
    echo "Netlist missing or synthesis metadata mismatch. Running Yosys."

    rm -f "$NETLIST" "$NETLIST_JSON" "$SYNTH_METADATA"

    yosys -l "$RUN_DIR/synthesis.log" \
        -s fir_project/synth/synth_fir.generated.ys

    [[ -s "$NETLIST" && -s "$NETLIST_JSON" ]] || {
        echo "ERROR: Synthesis outputs missing."
        exit 3
    }

    python3 - "$SYNTH_METADATA" "$LIBERTY" "$DESIGN_ID" <<'PY'
import json
import sys
from pathlib import Path

metadata = {
    "design_id": sys.argv[3],
    "liberty": str(Path(sys.argv[2]).resolve()),
}

Path(sys.argv[1]).write_text(
    json.dumps(metadata, indent=2) + "\n",
    encoding="utf-8",
)
PY
fi

for file in "$NETLIST" "$NETLIST_JSON"; do
    [[ -s "$file" ]] || {
        echo "ERROR: Synthesis output missing: $file"
        exit 3
    }
done

python3 - "$NETLIST_JSON" <<'PY'
import json
import sys
from pathlib import Path

module = json.loads(Path(sys.argv[1]).read_text()).get(
    "modules", {}
).get("fir_filter")

if not module or not module.get("cells") or not module.get("ports"):
    raise SystemExit("Synthesized JSON lacks fir_filter cells or ports.")

print(
    f"Yosys JSON valid: {len(module['cells'])} cells; "
    f"{len(module['ports'])} ports"
)
PY

# ------------------------------------------------------------
# 7b. Extract predictors BEFORE OpenROAD placement starts
# ------------------------------------------------------------

PREPLACEMENT_ARGS=(
    --netlist-json "$NETLIST_JSON"
    --run-dir "$RUN_DIR"
    --design-id "$DESIGN_ID"
    --run-id "$RUN_TAG"
    --taps "$TAPS"
    --data-width "$DATA_WIDTH"
    --coeff-width "$COEFF_WIDTH"
    --acc-width "$ACC_WIDTH"
    --clock-period "$CLK_PERIOD"
    --utilization "${UTIL:-40}"
)
python3 scripts/extract_fir_features.py "${PREPLACEMENT_ARGS[@]}" || {
    echo "ERROR: Pre-placement feature extraction failed; refusing to run physical design."
    exit 4
}

# ------------------------------------------------------------
# 8. Generate run-specific SDC
# ------------------------------------------------------------

sed "s|__CLK_PERIOD__|${CLK_PERIOD}|g" \
    constraints/fir_filter.sdc.in > "$SDC"

if grep -q '__CLK_PERIOD__' "$SDC"; then
    echo "ERROR: Unresolved SDC clock placeholder."
    exit 3
fi

grep -E 'create_clock.*-period' "$SDC" || true

# ------------------------------------------------------------
# 9. Write initial configuration metadata
# ------------------------------------------------------------

python3 - "$RUN_DIR/configuration.json" <<'PY'
import json
import os
import sys
from pathlib import Path

period = float(os.environ["CLK_PERIOD"])
repair = os.environ["ENABLE_REPAIR_TIMING"] == "1"
mode = os.environ["FLOORPLAN_MODE"]
ai_mode = os.environ.get("AI_MODE", "0") == "1"

def optional_float(name):
    value = os.environ.get(name, "")
    return float(value) if value else None

data = {
    "design_id": os.environ["DESIGN_ID"],
    "run_id": os.environ["RUN_TAG"],
    "top": "fir_filter",

    "taps": int(os.environ["TAPS"]),
    "data_width": int(os.environ["DATA_WIDTH"]),
    "coeff_width": int(os.environ["COEFF_WIDTH"]),
    "acc_width": int(os.environ["ACC_WIDTH"]),

    "floorplan_mode": mode,

    "requested_utilization_percent": (
        optional_float("UTIL") if mode == "utilization" else None
    ),
    "floorplan_utilization_percent": optional_float("FLOORPLAN_UTIL"),
    "effective_floorplan_utilization_percent": optional_float("FLOORPLAN_UTIL"),
    "core_area_scale": (
        optional_float("CORE_AREA_SCALE") if mode == "utilization" else None
    ),

    # Requested density is not necessarily the density used by OpenROAD.
    "place_density": float(os.environ["PLACE_DENSITY_REQUESTED"]),
    "place_density_target": float(os.environ["PLACE_DENSITY_REQUESTED"]),
    "place_density_requested": float(os.environ["PLACE_DENSITY_REQUESTED"]),
    "place_density_used": None,
    "ai_recommended_place_density": None,
    "ai_density_changed": None,
    "ai_timing_driven_enabled": None,
    "ai_routability_driven_enabled": None,
    "ai_effective_control_change": None,

    "fixed_place_density": (
        float(os.environ["FIXED_PLACE_DENSITY"]) if mode == "fixed" else None
    ),

    "die_width_um": (
        float(os.environ["DIE_WIDTH"]) if mode == "fixed" else None
    ),
    "die_height_um": (
        float(os.environ["DIE_HEIGHT"]) if mode == "fixed" else None
    ),

    "core_ll_x_um": (
        float(os.environ["CORE_LL_X"]) if mode == "fixed" else None
    ),
    "core_ll_y_um": (
        float(os.environ["CORE_LL_Y"]) if mode == "fixed" else None
    ),
    "core_ur_x_um": (
        float(os.environ["CORE_UR_X"]) if mode == "fixed" else None
    ),
    "core_ur_y_um": (
        float(os.environ["CORE_UR_Y"]) if mode == "fixed" else None
    ),

    "core_width_um": optional_float("CORE_WIDTH_UM"),
    "core_height_um": optional_float("CORE_HEIGHT_UM"),
    "core_area_um2": optional_float("CORE_AREA_UM2"),

    "clock_period": period,
    "clock_period_ns": period,
    "frequency_mhz": 1000.0 / period,

    "enable_repair_timing": repair,
    "repair_timing_mode": "enabled" if repair else "disabled_diagnostic",

    "route_min_layer": os.environ["ROUTE_MIN_LAYER"],
    "route_max_layer": os.environ["ROUTE_MAX_LAYER"],
    "grt_layer_adjustment": float(os.environ["GRT_ADJ"]),

    "ai_mode": int(ai_mode),
    "ai_experiment_mode": os.environ.get("AI_EXPERIMENT_MODE", "density_optimization"),
    "ai_requested": ai_mode,
    "ai_advice_match": ({
        "design_id": os.environ["DESIGN_ID"],
        "requested_utilization_percent": optional_float("UTIL"),
        "clock_period_ns": period,
        "grt_adjustment_derate": float(os.environ["GRT_ADJ"]),
    } if ai_mode else None),

    "ai_advisor_tcl": (
        os.environ.get("AI_ADVISOR_TCL", "") if ai_mode else None
    ),
    "ai_advice_dir": (
        os.environ.get("AI_ADVICE_DIR", "") if ai_mode else None
    ),
    "ai_advice_tcl": (
        os.environ.get("AI_ADVICE_TCL", "") if ai_mode else None
    ),

    # Filled after OpenROAD from its diagnostic log.
    "ai_advice_found": None,
    "ai_advice_applied": None,
    "ai_placement_status": "not_started",
    "ai_rejection_reason": None,
    "ai_applied": None,

    "netlist_verilog": os.environ["NETLIST"],
    "netlist_json": os.environ["NETLIST_JSON"],
    "sdc_file": os.environ["SDC"],
}

Path(sys.argv[1]).write_text(
    json.dumps(data, indent=2) + "\n",
    encoding="utf-8",
)
PY

# ------------------------------------------------------------
# 10. Export variables for OpenROAD
# ------------------------------------------------------------

export NETLIST NETLIST_JSON SDC RUN_DIR UTIL FLOORPLAN_UTIL
export PLACE_DENSITY PLACE_DENSITY_REQUESTED
export CORE_AREA_SCALE ENABLE_REPAIR_TIMING
export FLOORPLAN_MODE DIE_WIDTH DIE_HEIGHT
export CORE_LL_X CORE_LL_Y CORE_UR_X CORE_UR_Y
export CORE_AREA_UM2 CORE_WIDTH_UM CORE_HEIGHT_UM
export FIXED_PLACE_DENSITY
export ROUTE_MIN_LAYER ROUTE_MAX_LAYER GRT_ADJ
export AI_MODE AI_ADVISOR_TCL AI_ADVICE_DIR AI_ADVICE_TCL

# ------------------------------------------------------------
# 11. Run OpenROAD
# ------------------------------------------------------------

OPENROAD_STATUS=0

if openroad -exit scripts/flow_fir.tcl 2>&1 | tee "$RUN_DIR/openroad_log.txt"; then
    echo "OpenROAD process returned success."
else
    OPENROAD_STATUS=$?
    echo "WARNING: OpenROAD returned exit code $OPENROAD_STATUS; attempting partial extraction."
fi

FINAL_DEF_PRESENT=0
FINAL_ODB_PRESENT=0
PRE_DRT_DEF_PRESENT=0
PRE_DRT_ODB_PRESENT=0

[[ -s "$RUN_DIR/final.def" ]] && FINAL_DEF_PRESENT=1
[[ -s "$RUN_DIR/final.odb" ]] && FINAL_ODB_PRESENT=1
[[ -s "$RUN_DIR/pre_drt.def" ]] && PRE_DRT_DEF_PRESENT=1
[[ -s "$RUN_DIR/pre_drt.odb" ]] && PRE_DRT_ODB_PRESENT=1

printf 'final.def=%s final.odb=%s pre_drt.def=%s pre_drt.odb=%s\n' \
    "$FINAL_DEF_PRESENT" "$FINAL_ODB_PRESENT" \
    "$PRE_DRT_DEF_PRESENT" "$PRE_DRT_ODB_PRESENT"

# ------------------------------------------------------------
# 11a. Read actual density and AI diagnostics from OpenROAD log
# ------------------------------------------------------------

python3 - "$RUN_DIR/configuration.json" "$RUN_DIR/openroad_log.txt" <<'PY'
import json
import re
import sys
from pathlib import Path

config_path = Path(sys.argv[1])
log_path = Path(sys.argv[2])

config = json.loads(config_path.read_text(encoding="utf-8"))
log = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""

def last_float(pattern):
    matches = re.findall(pattern, log, flags=re.IGNORECASE | re.MULTILINE)
    if not matches:
        return None
    try:
        return float(matches[-1])
    except (TypeError, ValueError):
        return None

def last_bool(pattern):
    matches = re.findall(pattern, log, flags=re.IGNORECASE | re.MULTILINE)
    if not matches:
        return None
    value = matches[-1].strip().lower()
    if value in ("1", "true", "yes", "applied"):
        return True
    if value in ("0", "false", "no", "not_applied"):
        return False
    return None

# This exact diagnostic is emitted by the current flow_fir.tcl.
actual_density = last_float(
    r"^\s*PLACEMENT_DENSITY_USED\s*[:=]\s*([0-9]*\.?[0-9]+)\s*$"
)

ai_applied = last_bool(
    r"^\s*AI_APPLIED\s*[:=]\s*(true|false|1|0|yes|no|applied|not_applied)\s*$"
)

config["place_density_used"] = actual_density
config["effective_place_density"] = actual_density

if config.get("ai_mode") == 1:
    config["ai_applied"] = ai_applied
    config["ai_advice_applied"] = ai_applied

    if ai_applied is True:
        config["ai_placement_status"] = "applied"
    elif ai_applied is False:
        config["ai_placement_status"] = "not_applied"
    else:
        config["ai_placement_status"] = "unknown"
else:
    config["ai_applied"] = False
    config["ai_advice_applied"] = False
    config["ai_placement_status"] = "baseline"

config["openroad_log"] = str(log_path)

config_path.write_text(
    json.dumps(config, indent=2) + "\n",
    encoding="utf-8",
)

print("Configuration diagnostics updated.")
print("Requested placement density:", config.get("place_density_requested"))
print("Actual placement density:", actual_density)
print("AI placement status:", config.get("ai_placement_status"))
PY

# ------------------------------------------------------------
# 11b. Optional GRT capacity sweep
# ------------------------------------------------------------

if [[ "${RUN_GRT_SWEEP:-0}" == "1" ]]; then
    if [[ -s "$RUN_DIR/pre_grt.odb" ]]; then
        # shellcheck disable=SC2086
        bash scripts/run_grt_sweep.sh "$RUN_DIR" ${GRT_SWEEP_VALUES:-} \
            || echo "WARNING: GRT sweep failed; continuing with main-run results."
    else
        echo "WARNING: pre_grt.odb missing; GRT sweep skipped."
    fi
fi

# ------------------------------------------------------------
# 12. Extract pre-placement features and physical targets
# ------------------------------------------------------------

EXTRACT_ARGS=(
    --netlist-json "$NETLIST_JSON"
    --run-dir "$RUN_DIR"
    --outdir "$RUN_DIR"
    --top fir_filter
    --design-id "$DESIGN_ID"
    --run-id "$RUN_TAG"
    --taps "$TAPS"
    --data-width "$DATA_WIDTH"
    --coeff-width "$COEFF_WIDTH"
    --acc-width "$ACC_WIDTH"
    --floorplan-mode "$FLOORPLAN_MODE"
    --place-density "$PLACE_DENSITY_REQUESTED"
    --clock-period "$CLK_PERIOD"
)

if [[ "$FLOORPLAN_MODE" == utilization ]]; then
    EXTRACT_ARGS+=(--utilization "$UTIL")
fi

EXTRACTION_STATUS=0

if python3 scripts/extract_fir_features.py "${EXTRACT_ARGS[@]}"; then
    echo "Feature extraction completed."
else
    EXTRACTION_STATUS=$?
    echo "ERROR: Feature extraction failed with exit code $EXTRACTION_STATUS."
fi

# ------------------------------------------------------------
# 13. Validate outputs and preserve failure information
# ------------------------------------------------------------

required_outputs=(
    configuration.json
    preplacement_features.csv
    preplacement_features.json
    physical_targets.csv
    physical_targets.json
    features.csv
    features.json
    fir_features.csv
    extraction_status.json
    run_report.md
)

MISSING_OUTPUTS=0

for name in "${required_outputs[@]}"; do
    if [[ -s "$RUN_DIR/$name" ]]; then
        echo "FOUND: $RUN_DIR/$name"
    else
        echo "MISSING/EMPTY: $RUN_DIR/$name"
        MISSING_OUTPUTS=$((MISSING_OUTPUTS + 1))
    fi
done

if (( MISSING_OUTPUTS > 0 )); then
    echo "ERROR: $MISSING_OUTPUTS extraction output(s) missing."
    exit 5
fi

if (( EXTRACTION_STATUS != 0 )); then
    echo "ERROR: Feature extraction failed."
    exit 5
fi

if (( OPENROAD_STATUS != 0 )); then
    echo "ERROR: OpenROAD failed ($OPENROAD_STATUS); partial outputs preserved."
    exit 4
fi

if (( FINAL_DEF_PRESENT != 1 || FINAL_ODB_PRESENT != 1 )); then
    echo "ERROR: OpenROAD succeeded but final DEF/ODB are incomplete."
    exit 4
fi

echo "FIR flow completed successfully: $RUN_TAG"
