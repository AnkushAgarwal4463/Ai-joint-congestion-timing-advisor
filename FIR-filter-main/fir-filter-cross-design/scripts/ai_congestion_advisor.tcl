# AI-assisted congestion advisor.
#
# Reads a one-row CSV written by the congestion model BEFORE placement and
# turns the predicted routing usage into a placement decision.
#
# Prediction file (header row + one data row):
#   predicted_usage_percent,predicted_overflow
#   72.5,0
# predicted_overflow is optional (0 or missing = none predicted).
#
# Thresholds (environment, in percent of routing resources used):
#   AI_USAGE_WARN       default 60   above this: use routability-driven placement
#   AI_USAGE_HIGH       default 80   above this (or predicted overflow > 0):
#                                    also lower the placement density
#   AI_DENSITY_STEP     default 0.05 density reduction at the HIGH level
#
# These thresholds are placeholders. Calibrate them on your own sweep data
# (the usage at which overflow first appears) before relying on them.
#
# Why usage and not "demand < resources": overflow is decided per routing
# edge, so total demand can be far below total resources and still overflow
# locally, and zero overflow at 15% usage says nothing about risk.

proc fir_ai_env {name default} {
    if {[info exists ::env($name)] && $::env($name) ne ""} {
        return $::env($name)
    }
    return $default
}

proc fir_ai_read_prediction {path} {
    if {![file exists $path]} {
        error "prediction file not found: $path"
    }

    set fd [open $path r]
    set lines [split [string trim [read $fd]] "\n"]
    close $fd

    if {[llength $lines] < 2} {
        error "prediction file needs a header row and one data row"
    }

    set header [split [string trim [lindex $lines 0]] ","]
    set values [split [string trim [lindex $lines 1]] ","]
    set row {}

    foreach name $header value $values {
        dict set row [string trim $name] [string trim $value]
    }

    if {![dict exists $row predicted_usage_percent] ||
        ![string is double -strict [dict get $row predicted_usage_percent]]} {
        error "predicted_usage_percent missing or not numeric"
    }

    if {![dict exists $row predicted_overflow] ||
        ![string is double -strict [dict get $row predicted_overflow]]} {
        dict set row predicted_overflow 0
    }

    return $row
}

# Returns a dict: level message density routability
#   density     placement density to use (never below min_density)
#   routability 1 if routability-driven placement is advised
proc fir_ai_advise {path density min_density} {
    set row      [fir_ai_read_prediction $path]
    set usage    [dict get $row predicted_usage_percent]
    set overflow [dict get $row predicted_overflow]

    set warn [fir_ai_env AI_USAGE_WARN 60]
    set high [fir_ai_env AI_USAGE_HIGH 80]
    set step [fir_ai_env AI_DENSITY_STEP 0.05]

    set new_density $density
    set routability 0

    if {$usage >= $high || $overflow > 0} {
        set level "high"
        set routability 1
        # Lower the density, but never below the core-utilization limit
        # and never above the density that was requested.
        set new_density [expr {min($density, max($min_density, $density - $step))}]

        if {$new_density < $density} {
            set message "predicted usage ${usage}% (overflow ${overflow}): lowering placement density from [format %.3f $density] to [format %.3f $new_density] and enabling routability-driven placement"
        } else {
            set message "predicted usage ${usage}% (overflow ${overflow}): density cannot be lowered (core utilization limit); enabling routability-driven placement. Enlarge the core (lower utilization) and rerun for a real fix"
        }

    } elseif {$usage >= $warn} {
        set level "caution"
        set routability 1
        set message "predicted usage ${usage}% is above ${warn}%: enabling routability-driven placement, density unchanged"

    } else {
        set level "ok"
        set message "predicted usage ${usage}% is below ${warn}%: no congestion expected, settings unchanged"
    }

    return [dict create \
        level $level \
        message $message \
        density $new_density \
        routability $routability]
}
