#!/bin/bash
# Revisit a user-marked material defect with the accepted heightmap settings.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VIEW_MAP="${1:-q3tourney3}"
export Q3_LAUNCH_COMMAND
Q3_LAUNCH_COMMAND="$(python3 - "$ROOT_DIR" "$VIEW_MAP" <<'PY'
import json, sys
from pathlib import Path
root, name = Path(sys.argv[1]), sys.argv[2]
views = json.loads((root/'diagnostics/heightmap-checkpoint-20261014/saved-defect-views.json').read_text())['views']
view = next((v for v in views if v['map'] == name), None)
if view is None:
    sys.exit('Unknown saved view. Choose: ' + ', '.join(v['map'] for v in views))
pitch, yaw, _ = view['view_angles_pitch_yaw_roll']
direction = 'lookup' if pitch < 0 else 'lookdown'
cmd = ('set developer 0;set r_metal_frame_diag 0;set r_pbrMaterials 1;'
       'set r_pbr_displacement_factor 1;set r_pbr_parallax_scale 0.02;'
       'set r_rt_normal_scale 1;set r_rt_trace_scale 1;set r_rt_lightmap_scale 1;'
       'set r_rt_gi 1;set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;'
       'set r_rt_taa 1;set r_rt_denoise 1;'
       'sensitivity 0;in_joystick 0;fixedtime 50;timescale 1;'
       'cg_draw2D 1;cg_drawGun 1;con_notifytime 0;cg_fov 90;'
       'devmap '+name+';wait 20;noclip;wait 2;setviewpos '+
       ' '.join(map(str, view['player_origin']+[yaw]))+';'
       'cl_pitchspeed '+str(abs(pitch)*2)+';+'+direction+';wait 10;-'+direction+';'
       'fixedtime 0;cl_pitchspeed 120;cl_yawspeed 140;sensitivity 1;in_joystick 1;'
       'bind i +lookup;bind k +lookdown;viewpos;echo Q3_SAVED_VIEW_READY')
assert len((cmd+'\n').encode()) <= 1022
print(cmd)
PY
)"
exec "$ROOT_DIR/script/run_heightmap_checkpoint.sh" --run
