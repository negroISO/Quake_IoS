#!/usr/bin/env python3
"""Catalyst visual + perf verification captures for the RT build.

Renders specific camera views at specific performance presets and captures
the final drawable readback + the Q3_RT window PNG, then verifies the
capture status (RT active, scale matched, no failed GPU frames, validation).
"""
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

# Exact preset cvar lines from Quake3-iOS/Q3PerformancePreset.swift
PRESETS = {
 'balanced':    "set r_rt_mix 0.5;set r_rt_trace_scale 0.5;set r_rt_hdr 0;set r_rt_taa 1;set r_rt_gi_bounces 1;set r_rt_denoise 0;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 2",
 'performance': "set r_rt_mix 0.5;set r_rt_trace_scale 0.25;set r_rt_hdr 0;set r_rt_taa 0;set r_rt_ema_alpha 0.5;set r_rt_gi_bounces 1;set r_rt_denoise 0;set r_rt_shadow_budget 0;set r_rt_bloom 0;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 2",
 'quality':     "set r_rt_mix 1;set r_rt_trace_scale 1;set r_rt_hdr 1;set r_rt_taa 1;set r_rt_gi_bounces 2;set r_rt_denoise 1;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 3",
}
PBR = ("set r_pbrMaterials 1;set r_pbr_displacement_factor 1;set r_pbr_parallax_scale 0.02;"
       "set r_rt_normal_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;"
       "set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0")

def look(pitch, yaw):
    direction = 'lookup' if pitch < 0 else 'lookdown'
    return f'cl_pitchspeed {abs(pitch)*2:.6f};+{direction};wait 10;-{direction};'

# Saved camera positions (x,y,z)
POS = {
 'q3dm17': [2527.57007, 99.752655, 280.125],
 'q3dm4':  [-330.1409, 1122.42126, -231.875],
 'q3dm1':  [-272.1, 384.3, 16.125],
}

# label -> (map, x,y,z, yaw, pitch, preset, extra_cvars)
VIEWS = {
 # Sky verification: look straight up at the sky on the large outdoor q3dm17
 'sky17_quality':     ('q3dm17', 2527.57, 99.75, 280.13, -160, -50, 'quality'),
 'sky17_performance': ('q3dm17', 2527.57, 99.75, 280.13, -160, -50, 'performance'),
 # Emissive GI quality on q3dm4 (lava / glow surfaces)
 'em4_quality':       ('q3dm4', -330.14, 1122.42, -231.88, -45, 3, 'quality'),
 'em4_performance':   ('q3dm4', -330.14, 1122.42, -231.88, -45, 3, 'performance'),
}

def build_view(label):
    mapname, x, y, z, yaw, pitch, preset = VIEWS[label]
    prefix = PRESETS[preset] + ';' + PBR
    if os.environ.get('Q3_CAPTURE_METAL4') == '1':
        prefix = 'set r_metal4 1;' + prefix
    extra = look(pitch, yaw)
    v = dict(
        name=f'{label}_{preset}',
        map=mapname,
        pos=[x, y, z, yaw],
        prefix=prefix,
        extra=extra,
        environment=dict(Q3_MATCH_PROFILE='metal_1280_25',
                         Q3_RT_REACTIVE_FX='0',
                         Q3_CAPTURE_FRAMES='2',
                         Q3_CAPTURE_START_FRAME='100',
                         Q3_CAPTURE_STRIDE='10'),
    )
    os.environ['Q3_TEST_SOURCE_ID'] = f'cv1111-{label}'
    return v

if __name__ == '__main__':
    labels = sys.argv[1:] or list(VIEWS.keys())
    results = {}
    for label in labels:
        v = build_view(label)
        suffix = '_cv1111'
        print(f'--- {label} ({v["map"]} {v["environment"]["Q3_MATCH_PROFILE"]}) ---', flush=True)
        try:
            cc.run(v, 'rt', suffix=suffix)
            m = json.loads((cc.B/'frames'/(v['name']+'_rt'+suffix)/'manifest.json').read_text())
            results[label] = dict(ok=True, status=m.get('status'),
                rt_scale=m.get('rt_trace_scale_observed'),
                rt_active=m.get('rt_overlay_active'),
                failed_gpu=m.get('failed_gpu_frames'),
                pngs=m.get('pngs'), window_cap=bool(m.get('own_windows')))
        except SystemExit as e:
            results[label] = dict(ok=False, code=e.code)
        except Exception as e:
            results[label] = dict(ok=False, error=repr(e))
    out = Path(__file__).parent/'results.json'
    out.write_text(json.dumps(results, indent=2))
    print('RESULTS', json.dumps(results, indent=2))
