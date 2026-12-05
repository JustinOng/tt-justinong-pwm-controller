#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run from a LibreLane 3.0.14 environment with the GF180D PDK installed.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${PDK_ROOT:?Set PDK_ROOT to the directory containing gf180mcuD}"
run_dir=${1:-runs/wokwi}
if [[ -e $run_dir ]]; then echo "Refusing to overwrite $run_dir" >&2; exit 1; fi
mkdir -p "$run_dir"
run_dir=$(realpath -m "$run_dir")
common=(--manual-pdk --pdk-root "$PDK_ROOT" --pdk gf180mcuD --run-tag wokwi --force-run-dir "$run_dir"
    -c RUN_KLAYOUT_DRC=true -c RUN_KLAYOUT_XOR=true
    -c GRT_RESIZER_HOLD_SLACK_MARGIN=0.24 -c GRT_RESIZER_SETUP_SLACK_MARGIN=0.2
    -c GRT_DESIGN_REPAIR_MAX_SLEW_PCT=4 -c GRT_DESIGN_REPAIR_MAX_CAP_PCT=3
    -c "KLAYOUT_DRC_RUNSET=$PDK_ROOT/gf180mcuD/libs.tech/klayout/tech/drc/gf180mcu.drc"
    -c 'KLAYOUT_DRC_DEFINES=metal_top 11K metal_level 5LM mim_option B feol true beol true conn_drc true offgrid true run_mode deep')
flow() { librelane "${common[@]}" "$@" src/config_merged.json; }
# Resume each invocation from the latest completed extraction in the same run.
# A failed routing/check step aborts the script rather than using an older state.
flow -T OpenROAD.RCX-5
flow -F OpenROAD.ResizerTimingPostGRT-1 -T OpenROAD.RCX-1 \
    -c PNR_CORNERS=max_ff_n40C_3v60 -c RSZ_CORNERS=max_ff_n40C_3v60 \
    -c "PNR_SDC_FILE=$PWD/src/fast_repair.sdc" \
    -c GRT_RESIZER_SETUP_SLACK_MARGIN=0.12 -c GRT_RESIZER_HOLD_SLACK_MARGIN=0.075
flow -F OpenROAD.RepairDesignPostGRT-4 -T OpenROAD.RCX-5 \
    -c GRT_DESIGN_REPAIR_MAX_SLEW_PCT=2 -c "PNR_SDC_FILE=$PWD/src/tap_fill.sdc"
# Routing can expose a different slow data driver after an ECO. Stop when
# the extracted transition check is clean, not after a presumed pass count.
for pass in 1 2 3 4 5; do
    needs_repair=0
    for rc in min nom max; do
        if REPAIR_FINAL="$run_dir/final" REPAIR_RC=$rc sta -no_splash -exit src/check_repair_slew.tcl; then
            continue
        else
            status=$?
            if ((status != 10)); then exit "$status"; fi
            needs_repair=1
        fi
    done
    if ((needs_repair == 0)); then break; fi
    if ((pass == 5)); then echo "Extracted slew did not close after four local ECOs" >&2; exit 1; fi
    flow -F OpenROAD.RepairDesignPostGRT-4 -T OpenROAD.RCX-5 \
        -c GRT_DESIGN_REPAIR_MAX_SLEW_PCT=3 -c GRT_DESIGN_REPAIR_MAX_CAP_PCT=3 \
        -c "PNR_SDC_FILE=$PWD/src/local_eco.sdc"
done
# TT's generated config selects only three Liberty PVT points. Layer the five
# supplied PVT libraries last without changing the corner used for placement.
librelane "${common[@]}" -F OpenROAD.STAPostPNR src/config_merged.json src/pll_corners.json
