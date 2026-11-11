#!/usr/bin/env python3
"""One-off RT lightmap debug-view capture (r_rt_debug_view 2 = raw sampled lightmap).
Verifies the RT lightmap is present and correctly UV-routed on q3dm4."""
import json, os, sys
from pathlib import Path
R = Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork')
os.environ.setdefault('Q3_CATALYST_APP',
    str(R/'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app'))
os.environ.setdefault('Q3_WINDOW_HELPER',
    '/Users/targus/Movies/Quake3-Overnight-20261013/catalyst-motion-20261014/windows_all')
sys.path.insert(0, str(R/'build/saved-map-materials-20261014'))
os.environ.setdefault('Q3_TEST_SOURCE_ID','cv1111-default')
import capture_catalyst as cc
PRESET = "set r_rt_mix 1;set r_rt_trace_scale 1;set r_rt_hdr 1;set r_rt_taa 1;set r_rt_gi_bounces 2;set r_rt_denoise 1;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 3"
PBR = ("set r_pbrMaterials 1;set r_pbr_displacement_factor 1;set r_pbr_parallax_scale 0.02;"
       "set r_rt_normal_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;"
       "set r_rt_debug_view 2;set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0")
def look(pitch, yaw):
    direction = 'lookup' if pitch < 0 else 'lookdown'
    return f'cl_pitchspeed {abs(pitch)*2:.6f};+{direction};wait 10;-{direction};'
# q3dm4 em4 vantage (indoor, lit) -- raw lightmap debug view
v = dict(name='lm4_quality', map='q3dm4', pos=[-330.14,1122.42,-231.88,-45],
         prefix=PRESET+';'+PBR, extra=look(3,-45),
         environment=dict(Q3_MATCH_PROFILE='metal_1280_25', Q3_RT_REACTIVE_FX='0',
                          Q3_CAPTURE_FRAMES='2', Q3_CAPTURE_START_FRAME='100', Q3_CAPTURE_STRIDE='10'))
os.environ['Q3_TEST_SOURCE_ID']='cv1111-lm4_quality'
cc.run(v,'rt',suffix='_cv1111')
m = json.loads((cc.B/'frames'/(v['name']+'_rt_cv1111')/'manifest.json').read_text())
print('LM4', {k:m.get(k) for k in ('status','rt_overlay_active','failed_gpu_frames')})
