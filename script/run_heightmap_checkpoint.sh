#!/bin/bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export Q3_UPSCALE_QUALITY=native
export Q3_FRAME_INTERPOLATION=off
if [[ -z "${Q3_LAUNCH_COMMAND:-}" ]]; then
    export Q3_LAUNCH_COMMAND='set developer 0;set r_metal_frame_diag 0;set r_pbr_displacement_factor 1;set r_rt_trace_scale 1;set r_pbr_parallax_scale 0.02;set r_rt_normal_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;sensitivity 1;in_joystick 1;timescale 1;fixedtime 0;cl_pitchspeed 120;cl_yawspeed 140;bind i +lookup;bind k +lookdown;cg_draw2D 1;cg_drawGun 1;con_notifytime 0;cg_fov 90;devmap q3dm1;echo Q3_DM1_HEIGHT_CHECK_READY'
fi
exec "$ROOT_DIR/script/build_and_run.sh" "${1:---run}"
