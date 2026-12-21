
# FIR physical-design flow for OpenROAD / Sky130HD.
#
# Supports:
#   FLOORPLAN_MODE=utilization
#   FLOORPLAN_MODE=fixed
#
# Global-routing controls:
#   ROUTE_MIN_LAYER / ROUTE_MAX_LAYER
#   GRT_ADJ
#
# Dataset policy:
#   Synthesized-netlist features = predictors
#   Placement/routing measurements = physical targets
#   Floorplan and AI settings = recorded conditions
#
# Diagnostic contract with run_fir_flow.sh:
#   REQUESTED_PLACE_DENSITY: <number>
#   PLACEMENT_COMMAND_DENSITY: <number>
#   PLACEMENT_DENSITY_USED: <number>
#   AI_APPLIED: true|false
#   AI_ADVICE_FOUND: true|false|unknown
#   AI_ADVICE_APPLIED: true|false
#   AI_PLACEMENT_STATUS: BASELINE|AI_APPLIED|AI_NOOP

# ------------------------------------------------------------
# 0. Helpers
# ------------------------------------------------------------

proc fir_env {name default} {
    if {[info exists ::env($name)] && $::env($name) ne ""} {
        return $::env($name)
    }
    return $default
}

proc fir_csv_escape {value} {
    set value [string map [list "\r" " " "\n" " "] $value]
    set value [string map [list "\"" "\"\""] $value]
    return "\"$value\""
}

proc fir_status {status stage} {
    set fd [open $::fir_status_csv a]
    puts $fd "[fir_csv_escape $::fir_run_id],[fir_csv_escape $status],[fir_csv_escape $stage],[clock seconds]"
    close $fd
}

proc fir_log {message} {
    puts $message
    set fd [open $::fir_diagnostics a]
    puts $fd $message
    close $fd
}

proc fir_step {stage command_list} {
    set ::fir_current_stage $stage
    fir_log "STAGE: $stage"
    fir_status "IN_PROGRESS" $::fir_last_completed_stage

    if {[catch {uplevel #0 $command_list} result options]} {
        fir_log "ERROR in stage '$stage': $result"
        fir_status "FAILED" $::fir_last_completed_stage
        return -options $options $result
    }

    set ::fir_last_completed_stage $stage
    fir_status "IN_PROGRESS" $::fir_last_completed_stage
    fir_log "STAGE_COMPLETED: $stage"
    return $result
}

proc fir_netlist_area_um2 {} {
    set block [ord::get_db_block]
    set dbu [$block getDbUnitsPerMicron]
    set area 0.0

    foreach inst [$block getInsts] {
        set master [$inst getMaster]
        set area [expr {
            $area +
            double([$master getWidth]) *
            double([$master getHeight])
        }]
    }

    return [expr {
        $area / (double($dbu) * double($dbu))
    }]
}

proc fir_core_area_um2 {} {
    set block [ord::get_db_block]
    set dbu [$block getDbUnitsPerMicron]
    set core [$block getCoreArea]

    return [expr {
        double([$core dx]) *
        double([$core dy]) /
        (double($dbu) * double($dbu))
    }]
}

# ------------------------------------------------------------
# 1. Validate required environment variables
# ------------------------------------------------------------

foreach var {
    TECH_LEF CELL_LEF LIBERTY NETLIST SDC RUN_DIR
    PLACE_DENSITY FLOORPLAN_MODE
} {
    if {![info exists ::env($var)] || $::env($var) eq ""} {
        puts stderr "ERROR: required environment variable $var is not set"
        exit 1
    }
}

set floorplan_mode $::env(FLOORPLAN_MODE)

if {$floorplan_mode ni {utilization fixed}} {
    puts stderr "ERROR: FLOORPLAN_MODE must be utilization or fixed"
    exit 1
}

if {![string is double -strict $::env(PLACE_DENSITY)] ||
    $::env(PLACE_DENSITY) <= 0 ||
    $::env(PLACE_DENSITY) > 1} {
    puts stderr "ERROR: PLACE_DENSITY must be > 0 and <= 1"
    exit 1
}

if {$floorplan_mode eq "utilization"} {
    foreach var {UTIL FLOORPLAN_UTIL CORE_AREA_SCALE} {
        if {![info exists ::env($var)] ||
            $::env($var) eq "" ||
            ![string is double -strict $::env($var)]} {
            puts stderr "ERROR: $var must be numeric in utilization mode"
            exit 1
        }
    }

    if {$::env(UTIL) <= 0 || $::env(UTIL) > 80} {
        puts stderr "ERROR: UTIL must be > 0 and <= 80 percent"
        exit 1
    }

    if {$::env(FLOORPLAN_UTIL) <= 0 ||
        $::env(FLOORPLAN_UTIL) > 80} {
        puts stderr "ERROR: FLOORPLAN_UTIL must be > 0 and <= 80 percent"
        exit 1
    }

    if {$::env(CORE_AREA_SCALE) < 0.60 ||
        $::env(CORE_AREA_SCALE) > 1.00} {
        puts stderr "ERROR: CORE_AREA_SCALE must be between 0.60 and 1.00"
        exit 1
    }
} else {
    foreach var {
        DIE_WIDTH DIE_HEIGHT
        CORE_LL_X CORE_LL_Y
        CORE_UR_X CORE_UR_Y
    } {
        if {![info exists ::env($var)] ||
            $::env($var) eq "" ||
            ![string is double -strict $::env($var)] ||
            $::env($var) <= 0} {
            puts stderr "ERROR: $var must be a positive number in fixed mode"
            exit 1
        }
    }

    if {$::env(CORE_LL_X) >= $::env(CORE_UR_X) ||
        $::env(CORE_LL_Y) >= $::env(CORE_UR_Y) ||
        $::env(CORE_LL_X) < 0 ||
        $::env(CORE_LL_Y) < 0 ||
        $::env(CORE_UR_X) > $::env(DIE_WIDTH) ||
        $::env(CORE_UR_Y) > $::env(DIE_HEIGHT)} {
        puts stderr "ERROR: Core coordinates must define a positive area inside the die"
        exit 1
    }
}

set enable_repair_timing [fir_env ENABLE_REPAIR_TIMING 1]

if {$enable_repair_timing ni {0 1}} {
    puts stderr "ERROR: ENABLE_REPAIR_TIMING must be 0 or 1"
    exit 1
}

# ------------------------------------------------------------
# 2. Validate routing settings
# ------------------------------------------------------------

set route_min_layer [fir_env ROUTE_MIN_LAYER met1]
set route_max_layer [fir_env ROUTE_MAX_LAYER met5]
set grt_adj [fir_env GRT_ADJ 0]

if {$route_min_layer ni {met1 met2}} {
    puts stderr "ERROR: ROUTE_MIN_LAYER must be met1 or met2"
    exit 1
}

if {$route_max_layer ni {met3 met4 met5}} {
    puts stderr "ERROR: ROUTE_MAX_LAYER must be met3, met4, or met5"
    exit 1
}

if {![string is double -strict $grt_adj] ||
    $grt_adj < 0 || $grt_adj >= 1} {
    puts stderr "ERROR: GRT_ADJ must satisfy 0 <= GRT_ADJ < 1"
    exit 1
}

set route_layers "$route_min_layer-$route_max_layer"

# ------------------------------------------------------------
# 3. Initialize run information and diagnostics
# ------------------------------------------------------------

file mkdir $::env(RUN_DIR)

if {[info exists ::env(RUN_TAG)] && $::env(RUN_TAG) ne ""} {
    set ::fir_run_id $::env(RUN_TAG)
} else {
    set ::fir_run_id [file tail $::env(RUN_DIR)]
}

set ::fir_last_completed_stage "initialization"
set ::fir_status_csv "$::env(RUN_DIR)/fir_features_status.csv"
set ::fir_diagnostics "$::env(RUN_DIR)/flow_diagnostics.log"

set fd [open $::fir_status_csv w]
puts $fd "\"run_id\",\"status\",\"last_completed_stage\",\"unix_timestamp\""
close $fd

set fd [open $::fir_diagnostics w]
puts $fd "FIR physical-design diagnostics for $::fir_run_id"
close $fd

fir_status "STARTED" "initialization"

# ------------------------------------------------------------
# 4. Record requested run conditions
# ------------------------------------------------------------

set requested_density [expr {double($::env(PLACE_DENSITY))}]

set ai_mode [fir_env AI_MODE 0]
if {$ai_mode ni {0 1}} {
    error "AI_MODE must be 0 or 1"
}

# Explicit experiment policy. In flag_only mode the AI may select placement
# flags, but it must not change the density passed to global_placement.
set ai_experiment_mode [fir_env AI_EXPERIMENT_MODE flag_only]
if {$ai_experiment_mode ni {flag_only density_optimization}} {
    error "AI_EXPERIMENT_MODE must be flag_only or density_optimization"
}
if {$ai_mode == 0 && $ai_experiment_mode eq "density_optimization"} {
    fir_log "NOTE: density_optimization mode selected for baseline; requested density remains authoritative"
}

fir_log "RUN_ID: $::fir_run_id"
fir_log "FLOORPLAN_MODE: $floorplan_mode"
fir_log "ENABLE_REPAIR_TIMING: $enable_repair_timing"
fir_log "PLACEMENT_DENSITY_REQUESTED: [format %.4f $requested_density]"
fir_log "PLACEMENT_DENSITY_USED: unknown"
fir_log "ROUTE_LAYERS: $route_layers"
fir_log "GRT_LAYER_ADJUSTMENT: $grt_adj"
fir_log "AI_MODE: $ai_mode"
fir_log "AI_EXPERIMENT_MODE: $ai_experiment_mode"
fir_log "AI_REQUESTED: [expr {$ai_mode == 1 ? "true" : "false"}]"
fir_log "AI_ADVICE_FOUND: unknown"
fir_log "AI_ADVICE_APPLIED: false"
fir_log "AI_APPLIED: false"
fir_log "AI_PLACEMENT_STATUS: NOT_STARTED"

if {$floorplan_mode eq "utilization"} {
    fir_log "REQUESTED_UTILIZATION: $::env(UTIL)"
    fir_log "CORE_AREA_SCALE: $::env(CORE_AREA_SCALE)"
    fir_log "EFFECTIVE_FLOORPLAN_UTILIZATION: $::env(FLOORPLAN_UTIL)"
    fir_log "NOTE: DIE_*/CORE_* variables are ignored in utilization mode"
} else {
    fir_log "NOTE: UTIL and CORE_AREA_SCALE are ignored in fixed mode"
    fir_log "DIE_WIDTH_UM: $::env(DIE_WIDTH)"
    fir_log "DIE_HEIGHT_UM: $::env(DIE_HEIGHT)"
    fir_log "CORE_LL_X_UM: $::env(CORE_LL_X)"
    fir_log "CORE_LL_Y_UM: $::env(CORE_LL_Y)"
    fir_log "CORE_UR_X_UM: $::env(CORE_UR_X)"
    fir_log "CORE_UR_Y_UM: $::env(CORE_UR_Y)"
}

fir_log "ML_INPUT_POLICY: synthesized-netlist features are circuit predictors; physical metrics are targets"

# ------------------------------------------------------------
# 5. Read technology and design
# ------------------------------------------------------------

fir_step "read_technology_lef" [list read_lef $::env(TECH_LEF)]
fir_step "read_cell_lef" [list read_lef $::env(CELL_LEF)]
fir_step "read_liberty" [list read_liberty $::env(LIBERTY)]
fir_step "read_netlist" [list read_verilog $::env(NETLIST)]
fir_step "link_design" [list link_design fir_filter]
fir_step "read_sdc" [list read_sdc $::env(SDC)]

# ------------------------------------------------------------
# 6. Initialize floorplan
# ------------------------------------------------------------

if {$floorplan_mode eq "fixed"} {
    set die_area [list 0 0 $::env(DIE_WIDTH) $::env(DIE_HEIGHT)]
    set core_area [list \
        $::env(CORE_LL_X) \
        $::env(CORE_LL_Y) \
        $::env(CORE_UR_X) \
        $::env(CORE_UR_Y)]

    fir_log "INITIALIZING_FIXED_FLOORPLAN"
    fir_log "DIE_AREA_UM: $die_area"
    fir_log "CORE_AREA_UM: $core_area"

    fir_step "initialize_floorplan" [list initialize_floorplan \
        -die_area $die_area \
        -core_area $core_area \
        -site unithd]
} else {
    fir_log "INITIALIZING_UTILIZATION_FLOORPLAN"
    fir_log "FLOORPLAN_UTIL: $::env(FLOORPLAN_UTIL)"

    fir_step "initialize_floorplan" [list initialize_floorplan \
        -utilization $::env(FLOORPLAN_UTIL) \
        -aspect_ratio 1.0 \
        -core_space 5.0 \
        -site unithd]
}

fir_step "make_tracks" [list make_tracks]
fir_step "set_wire_rc" [list set_wire_rc -layer met2]

# ------------------------------------------------------------
# 7. Measure pre-placement geometry
# ------------------------------------------------------------

set netlist_area_um2 ""
set core_area_actual_um2 ""
set core_util_fraction ""

if {[catch {
    set netlist_area_um2 [fir_netlist_area_um2]
    set core_area_actual_um2 [fir_core_area_um2]

    if {$core_area_actual_um2 > 0} {
        set core_util_fraction [expr {
            $netlist_area_um2 / $core_area_actual_um2
        }]
    }
} measure_msg]} {
    fir_log "WARNING: floorplan measurement unavailable: $measure_msg"
} else {
    fir_log "PRE_PLACEMENT_NETLIST_AREA_UM2: [format %.4f $netlist_area_um2]"
    fir_log "CORE_AREA_UM2_ACTUAL: [format %.4f $core_area_actual_um2]"

    if {$core_util_fraction ne ""} {
        fir_log "PRE_PLACEMENT_CORE_UTILIZATION_PERCENT: [format %.4f [expr {100.0 * $core_util_fraction}]]"
    }
}

if {$core_util_fraction ne "" && $core_util_fraction >= 0.97} {
    fir_log "ERROR: core utilization [format %.2f [expr {100.0 * $core_util_fraction}]]% is too high for placement; enlarge the core"
    fir_status "FAILED" $::fir_last_completed_stage
    error "core utilization too high"
}

# ------------------------------------------------------------
# 8. Determine requested placement density
# ------------------------------------------------------------

# Keep the caller's requested density separate from the command density.
# For the controlled flag-only experiment, both baseline and AI must pass
# exactly PLACE_DENSITY to global_placement.
set place_density $requested_density
set baseline_density $requested_density

if {$ai_experiment_mode eq "flag_only"} {
    set place_density $requested_density
    fir_log "DENSITY_POLICY: flag_only; AI density recommendations are advisory-only"
} elseif {$floorplan_mode eq "fixed" && $core_util_fraction ne ""} {
    # Density optimization is a separate experiment. In fixed-floorplan mode,
    # retain the existing guard against density below measured core utilization.
    set min_density [expr {min(1.0, $core_util_fraction + 0.05)}]
    if {$place_density < $min_density} {
        fir_log "PLACEMENT_DENSITY_ADJUSTED: requested [format %.4f $place_density] raised to [format %.4f $min_density]"
        set place_density $min_density
    }
}

fir_log "PLACEMENT_DENSITY_INITIAL: [format %.4f $place_density]"

# ------------------------------------------------------------
# 9. Initialize AI advisor state
# ------------------------------------------------------------

set ai_gp_args {}
set ai_advice_loaded 0
set ai_advice_found "unknown"
set ai_density_applied 0
set ai_recommended_density ""
set ai_advice_applied 0
set ai_placement_status "BASELINE"
set ai_timing_driven 0
set ai_routability_driven 0
set ai_selected_controls_changed 0

# ------------------------------------------------------------
# 10. Load and execute AI advisor when requested
# ------------------------------------------------------------

if {$ai_mode == 1} {

    if {$floorplan_mode ne "utilization"} {
        error "AI_MODE=1 currently requires FLOORPLAN_MODE=utilization"
    }

    if {![info exists ::env(CORE_AREA_SCALE)] ||
        abs(double($::env(CORE_AREA_SCALE)) - 1.0) > 1.0e-9} {
        error "AI_MODE=1 requires CORE_AREA_SCALE=1.0 with the current schema-v3 advice package"
    }

    if {abs(double($::env(FLOORPLAN_UTIL)) - double($::env(UTIL))) > 1.0e-9} {
        error "AI_MODE=1 requires FLOORPLAN_UTIL to equal requested UTIL"
    }

    if {![info exists ::env(AI_ADVISOR_TCL)] ||
        $::env(AI_ADVISOR_TCL) eq "" ||
        ![file readable $::env(AI_ADVISOR_TCL)]} {
        error "AI_MODE=1 requires a readable AI_ADVISOR_TCL"
    }

    if {![info exists ::env(AI_ADVICE_TCL)] &&
        (![info exists ::env(AI_ADVICE_DIR)] ||
         $::env(AI_ADVICE_DIR) eq "")} {
        error "AI_MODE=1 requires AI_ADVICE_DIR or AI_ADVICE_TCL"
    }

    fir_log "AI_ADVISOR_SOURCE_STARTED"
    fir_log "AI_ADVISOR_TCL: $::env(AI_ADVISOR_TCL)"

    if {[catch {
        source $::env(AI_ADVISOR_TCL)
        set ai_advice [fir_ai_advise_auto]
        set ai_gp_args [fir_ai_global_placement_args $ai_advice]
    } ai_error]} {
        fir_log "AI_ADVISOR_EXECUTION_STATUS: failed"
        fir_log "AI_ADVICE_FOUND: unknown"
        fir_log "AI_ADVICE_REJECTION_REASON: advisor execution failed: $ai_error"
        fir_status "FAILED" $::fir_last_completed_stage
        error "joint AI advisor failed: $ai_error"
    }

    set ai_advice_loaded 1

    if {[catch {dict size $ai_advice} advice_size]} {
        set ai_advice_found "unknown"
        fir_log "AI_ADVICE_REJECTION_REASON: advisor output is not a valid dictionary"
    } elseif {$advice_size > 0} {
        set ai_advice_found "true"
    } else {
        set ai_advice_found "false"
        fir_log "AI_ADVICE_REJECTION_REASON: advisor returned an empty recommendation"
    }

    fir_log "AI_ADVISOR_EXECUTION_STATUS: completed"
    fir_log "AI_ADVISOR_LOADED: true"
    fir_log "AI_ADVICE_FOUND: $ai_advice_found"

    if {[info exists ::env(AI_ADVICE_TCL)] && $::env(AI_ADVICE_TCL) ne ""} {
        fir_log "AI_ADVICE_FILE: $::env(AI_ADVICE_TCL)"
    } else {
        fir_log "AI_ADVICE_FILE: selected_from_AI_ADVICE_DIR"
    }

    foreach key {
        design utilization clock_period_ns derate
        predicted_usage_percent predicted_busiest_layer_usage_percent
        predicted_resource_tracks predicted_demand_tracks
        predicted_wns_ns predicted_tns_ns predicted_critical_path_delay_ns
        recommended_utilization recommended_place_density joint_score
        timing_feasible min_wns_ns min_tns_ns congestion_verdict verdict level
        timing_driven routability_driven
    } {
        if {![catch {dict exists $ai_advice $key} exists] && $exists} {
            fir_log "AI_RECOMMENDED_${key}: [dict get $ai_advice $key]"
        }
    }

    fir_log "AI_RECOMMENDED_GLOBAL_PLACEMENT_ARGS: $ai_gp_args"

    # Read the recommendation but do not overwrite the active density in
    # flag_only mode. Keep recommended and applied values distinct.
    if {[dict exists $ai_advice recommended_place_density] &&
        [dict get $ai_advice recommended_place_density] ne ""} {
        set candidate_density [dict get $ai_advice recommended_place_density]
        if {![string is double -strict $candidate_density] ||
            $candidate_density <= 0 || $candidate_density > 1} {
            error "AI recommended_place_density must satisfy 0 < value <= 1"
        }
        set ai_recommended_density [expr {double($candidate_density)}]
        fir_log "AI_RECOMMENDED_PLACE_DENSITY: [format %.4f $ai_recommended_density]"

        if {$ai_experiment_mode eq "density_optimization"} {
            set place_density $ai_recommended_density
            set ai_density_applied 1
            fir_log "AI_PLACE_DENSITY_APPLIED: true"
        } else {
            set ai_density_applied 0
            fir_log "AI_PLACE_DENSITY_APPLIED: false"
            fir_log "AI_DENSITY_REJECTION_REASON: flag_only mode forbids density changes"
        }
    } else {
        fir_log "AI_RECOMMENDED_PLACE_DENSITY: unavailable"
        fir_log "AI_PLACE_DENSITY_APPLIED: false"
        if {$ai_advice_found ne "true"} {
            fir_log "AI_ADVICE_REJECTION_REASON: no usable advice returned"
        }
    }

    if {[dict exists $ai_advice recommended_utilization] &&
        [dict get $ai_advice recommended_utilization] ne ""} {
        fir_log "AI_RECOMMENDED_UTILIZATION_ADVISORY_ONLY: [dict get $ai_advice recommended_utilization]"
    }

    # Only these two advisor-selected controls are allowed in flag-only mode.
    if {[dict exists $ai_advice timing_driven]} {
        set ai_timing_driven [expr {[dict get $ai_advice timing_driven] ? 1 : 0}]
    }
    if {[dict exists $ai_advice routability_driven]} {
        set ai_routability_driven [expr {[dict get $ai_advice routability_driven] ? 1 : 0}]
    }

    fir_log "AI_RECOMMENDED_TIMING_DRIVEN: $ai_timing_driven"
    fir_log "AI_RECOMMENDED_ROUTABILITY_DRIVEN: $ai_routability_driven"

} else {
    fir_log "AI_ADVISOR_EXECUTION_STATUS: not_requested"
    fir_log "AI_ADVISOR_LOADED: false"
    fir_log "AI_ADVICE_FOUND: false"
    fir_log "AI_NOTE: baseline run; advisor was not sourced"
}

# ------------------------------------------------------------
# 11. Finalize density and placement command
# ------------------------------------------------------------

if {$place_density <= 0 || $place_density > 1} {
    error "Final placement density is outside the valid range"
}

# Build command arguments only after density policy has been enforced.
set gp_args [list -density $place_density]
if {$ai_mode == 1} {
    lappend gp_args {*}$ai_gp_args
}

# Determine whether any AI-selected control differs from baseline.
# Baseline uses neither timing-driven nor routability-driven placement flags.
if {$ai_mode == 1} {
    set ai_selected_controls_changed [expr {
        $ai_timing_driven || $ai_routability_driven || $ai_density_applied
    }]
}

set ::fir_requested_place_density $requested_density
set ::fir_placement_command_density $place_density
fir_log "REQUESTED_PLACE_DENSITY: [format %.4f $requested_density]"
fir_log "PLACEMENT_COMMAND_DENSITY: [format %.4f $place_density]"
fir_log "PLACEMENT_DENSITY_USED: [format %.4f $place_density]"
fir_log "GLOBAL_PLACEMENT_DENSITY_ARGUMENT: [format %.4f $place_density]"
fir_log "TIMING_DRIVEN_PLACEMENT_ENABLED: [expr {$ai_mode == 1 && $ai_timing_driven ? "true" : "false"}]"
fir_log "ROUTABILITY_DRIVEN_PLACEMENT_ENABLED: [expr {$ai_mode == 1 && $ai_routability_driven ? "true" : "false"}]"
fir_log "GLOBAL_PLACEMENT_ARGS: [list {*}$gp_args]"
fir_log "GLOBAL_PLACEMENT_COMMAND: global_placement [list {*}$gp_args]"

# ------------------------------------------------------------
# 12. Place I/O pins
# ------------------------------------------------------------

fir_step "place_io_pins" [list place_pins \
    -hor_layers met3 \
    -ver_layers met2]

# ------------------------------------------------------------
# 13. Global placement
# ------------------------------------------------------------

if {$ai_mode == 1} {
    fir_log "AI_PLACEMENT_STATUS: PENDING_VERIFICATION"
} else {
    fir_log "AI_PLACEMENT_STATUS: BASELINE"
}

# No fallback to baseline is allowed if AI placement fails.
fir_step "global_placement" [list global_placement {*}$gp_args]

# Only mark AI applied after successful placement and only if an AI-selected
# control differs from the baseline. Density alone is not an AI control in
# flag_only mode because that mode forbids density changes.
if {$ai_mode == 1} {
    if {$ai_selected_controls_changed} {
        set ai_placement_status "AI_APPLIED"
        set ai_advice_applied 1
    } else {
        set ai_placement_status "AI_NOOP"
        set ai_advice_applied 0
    }
} else {
    set ai_placement_status "BASELINE"
    set ai_advice_applied 0
}

set ai_applied $ai_advice_applied

fir_log "AI_PLACEMENT_STATUS: $ai_placement_status"
fir_log "AI_ADVICE_APPLIED: [expr {$ai_advice_applied ? "true" : "false"}]"
fir_log "AI_APPLIED: [expr {$ai_applied ? "true" : "false"}]"
fir_log "AI_PLACEMENT_NOOP: [expr {$ai_placement_status eq "AI_NOOP" ? "true" : "false"}]"
fir_log "AI_PLACEMENT_FALLBACK: false"

# ------------------------------------------------------------
# 14. Design repair
# ------------------------------------------------------------

if {[catch {estimate_parasitics -placement} result]} {
    fir_log "WARNING: estimate_parasitics -placement failed: $result"
} else {
    fir_log "OPTIONAL_STEP_COMPLETED: estimate_parasitics_placement"
}

if {[catch {repair_design} result]} {
    fir_log "WARNING: repair_design was skipped/failed: $result"
} else {
    fir_log "OPTIONAL_STEP_COMPLETED: repair_design"
}

# ------------------------------------------------------------
# 15. Detailed placement
# ------------------------------------------------------------

fir_step "detailed_placement" [list detailed_placement]

# ------------------------------------------------------------
# 16. Optional timing repair
# ------------------------------------------------------------

if {$enable_repair_timing == 1} {
    fir_log "REPAIR_TIMING_ENABLED: true"

    catch {estimate_parasitics -placement}

    if {[catch {repair_timing -setup -setup_margin 0.2} result]} {
        fir_log "WARNING: repair_timing was skipped/failed: $result"
    } else {
        fir_log "OPTIONAL_STEP_COMPLETED: repair_timing"
    }
} else {
    fir_log "REPAIR_TIMING_ENABLED: false"
    fir_log "OPTIONAL_STEP_SKIPPED: repair_timing"
}

# ------------------------------------------------------------
# 17. Congestion diagnostic paths
# ------------------------------------------------------------

set pre_grt_odb "$::env(RUN_DIR)/pre_grt.odb"

set initial_congestion_gcell_report \
    "$::env(RUN_DIR)/initial_congestion.rpt"

set initial_congestion_summary \
    "$::env(RUN_DIR)/initial_congestion_summary.rpt"

set initial_congestion_log \
    "$::env(RUN_DIR)/initial_congestion_openroad.log"

set initial_congestion_script \
    "$::env(RUN_DIR)/initial_congestion_diagnostic.tcl"

set final_congestion_gcell_report \
    "$::env(RUN_DIR)/congestion.rpt"

set final_congestion_summary \
    "$::env(RUN_DIR)/final_congestion_summary.rpt"

set congestion_status_report \
    "$::env(RUN_DIR)/congestion_status.rpt"

fir_step "write_pre_grt_odb" [list write_db $pre_grt_odb]

# ------------------------------------------------------------
# 18. Initial congestion diagnostic in a fresh process
# ------------------------------------------------------------

set diagnostic_fd [open $initial_congestion_script w]

puts $diagnostic_fd [list read_db $pre_grt_odb]
puts $diagnostic_fd [list read_liberty $::env(LIBERTY)]
puts $diagnostic_fd [list read_sdc $::env(SDC)]
puts $diagnostic_fd [list set_wire_rc -layer met2]

puts $diagnostic_fd [list set_routing_layers \
    -signal $route_layers \
    -clock $route_layers]

if {$grt_adj > 0} {
    puts $diagnostic_fd [list set_global_routing_layer_adjustment \
        $route_layers $grt_adj]
}

puts $diagnostic_fd [list global_route \
    -congestion_iterations 0 \
    -allow_congestion \
    -congestion_report_file $initial_congestion_gcell_report \
    -verbose]

puts $diagnostic_fd {if {[catch {has_congestion} initial_flag]} {
    puts "INITIAL_GLOBAL_ROUTE_HAS_CONGESTION: unavailable"
} else {
    set initial_status [expr {$initial_flag ? "true" : "false"}]
    puts "INITIAL_GLOBAL_ROUTE_HAS_CONGESTION: $initial_status"
}}

puts $diagnostic_fd [list tee -file $initial_congestion_summary \
    [list report_congestion]]

close $diagnostic_fd

set initial_congestion_status "unavailable"

fir_log "INITIAL_GLOBAL_ROUTE_DIAGNOSTIC_STARTED_IN_FRESH_PROCESS"

set diagnostic_command \
    [list [info nameofexecutable] -exit $initial_congestion_script]

if {[catch {
    exec {*}$diagnostic_command > $initial_congestion_log 2>@1
} diagnostic_result]} {
    fir_log "WARNING: Initial congestion diagnostic process failed: $diagnostic_result"
    fir_log "INITIAL_CONGESTION_DIAGNOSTIC_LOG: $initial_congestion_log"
} else {
    fir_log "INITIAL_GLOBAL_ROUTE_DIAGNOSTIC_COMPLETED"
    fir_log "INITIAL_CONGESTION_DIAGNOSTIC_LOG: $initial_congestion_log"

    if {[file exists $initial_congestion_log]} {
        set diagnostic_log_fd [open $initial_congestion_log r]
        set diagnostic_text [read $diagnostic_log_fd]
        close $diagnostic_log_fd

        if {[regexp -nocase \
            {INITIAL_GLOBAL_ROUTE_HAS_CONGESTION:\s*(true|false)} \
            $diagnostic_text -> initial_flag_text]} {
            set initial_congestion_status \
                [string tolower $initial_flag_text]
        }
    }
}

fir_log "INITIAL_GLOBAL_ROUTE_HAS_CONGESTION: $initial_congestion_status"

if {[file exists $initial_congestion_summary]} {
    fir_log "INITIAL_CONGESTION_SUMMARY: $initial_congestion_summary"
} else {
    fir_log "WARNING: Initial numeric congestion summary was not generated"
}

# ------------------------------------------------------------
# 19. Production global routing
# ------------------------------------------------------------

fir_step "set_routing_layers" [list set_routing_layers \
    -signal $route_layers \
    -clock $route_layers]

if {$grt_adj > 0} {
    fir_step "set_global_routing_layer_adjustment" \
        [list set_global_routing_layer_adjustment $route_layers $grt_adj]
}

fir_log "FINAL_GLOBAL_ROUTE_STARTED"

fir_step "global_routing" [list global_route \
    -congestion_iterations 50 \
    -allow_congestion \
    -congestion_report_file $final_congestion_gcell_report \
    -verbose]

set final_congestion_status "unavailable"

if {[catch {has_congestion} final_flag]} {
    fir_log "FINAL_GLOBAL_ROUTE_HAS_CONGESTION: unavailable"
    fir_log "WARNING: Final has_congestion query failed: $final_flag"
} else {
    set final_congestion_status [expr {$final_flag ? "true" : "false"}]
    fir_log "FINAL_GLOBAL_ROUTE_HAS_CONGESTION: $final_congestion_status"
}

if {[catch {
    tee -file $final_congestion_summary { report_congestion }
} result]} {
    fir_log "WARNING: Final numeric congestion summary unavailable: $result"
} else {
    fir_log "FINAL_CONGESTION_SUMMARY: $final_congestion_summary"
}

set fd [open $congestion_status_report w]
puts $fd "INITIAL_GLOBAL_ROUTE_HAS_CONGESTION: $initial_congestion_status"
puts $fd "GLOBAL_ROUTE_HAS_CONGESTION: $final_congestion_status"
puts $fd "FINAL_GLOBAL_ROUTE_HAS_CONGESTION: $final_congestion_status"
puts $fd "INITIAL_CONGESTION_SUMMARY: $initial_congestion_summary"
puts $fd "FINAL_CONGESTION_SUMMARY: $final_congestion_summary"
puts $fd "INITIAL_CONGESTION_DIAGNOSTIC_LOG: $initial_congestion_log"
close $fd

# ------------------------------------------------------------
# 20. Global-route wirelength report
# ------------------------------------------------------------

if {[catch {
    report_wire_length -net * -global_route \
        -file "$::env(RUN_DIR)/wirelength_global.rpt"
} result]} {
    fir_log "WARNING: global-route wirelength report unavailable: $result"
} else {
    fir_log "GLOBAL_ROUTE_WIRELENGTH_REPORT: $::env(RUN_DIR)/wirelength_global.rpt"
}

# ------------------------------------------------------------
# 21. Global-route parasitics and timing reports
# ------------------------------------------------------------

fir_step "estimate_global_route_parasitics" \
    [list estimate_parasitics -global_routing]

catch {
    report_checks -path_delay max -format full_clock_expanded \
        > "$::env(RUN_DIR)/timing_setup_global_route.rpt"
}

catch {
    report_worst_slack -max \
        > "$::env(RUN_DIR)/wns_setup_global_route.rpt"
}

catch {
    report_tns \
        > "$::env(RUN_DIR)/tns_setup_global_route.rpt"
}

# ------------------------------------------------------------
# 22. Save pre-detailed-routing checkpoints
# ------------------------------------------------------------

fir_step "write_pre_drt_odb" \
    [list write_db "$::env(RUN_DIR)/pre_drt.odb"]

fir_step "write_pre_drt_def" \
    [list write_def "$::env(RUN_DIR)/pre_drt.def"]

fir_log "PRE_DRT_CHECKPOINTS_SAVED"

# ------------------------------------------------------------
# 23. Detailed routing
# ------------------------------------------------------------

set detailed_route_drc_report \
    "$::env(RUN_DIR)/detailed_route_drc.rpt"

fir_step "detailed_routing" [list detailed_route \
    -output_drc $detailed_route_drc_report]

puts "SUCCESS: Detailed routing"
fir_log "SUCCESS: Detailed routing"

# ------------------------------------------------------------
# 24. Save final routed artifacts
# ------------------------------------------------------------

fir_step "write_final_def" \
    [list write_def "$::env(RUN_DIR)/final.def"]

fir_step "write_final_odb" \
    [list write_db "$::env(RUN_DIR)/final.odb"]

if {[catch {
    report_wire_length -net * -detailed_route \
        -file "$::env(RUN_DIR)/wirelength_detailed.rpt"
} result]} {
    fir_log "WARNING: detailed-route wirelength report unavailable: $result"
} else {
    fir_log "DETAILED_ROUTE_WIRELENGTH_REPORT: $::env(RUN_DIR)/wirelength_detailed.rpt"
}

# ------------------------------------------------------------
# 25. Final timing and area reports
# ------------------------------------------------------------

if {[catch {
    report_checks -path_delay max -format full_clock_expanded \
        > "$::env(RUN_DIR)/timing_setup.rpt"
} result]} {
    fir_log "WARNING: setup timing report unavailable: $result"
}

if {[catch {
    report_checks -path_delay min -format full_clock_expanded \
        > "$::env(RUN_DIR)/timing_hold.rpt"
} result]} {
    fir_log "WARNING: hold timing report unavailable: $result"
}

if {[catch {
    report_worst_slack -max \
        > "$::env(RUN_DIR)/wns_setup.rpt"
} result]} {
    fir_log "WARNING: setup WNS report unavailable: $result"
}

if {[catch {
    report_worst_slack -min \
        > "$::env(RUN_DIR)/wns_hold.rpt"
} result]} {
    fir_log "WARNING: hold WNS report unavailable: $result"
}

if {[catch {
    report_tns > "$::env(RUN_DIR)/tns_setup.rpt"
} result]} {
    fir_log "WARNING: TNS report unavailable: $result"
}

if {[catch {
    report_design_area > "$::env(RUN_DIR)/design_area.rpt"
} result]} {
    fir_log "WARNING: design-area report unavailable: $result"
}

# ------------------------------------------------------------
# 26. Validate final routed artifacts
# ------------------------------------------------------------

if {![file exists "$::env(RUN_DIR)/final.def"] ||
    [file size "$::env(RUN_DIR)/final.def"] == 0} {
    fir_log "ERROR: final.def is missing or empty"
    fir_status "FAILED" $::fir_last_completed_stage
    error "final.def is missing or empty"
}

if {![file exists "$::env(RUN_DIR)/final.odb"] ||
    [file size "$::env(RUN_DIR)/final.odb"] == 0} {
    fir_log "ERROR: final.odb is missing or empty"
    fir_status "FAILED" $::fir_last_completed_stage
    error "final.odb is missing or empty"
}

# ------------------------------------------------------------
# 27. Mark flow as completed
# ------------------------------------------------------------

set ::fir_last_completed_stage "flow_completed"

fir_status "COMPLETED" $::fir_last_completed_stage
fir_log "FLOW_COMPLETED: $::env(RUN_DIR)"

puts "FIR physical-design flow completed. Results: $::env(RUN_DIR)"
