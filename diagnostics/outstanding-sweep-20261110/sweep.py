#!/usr/bin/env python3
"""Assessment sweep: render the eight user-marked saved defect views with the
accepted heightmap-checkpoint settings on the current build, then compare
against the pre-fix accepted frames.

Usage:
  python3 sweep.py            # all eight views, RT mode
  python3 sweep.py q3dm4      # a subset (map names)
  Q3_SWEEP_MODE=raster ...    # raster control for lighting isolations
"""
import json, os, sys
from pathlib import Path

R = Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork')
SESSION = 'outstanding-sweep-20261110'
os.environ.setdefault('Q3_CATALYST_APP',
    str(R/'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app'))
os.environ.setdefault('Q3_WINDOW_HELPER',
    '/Users/targus/Movies/Quake3-Overnight-20261013/catalyst-motion-20261014/windows_all')
sys.path.insert(0, str(R/'build/saved-map-materials-20261014'))
from capture_catalyst import run

VIEWS = json.loads((R/'diagnostics/heightmap-checkpoint-20261014/saved-defect-views.json')
                   .read_text())['views']
PREFIX = ('set r_pbrMaterials 1;set r_pbr_displacement_factor 1;'
          'set r_pbr_parallax_scale 0.02;set r_rt_normal_scale 1;'
          'set r_rt_trace_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;'
          'set r_rt_taa 1;set r_rt_denoise 1;set r_rt_debug_view 0;'
          'set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0')

only = set(sys.argv[1:])
mode = os.environ.get('Q3_SWEEP_MODE', 'rt')
suffix = os.environ.get('Q3_SWEEP_SUFFIX', '_sweep1110')
summary = []
for v in VIEWS:
    name = v['map']
    if only and name not in only:
        continue
    pitch, yaw, _ = v['view_angles_pitch_yaw_roll']
    o = v['player_origin']
    direction = 'lookup' if pitch < 0 else 'lookdown'
    view = dict(
        name=f'{name}_sweep',
        map=name,
        pos=[o[0], o[1], o[2], yaw],
        prefix=PREFIX,
        extra=f'cl_pitchspeed {abs(pitch)*2:.6f};+{direction};wait 10;-{direction};',
        environment=dict(Q3_MATCH_PROFILE='metal_1280_25',
                         Q3_RT_REACTIVE_FX='0',
                         Q3_CAPTURE_FRAMES='2',
                         Q3_CAPTURE_START_FRAME='100',
                         Q3_CAPTURE_STRIDE='10'),
    )
    os.environ['Q3_TEST_SOURCE_ID'] = f'sweep1110-{name}'
    try:
        run(view, mode, suffix=suffix)
        summary.append(dict(view=name, ok=True))
    except Exception as e:
        summary.append(dict(view=name, ok=False, error=str(e)))
out = Path(__file__).parent / f'sweep-{mode}-{os.environ.get("Q3_SWEEP_SUFFIX","").lstrip("_")}.json'
out.write_text(json.dumps(dict(mode=mode, suffix=suffix,
                               app=os.environ['Q3_CATALYST_APP'],
                               results=summary), indent=2))
print('SWEEP DONE', out)
