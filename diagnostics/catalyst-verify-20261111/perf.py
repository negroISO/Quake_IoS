#!/usr/bin/env python3
"""Differential RT-kernel cost measurement on Mac Catalyst (cv1111).

For each camera view, runs three configs and diffs the per-frame GPU time:
  raster   — r_rt_mix 0 (pure raster baseline; RT cvars are path-isolated and
             have no effect at mix 0, so this is a fair RT-off reference)
  perf025  — performance preset (r_rt_mix 0.5, trace_scale 0.25)
  quality  — quality preset (r_rt_mix 1.0, trace_scale 1.0)

RT-kernel cost = median(gpu, RT-config) - median(gpu, raster).

Clean release-mode numbers: MTL_DEBUG_LAYER and shader validation are disabled
for every run (the API-validation layer inflates GPU/CPU time). The [MTL-FRAME]
line is still emitted (driven by the launch's `set r_metal_frame_diag 2`).

Usage: perf.py [view ...]   (default: em4 sky17)
"""
import json, os, sys, re, statistics
from pathlib import Path

R = Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork')
os.environ.setdefault('Q3_CATALYST_APP',
    str(R/'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app'))
os.environ.setdefault('Q3_WINDOW_HELPER',
    '/Users/targus/Movies/Quake3-Overnight-20261013/catalyst-motion-20261014/windows_all')
sys.path.insert(0, str(R/'build/saved-map-materials-20261014'))
# capture_catalyst reads Q3_TEST_SOURCE_ID at import; give it a default.
os.environ.setdefault('Q3_TEST_SOURCE_ID','perf-default')
import capture_catalyst as cc

# Exact preset cvar lines (mirror Quake3-iOS/Q3PerformancePreset.swift).
PRESETS = {
 'performance': "set r_rt_mix 0.5;set r_rt_trace_scale 0.25;set r_rt_hdr 0;set r_rt_taa 0;set r_rt_ema_alpha 0.5;set r_rt_gi_bounces 1;set r_rt_denoise 0;set r_rt_shadow_budget 0;set r_rt_bloom 0;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 2",
 'quality':     "set r_rt_mix 1;set r_rt_trace_scale 1;set r_rt_hdr 1;set r_rt_taa 1;set r_rt_gi_bounces 2;set r_rt_denoise 1;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 3",
}
PBR = ("set r_pbrMaterials 1;set r_pbr_displacement_factor 1;set r_pbr_parallax_scale 0.02;"
       "set r_rt_normal_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;"
       "set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0")

def look(pitch, yaw):
    direction = 'lookup' if pitch < 0 else 'lookdown'
    return f'cl_pitchspeed {abs(pitch)*2:.6f};+{direction};wait 10;-{direction};'

# view -> (map, [x, y, z, yaw], pitch)
VIEWS = {
 'em4':   ('q3dm4',  [-330.14, 1122.42, -231.88, -45],  3),
 'sky17': ('q3dm17', [2527.57, 99.75, 280.13, -160],  -50),
}

# config -> (run mode, cvar prefix). mode controls Q3_RT_MIX env baseline.
CONFIGS = {
 'raster':  ('raster', PBR),                        # r_rt_mix 0
 'perf025': ('rt', PRESETS['performance'] + ';' + PBR),
 'quality': ('rt', PRESETS['quality'] + ';' + PBR),
}

FRAME_RE = re.compile(
 r'\[MTL-FRAME\] frame=(\d+) .*?sem=([0-9.]+)ms .*?q3=([0-9.]+)ms '
 r'cpuCommit=([0-9.]+)ms gpu=([0-9.]+)ms completeWall=([0-9.]+)ms .*?spike=(\S+) status=(\d+)')

def harvest(runlog: Path, min_frame=100):
    """Return per-frame MTL-FRAME metrics for valid (status==4) frames >= min_frame."""
    text = runlog.read_text(errors='replace') if runlog.exists() else ''
    out = []
    for m in FRAME_RE.finditer(text):
        frame, sem, q3, cpu, gpu, wall, spike, status = m.groups()
        frame = int(frame)
        if status == '4' and frame >= min_frame:
            out.append(dict(frame=frame, sem=float(sem), q3=float(q3),
                            cpu=float(cpu), gpu=float(gpu), wall=float(wall), spike=spike))
    return out

def stats(rows, key):
    if not rows:
        return None
    vals = [r[key] for r in rows]
    vals_sorted = sorted(vals)
    n = len(vals_sorted)
    return dict(n=n, med=round(statistics.median(vals), 3),
                p5=round(vals_sorted[max(0, int(0.05*n))], 3),
                p95=round(vals_sorted[min(n-1, int(0.95*n))], 3))

def run_view(view_label):
    mapname, pos, pitch = VIEWS[view_label]
    per_cfg = {}
    for cfg, (mode, prefix) in CONFIGS.items():
        os.environ['Q3_TEST_SOURCE_ID'] = f'perf-{view_label}-{cfg}'
        v = dict(
            name=f'{view_label}_{cfg}',
            map=mapname,
            pos=pos,
            prefix=prefix,
            extra=look(pitch, pos[3]),
            environment=dict(Q3_MATCH_PROFILE='metal_1280_25',
                             Q3_RT_REACTIVE_FX='0',
                             Q3_CAPTURE_FRAMES='30',
                             Q3_CAPTURE_START_FRAME='100',
                             Q3_CAPTURE_STRIDE='5',
                             MTL_DEBUG_LAYER='0'),
        )
        print(f'=== {view_label} / {cfg} (mode={mode}) ===', flush=True)
        try:
            cc.run(v, mode, validation=False)
        except SystemExit as e:
            print(f'  run() SystemExit {e.code}', flush=True)
        except Exception as e:
            print(f'  run() error {e!r}', flush=True)
        runlog = cc.B/'frames'/f'{view_label}_{cfg}_{mode}'/'run.log'
        rows = harvest(runlog)
        per_cfg[cfg] = dict(frames=len(rows),
                            gpu=stats(rows, 'gpu'), q3=stats(rows, 'q3'),
                            cpuCommit=stats(rows, 'cpu'), completeWall=stats(rows, 'wall'),
                            sem=stats(rows, 'sem'))
    # RT-kernel cost delta vs raster baseline (per-frame GPU, post-warmup median).
    base = (per_cfg.get('raster') or {}).get('gpu')
    def cost(cfg):
        g = (per_cfg.get(cfg) or {}).get('gpu')
        return None if (not g or not base) else round(g['med'] - base['med'], 3)
    per_cfg['rt_kernel_cost_ms'] = dict(perf025=cost('perf025'), quality=cost('quality'))
    per_cfg['baseline_gpu_ms'] = base['med'] if base else None
    return per_cfg

if __name__ == '__main__':
    views = sys.argv[1:] or ['em4', 'sky17']
    report = {'platform': 'Mac Catalyst', 'binary': os.environ['Q3_CATALYST_APP'],
              'validation': 'off (MTL_DEBUG_LAYER=0, shader validation=0)',
              'post_warmup_min_frame': 100, 'frame_budget_120hz_ms': 8.33,
              'target_rt_kernel_025_scale_ms': 4.0, 'views': {}}
    for v in views:
        if v not in VIEWS:
            print(f'skipping unknown view {v!r}; known: {list(VIEWS)}', flush=True)
            continue
        report['views'][v] = run_view(v)
    out = Path(__file__).parent/'perf_report.json'
    out.write_text(json.dumps(report, indent=2))
    # Compact human summary.
    print('\n================ RT-KERNEL COST SUMMARY ================')
    for v, per in report['views'].items():
        b = per.get('baseline_gpu_ms')
        c = per.get('rt_kernel_cost_ms') or {}
        print(f'{v}: raster GPU med={b} ms | RT@0.25 +{c.get("perf025")} ms | '
              f'RT@1.0 +{c.get("quality")} ms')
        for cfg in ('raster', 'perf025', 'quality'):
            p = per.get(cfg) or {}
            g = p.get('gpu') or {}
            print(f'   {cfg:8s} frames={p.get("frames"):>4} '
                  f'gpu med/p5/p95={g.get("med")}/{g.get("p5")}/{g.get("p95")} ms '
                  f'completeWall med={(p.get("completeWall") or {}).get("med")} ms')
    print(f'\nreport -> {out}')
