JOINT AI PLACEMENT ADVISOR (CONGESTION + TIMING)

Contents:
- models/: trained RF and XGBoost models
- model_metrics.csv: saved FIR and systolic model metrics
- joint_recommendations.csv: FIR operating-point recommendations
- tcl_index.csv: index of generated advice files
- tcl_self_test.csv: Tcl validation results
- tcl/: per-design/utilization/clock/derating advice files
- ai_joint_advisor.tcl: Tcl library tested by the self-test cell
- model_config.json: model and workflow configuration

Important:
- Inputs are pre-placement features plus planned utilization and clock period.
- WNS/TNS and congestion are prediction targets, not input features.
- Critical-path delay is derived as clock_period_ns - WNS.
- FIR utilization and place_density are paired in the training data;
  recommendations apply to the observed utilization/density pairing.
- Model metrics must be interpreted according to their validation method.
- Do not describe metrics as grouped design-held-out results unless
  complete designs were held out from each training fold.
- Predictions are not guarantees of timing closure or congestion improvement.
- Validate with actual OpenROAD runs before claiming improvement.
