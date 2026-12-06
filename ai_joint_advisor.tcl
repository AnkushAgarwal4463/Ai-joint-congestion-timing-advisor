# Joint congestion + timing advisor, schema version 3.
# Source this file from the OpenROAD flow.
# Advice is predictive; always validate with actual STA and routing results.

proc fir_ai_env {name default} {
    if {[info exists ::env($name)] && $::env($name) ne ""} {
        return $::env($name)
    }
    return $default
}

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

    if {[dict get $a schema_version] != 3} {
        error "unsupported advice schema version; expected 3"
    }

    # These fields must always be numeric.
    set numeric_required {
        utilization clock_period_ns derate
        predicted_usage_percent predicted_busiest_layer_usage_percent
        predicted_resource_tracks predicted_demand_tracks
        predicted_wns_ns predicted_tns_ns
        predicted_critical_path_delay_ns
    }

    foreach key $numeric_required {
        set value [dict get $a $key]
        if {![string is double -strict $value]} {
            error "non-numeric advice field '$key'"
        }
        if {[catch {expr {double($value)}} number] ||
            $number != $number ||
            abs($number) == Inf} {
            error "non-finite advice field '$key'"
        }
    }

    # Recommendations may be empty when no candidate satisfies timing.
    foreach key {recommended_utilization recommended_place_density joint_score} {
        set value [dict get $a $key]
        if {$value ne "" && ![string is double -strict $value]} {
            error "recommendation field '$key' must be numeric or empty"
        }
    }

    foreach key {min_wns_ns min_tns_ns} {
        set value [dict get $a $key]
        if {$value ne "" && ![string is double -strict $value]} {
            error "constraint field '$key' must be numeric or empty"
        }
    }

    set d [dict get $a derate]
    if {$d < 0 || $d >= 1} {
        error "derate must satisfy 0 <= derate < 1"
    }

    if {[dict get $a utilization] <= 0 ||
        [dict get $a utilization] > 100} {
        error "utilization must satisfy 0 < utilization <= 100"
    }

    if {[dict get $a clock_period_ns] <= 0} {
        error "clock period must be positive"
    }

    if {[dict get $a predicted_usage_percent] < 0} {
        error "predicted usage cannot be negative"
    }

    if {[dict get $a predicted_busiest_layer_usage_percent] < 0} {
        error "predicted busiest-layer usage cannot be negative"
    }

    if {[dict get $a predicted_resource_tracks] < 0 ||
        [dict get $a predicted_demand_tracks] < 0} {
        error "predicted track counts cannot be negative"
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

    # A timing-infeasible result must not advertise a recommendation.
    if {$verdict eq "TIMING_INFEASIBLE"} {
        foreach key {recommended_utilization recommended_place_density joint_score} {
            if {[dict get $a $key] ne ""} {
                error "TIMING_INFEASIBLE advice must not contain '$key'"
            }
        }
    }

    if {$feasible eq "false"} {
        foreach key {recommended_utilization recommended_place_density joint_score} {
            if {[dict get $a $key] ne ""} {
                error "timing_feasible=false requires empty '$key'"
            }
        }
    }

    if {[dict get $a recommended_utilization] ne ""} {
        set u [dict get $a recommended_utilization]
        if {$u <= 0 || $u > 100} {
            error "recommended utilization is out of range"
        }
    }

    if {[dict get $a recommended_place_density] ne ""} {
        set density [dict get $a recommended_place_density]
        if {$density <= 0 || $density > 1} {
            error "recommended place density is out of range"
        }
    }

    if {![string is list -strict [dict get $a reasons]]} {
        error "reasons must be a Tcl list"
    }

    if {![string is list -strict [dict get $a notes]]} {
        error "notes must be a Tcl list"
    }

    return 1
}

proc fir_ai_load_advice {path} {
    if {![file readable $path]} {
        error "advice file is not readable: $path"
    }

    unset -nocomplain ::fir_ai_advice
    source $path

    if {![info exists ::fir_ai_advice]} {
        error "file did not define ::fir_ai_advice"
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

proc fir_ai_advise_from_tcl {path} {
    set a [fir_ai_load_advice $path]

    # Never apply advice generated for a different design/floorplan/clock.
    foreach v {DESIGN_ID UTIL} {
        if {![info exists ::env($v)] || $::env($v) eq ""} {
            error "missing environment variable $v required to validate advice"
        }
    }
    set runtime_clock [fir_ai_env AI_CLOCK_PERIOD         [fir_ai_env CLK_PERIOD [fir_ai_env CLOCK_PERIOD ""]]]
    if {$runtime_clock eq ""} {
        error "clock period is unavailable; set CLK_PERIOD or AI_CLOCK_PERIOD"
    }
    if {[dict get $a design] ne $::env(DESIGN_ID)} {
        error "advice design '[dict get $a design]' does not match runtime DESIGN_ID '$::env(DESIGN_ID)'"
    }
    if {abs(double([dict get $a utilization]) - double($::env(UTIL))) > 1.0e-9} {
        error "advice utilization does not match runtime UTIL"
    }
    if {abs(double([dict get $a clock_period_ns]) - double($runtime_clock)) > 1.0e-9} {
        error "advice clock period does not match runtime clock"
    }

    # Advice is generated for a specific derate. Require the runtime setting
    # to match, so a different derate cannot silently reuse a stale recommendation.
    set runtime_derate [fir_ai_env GRT_ADJ 0]
    if {![string is double -strict $runtime_derate] ||
        $runtime_derate < 0 || $runtime_derate >= 1} {
        error "GRT_ADJ must satisfy 0 <= GRT_ADJ < 1"
    }

    set advice_derate [dict get $a derate]
    if {abs(double($runtime_derate) - double($advice_derate)) > 1.0e-9} {
        error "GRT_ADJ does not match the derate used to generate advice"
    }

    # The Python advisor computed its recommendation using this derate.
    # Scale displayed baseline predictions once; do not modify the recommendation.
    set base_usage [dict get $a predicted_usage_percent]
    set base_busiest [dict get $a predicted_busiest_layer_usage_percent]
    set base_resource [dict get $a predicted_resource_tracks]

    set usage [expr {$base_usage / (1.0 - $runtime_derate)}]
    set busiest [expr {$base_busiest / (1.0 - $runtime_derate)}]
    set resource [expr {$base_resource * (1.0 - $runtime_derate)}]

    dict set a predicted_usage_percent $usage
    dict set a predicted_busiest_layer_usage_percent $busiest
    dict set a predicted_resource_tracks $resource

    set zero [fir_ai_env AI_USAGE_ZERO 60.0]
    set overflow [fir_ai_env AI_USAGE_OVERFLOW 100.0]

    if {![string is double -strict $zero] ||
        ![string is double -strict $overflow] ||
        $zero < 0 || $overflow <= $zero} {
        error "AI_USAGE_ZERO and AI_USAGE_OVERFLOW thresholds are invalid"
    }

    if {$usage >= $overflow} {
        set congestion "OVERFLOW"
    } elseif {$usage >= $zero} {
        set congestion "CAUTION"
    } else {
        set congestion "ZERO"
    }

    dict set a congestion_verdict $congestion

    # Do not overwrite TIMING_INFEASIBLE with a congestion-only verdict.
    if {[dict get $a verdict] ne "TIMING_INFEASIBLE"} {
        dict set a verdict $congestion
    }

    set wns [dict get $a predicted_wns_ns]
    set tns [dict get $a predicted_tns_ns]

    set timing_driven [expr {$wns < 0.0 || $tns < 0.0}]
    set warn [fir_ai_env AI_USAGE_WARN 60.0]

    if {![string is double -strict $warn] || $warn < 0} {
        error "AI_USAGE_WARN must be a non-negative number"
    }

    set routability_driven [expr {$usage >= $warn || $congestion eq "OVERFLOW"}]

    if {$timing_driven && $routability_driven} {
        set level "joint"
    } elseif {$timing_driven} {
        set level "timing"
    } elseif {$routability_driven} {
        set level "congestion"
    } else {
        set level "normal"
    }

    dict set a timing_driven $timing_driven
    dict set a routability_driven $routability_driven
    dict set a level $level

    return $a
}

# Append these options to the existing global_placement command.
proc fir_ai_global_placement_args {advice} {
    set args {}

    if {[dict get $advice timing_driven]} {
        lappend args -timing_driven
    }

    if {[dict get $advice routability_driven]} {
        lappend args -routability_driven
    }

    return $args
}

proc fir_ai_advise_auto {} {
    set runtime_derate [fir_ai_env GRT_ADJ 0]

    if {![string is double -strict $runtime_derate] ||
        $runtime_derate < 0 || $runtime_derate >= 1} {
        error "GRT_ADJ must satisfy 0 <= GRT_ADJ < 1"
    }

    if {[info exists ::env(AI_ADVICE_TCL)] &&
        $::env(AI_ADVICE_TCL) ne ""} {
        return [fir_ai_advise_from_tcl $::env(AI_ADVICE_TCL)]
    }

    if {![info exists ::env(AI_ADVICE_DIR)] ||
        $::env(AI_ADVICE_DIR) eq ""} {
        error "AI_ADVICE_DIR or AI_ADVICE_TCL is not configured"
    }

    foreach v {DESIGN_ID UTIL} {
        if {![info exists ::env($v)] || $::env($v) eq ""} {
            error "missing environment variable $v"
        } 
    }

    set clock [fir_ai_env AI_CLOCK_PERIOD \
        [fir_ai_env CLK_PERIOD [fir_ai_env CLOCK_PERIOD ""]]]

    if {$clock eq ""} {
        error "set AI_CLOCK_PERIOD, CLK_PERIOD or CLOCK_PERIOD"
    }

    # Select the file generated for the same derate as the active run.
    set path [fir_ai_advice_path \
        $::env(AI_ADVICE_DIR) \
        $::env(DESIGN_ID) \
        $::env(UTIL) \
        $clock \
        $runtime_derate]

    return [fir_ai_advise_from_tcl $path]
}
