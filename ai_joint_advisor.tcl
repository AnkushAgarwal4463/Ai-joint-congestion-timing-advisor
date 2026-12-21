# Joint congestion + timing advisor, schema version 3.
# Source this file from the OpenROAD FIR physical-design flow.
#
# The advisor consumes pre-generated predictions and returns optional
# global_placement flags plus a recommended placement density. flow_fir.tcl
# decides whether density is applied (density_optimization mode) or held at
# baseline (flag_only experiment). Advice generation is not proof of application.
# Always validate predictions against actual STA and routing results.

# ------------------------------------------------------------
# Environment and numeric helpers
# ------------------------------------------------------------

proc fir_ai_env {name default} {
    if {[info exists ::env($name)] && $::env($name) ne ""} {
        return $::env($name)
    }
    return $default
}

proc fir_ai_is_finite_number {value} {
    if {![string is double -strict $value]} {
        return 0
    }
    if {[catch {set number [expr {double($value)}]}]} {
        return 0
    }
    # NaN is the only number unequal to itself. The upper-bound test rejects
    # positive and negative infinity, including values such as 1e999.
    if {$number != $number} {
        return 0
    }
    if {![expr {abs($number) < 1.7976931348623157e308}]} {
        return 0
    }
    return 1
}

proc fir_ai_require_env {name} {
    if {![info exists ::env($name)] || $::env($name) eq ""} {
        error "missing environment variable $name required to validate AI advice"
    }
    return $::env($name)
}

# ------------------------------------------------------------
# Schema-v3 advice validation
# ------------------------------------------------------------

proc fir_ai_validate_advice {a} {
    if {[catch {dict size $a}]} {
        error "advice is not a Tcl dict"
    }

    set required {
        schema_version design utilization clock_period_ns derate
        predicted_usage_percent predicted_busiest_layer_usage_percent
        predicted_resource_tracks predicted_demand_tracks
        predicted_wns_ns predicted_tns_ns predicted_critical_path_delay_ns
        recommended_utilization recommended_place_density joint_score
        timing_feasible min_wns_ns min_tns_ns
        congestion_verdict verdict reasons notes
    }

    foreach key $required {
        if {![dict exists $a $key]} {
            error "advice is missing key '$key'"
        }
    }

    if {![string is integer -strict [dict get $a schema_version]] ||
        [dict get $a schema_version] != 3} {
        error "unsupported advice schema version; expected 3"
    }

    set numeric_required {
        utilization clock_period_ns derate
        predicted_usage_percent predicted_busiest_layer_usage_percent
        predicted_resource_tracks predicted_demand_tracks
        predicted_wns_ns predicted_tns_ns
        predicted_critical_path_delay_ns
    }
    foreach key $numeric_required {
        if {![fir_ai_is_finite_number [dict get $a $key]]} {
            error "advice field '$key' must be a finite number"
        }
    }

    foreach key {recommended_utilization recommended_place_density joint_score min_wns_ns min_tns_ns} {
        set value [dict get $a $key]
        if {$value ne "" && ![fir_ai_is_finite_number $value]} {
            error "advice field '$key' must be a finite number or empty"
        }
    }

    set d [dict get $a derate]
    if {$d < 0 || $d >= 1} {
        error "derate must satisfy 0 <= derate < 1"
    }
    if {[dict get $a utilization] <= 0 || [dict get $a utilization] > 100} {
        error "utilization must satisfy 0 < utilization <= 100"
    }
    if {[dict get $a clock_period_ns] <= 0} {
        error "clock period must be positive"
    }
    if {[dict get $a predicted_usage_percent] < 0 ||
        [dict get $a predicted_busiest_layer_usage_percent] < 0} {
        error "predicted routing usage cannot be negative"
    }
    if {[dict get $a predicted_resource_tracks] < 0 ||
        [dict get $a predicted_demand_tracks] < 0} {
        error "predicted track counts cannot be negative"
    }
    if {[dict get $a predicted_critical_path_delay_ns] < 0} {
        error "predicted critical-path delay cannot be negative"
    }

    set feasible [dict get $a timing_feasible]
    if {$feasible ni {true false ""}} {
        error "timing_feasible must be true, false, or empty"
    }

    set verdict [dict get $a verdict]
    if {$verdict ni {ZERO CAUTION OVERFLOW TIMING_INFEASIBLE}} {
        error "unknown overall verdict '$verdict'"
    }
    set congestion [dict get $a congestion_verdict]
    if {$congestion ni {ZERO CAUTION OVERFLOW UNKNOWN}} {
        error "unknown congestion verdict '$congestion'"
    }

    if {$verdict eq "TIMING_INFEASIBLE" || $feasible eq "false"} {
        foreach key {recommended_utilization recommended_place_density joint_score} {
            if {[dict get $a $key] ne ""} {
                error "timing-infeasible advice must not contain '$key'"
            }
        }
    }

    if {[dict get $a recommended_utilization] ne ""} {
        set u [dict get $a recommended_utilization]
        if {$u <= 0 || $u > 100} {
            error "recommended utilization must satisfy 0 < value <= 100"
        }
    }
    if {[dict get $a recommended_place_density] ne ""} {
        set density [dict get $a recommended_place_density]
        if {$density <= 0 || $density > 1} {
            error "recommended place density must satisfy 0 < value <= 1"
        }
    }

    foreach key {reasons notes} {
        if {![string is list -strict [dict get $a $key]]} {
            error "$key must be a Tcl list"
        }
    }

    return 1
}

# ------------------------------------------------------------
# Advice file loading and deterministic filename construction
# ------------------------------------------------------------

proc fir_ai_load_advice {path} {
    if {![file readable $path]} {
        error "advice file is not readable: $path"
    }

    unset -nocomplain ::fir_ai_advice
    if {[catch {source $path} result options]} {
        return -options $options "could not source advice file '$path': $result"
    }

    if {![info exists ::fir_ai_advice]} {
        error "advice file did not define ::fir_ai_advice: $path"
    }

    fir_ai_validate_advice $::fir_ai_advice
    return $::fir_ai_advice
}

proc fir_ai_advice_path {dir design util clock derate} {
    set u [string map {. p} [format %g $util]]
    set c [string map {. p} [format %g $clock]]
    set d [string map {. p} [format %g $derate]]
    return [file join $dir "advice_${design}_u${u}_c${c}_d${d}.tcl"]
}

# ------------------------------------------------------------
# Match advice to this exact run, then derive placement flags
# ------------------------------------------------------------

proc fir_ai_advise_from_tcl {path} {
    set a [fir_ai_load_advice $path]

    set runtime_design [fir_ai_require_env DESIGN_ID]
    set runtime_util [fir_ai_require_env UTIL]
    if {![fir_ai_is_finite_number $runtime_util] || $runtime_util <= 0 || $runtime_util > 100} {
        error "runtime UTIL must be a finite number in the range (0, 100]"
    }

    set runtime_clock [fir_ai_env AI_CLOCK_PERIOD \
        [fir_ai_env CLK_PERIOD [fir_ai_env CLOCK_PERIOD ""]]]
    if {![fir_ai_is_finite_number $runtime_clock] || $runtime_clock <= 0} {
        error "clock period is unavailable or invalid; set CLK_PERIOD or AI_CLOCK_PERIOD"
    }

    if {[dict get $a design] ne $runtime_design} {
        error "advice design '[dict get $a design]' does not match runtime DESIGN_ID '$runtime_design'"
    }
    if {abs(double([dict get $a utilization]) - double($runtime_util)) > 1.0e-9} {
        error "advice utilization does not match runtime UTIL"
    }
    if {abs(double([dict get $a clock_period_ns]) - double($runtime_clock)) > 1.0e-9} {
        error "advice clock period does not match runtime clock"
    }

    # Advice is specific to the routing-capacity derate used during training.
    set runtime_derate [fir_ai_env GRT_ADJ 0]
    if {![fir_ai_is_finite_number $runtime_derate] ||
        $runtime_derate < 0 || $runtime_derate >= 1} {
        error "GRT_ADJ must satisfy 0 <= GRT_ADJ < 1"
    }
    set advice_derate [dict get $a derate]
    if {abs(double($runtime_derate) - double($advice_derate)) > 1.0e-9} {
        error "GRT_ADJ does not match the derate used to generate advice"
    }

    # Convert baseline predictions to the active derated-capacity estimate.
    # Do not alter the model's timing predictions or recommendations.
    set usage [expr {[dict get $a predicted_usage_percent] / (1.0 - $runtime_derate)}]
    set busiest [expr {[dict get $a predicted_busiest_layer_usage_percent] / (1.0 - $runtime_derate)}]
    set resource [expr {[dict get $a predicted_resource_tracks] * (1.0 - $runtime_derate)}]
    dict set a predicted_usage_percent $usage
    dict set a predicted_busiest_layer_usage_percent $busiest
    dict set a predicted_resource_tracks $resource

    set zero [fir_ai_env AI_USAGE_ZERO 60.0]
    set overflow [fir_ai_env AI_USAGE_OVERFLOW 100.0]
    if {![fir_ai_is_finite_number $zero] || ![fir_ai_is_finite_number $overflow] ||
        $zero < 0 || $overflow <= $zero} {
        error "AI_USAGE_ZERO and AI_USAGE_OVERFLOW thresholds are invalid"
    }

    if {$usage >= $overflow} {
        set congestion OVERFLOW
    } elseif {$usage >= $zero} {
        set congestion CAUTION
    } else {
        set congestion ZERO
    }
    dict set a congestion_verdict $congestion

    # Preserve the stronger timing-infeasible verdict.
    if {[dict get $a verdict] ne "TIMING_INFEASIBLE"} {
        dict set a verdict $congestion
    }

    set wns [dict get $a predicted_wns_ns]
    set tns [dict get $a predicted_tns_ns]
    set timing_driven [expr {$wns < 0.0 || $tns < 0.0}]

    set warn [fir_ai_env AI_USAGE_WARN 60.0]
    if {![fir_ai_is_finite_number $warn] || $warn < 0} {
        error "AI_USAGE_WARN must be a finite non-negative number"
    }
    set routability_driven [expr {$usage >= $warn || $congestion eq "OVERFLOW"}]

    if {$timing_driven && $routability_driven} {
        set level joint
    } elseif {$timing_driven} {
        set level timing
    } elseif {$routability_driven} {
        set level congestion
    } else {
        set level normal
    }

    dict set a timing_driven $timing_driven
    dict set a routability_driven $routability_driven
    dict set a level $level
    return $a
}

# Append only supported OpenROAD global_placement options.
proc fir_ai_global_placement_args {advice} {
    if {[catch {dict size $advice}]} {
        error "cannot create placement arguments: advice is not a Tcl dict"
    }
    foreach key {timing_driven routability_driven} {
        if {![dict exists $advice $key] || [dict get $advice $key] ni {0 1 true false}} {
            error "cannot create placement arguments: missing or invalid '$key'"
        }
    }

    set args {}
    if {[dict get $advice timing_driven]} {
        lappend args -timing_driven
    }
    if {[dict get $advice routability_driven]} {
        lappend args -routability_driven
    }
    return $args
}

# ------------------------------------------------------------
# Public entry point used by scripts/flow_fir.tcl
# ------------------------------------------------------------

proc fir_ai_advise_auto {} {
    set runtime_derate [fir_ai_env GRT_ADJ 0]
    if {![fir_ai_is_finite_number $runtime_derate] ||
        $runtime_derate < 0 || $runtime_derate >= 1} {
        error "GRT_ADJ must satisfy 0 <= GRT_ADJ < 1"
    }

    if {[info exists ::env(AI_ADVICE_TCL)] && $::env(AI_ADVICE_TCL) ne ""} {
        return [fir_ai_advise_from_tcl $::env(AI_ADVICE_TCL)]
    }

    if {![info exists ::env(AI_ADVICE_DIR)] || $::env(AI_ADVICE_DIR) eq ""} {
        error "AI_ADVICE_DIR or AI_ADVICE_TCL is not configured"
    }

    set design [fir_ai_require_env DESIGN_ID]
    set util [fir_ai_require_env UTIL]
    set clock [fir_ai_env AI_CLOCK_PERIOD \
        [fir_ai_env CLK_PERIOD [fir_ai_env CLOCK_PERIOD ""]]]
    if {![fir_ai_is_finite_number $clock] || $clock <= 0} {
        error "set AI_CLOCK_PERIOD, CLK_PERIOD or CLOCK_PERIOD to a positive number"
    }

    set path [fir_ai_advice_path $::env(AI_ADVICE_DIR) $design $util $clock $runtime_derate]
    return [fir_ai_advise_from_tcl $path]
}
