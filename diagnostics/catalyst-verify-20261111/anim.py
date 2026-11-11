#!/usr/bin/env python3
"""Animation audit for q3tourney5 (cv1111).

Loads tourney5 at a fixed camera, captures a time sequence of final-drawable
readbacks (raster, r_rt_mix 0 — world-shader animation is independent of RT and
raster frames are un-softened), then diffs consecutive frames to detect motion.

Report:
  - whole-frame MAE between consecutive frames (bytes, 0-255 scale).
  - a coarse grid of per-cell MAE to localize WHERE motion is.
  - world/entity draw counts (map + models actually rendering).

A map that animates (water / lava / tcMod scrolling) shows whole-frame MAE
clearly > 0 with motion concentrated in the expected animated regions. A
frozen map shows ~0 everywhere.

Usage: anim.py
"""
import json, os, sys, re, statistics
from pathlib import Path
from PIL import Image

R = Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork')
os.environ.setdefault('Q3_CATALYST_APP',
    str(R/'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app'))
os.environ.setdefault('Q3_WINDOW_HELPER',
    '/Users/targus/Movies/Quake3-Overnight-20261013/catalyst-motion-20261014/windows_all')
os.environ.setdefault('Q3_TEST_SOURCE_ID','anim-default')
sys.path.insert(0, str(R/'build/saved-map-materials-20261014'))
import capture_catalyst as cc

PBR = ("set r_pbrMaterials 1;set r_pbr_displacement_factor 1;set r_pbr_parallax_scale 0.02;"
       "set r_rt_normal_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;"
       "set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0")
# Fog clears the uniform warm fill so animated surfaces (water/lava/turbulence)
# are actually visible to the frame-diff. tourney5 has heavy atmospheric fog.
PBR += ";set r_fogAmount 0;set r_fogDensity 0"

# tourney5 camera: high-authored arena position, level look across the arena
# (fog off) so animated water/lava/pickups are in frame, not a fog fill.
VIEW = dict(
    name='t5_anim',
    map='q3tourney5',
    pos=[2042.4, 2220.3, 124.1, 170.8],
    prefix=PBR,                     # r_rt_mix 0 -> raster (mode below)
    extra='cl_pitchspeed 8.0;+lookdown;wait 10;-lookdown;',
    environment=dict(Q3_MATCH_PROFILE='metal_1280_25',
                     Q3_RT_REACTIVE_FX='0',
                     Q3_CAPTURE_FRAMES='16',
                     Q3_CAPTURE_START_FRAME='100',
                     Q3_CAPTURE_STRIDE='5',
                     MTL_DEBUG_LAYER='0'),
)

def mae(a: Image.Image, b: Image.Image):
    """Mean absolute byte difference between two same-size RGB images."""
    if a.size != b.size:
        b = b.resize(a.size, Image.BOX)
    pa = a.load(); pb = b.load()
    w, h = a.size
    total = 0
    # stride-sample to bound cost; exact enough for a motion verdict
    sx = max(1, w // 240); sy = max(1, h // 180)
    n = 0
    for y in range(0, h, sy):
        for x in range(0, w, sx):
            r1, g1, b1 = pa[x, y][:3]; r2, g2, b2 = pb[x, y][:3]
            total += abs(r1-r2) + abs(g1-g2) + abs(b1-b2); n += 3
    return total / n if n else 0.0

def grid_mae(a: Image.Image, b: Image.Image, rows=8, cols=12):
    if a.size != b.size:
        b = b.resize(a.size, Image.BOX)
    w, h = a.size
    cw, ch = w // cols, h // rows
    cells = []
    for r in range(rows):
        for c in range(cols):
            ca = a.crop((c*cw, r*ch, min(w,(c+1)*cw), min(h,(r+1)*ch))).convert('L').resize((1,1), Image.BOX)
            cb = b.crop((c*cw, r*ch, min(w,(c+1)*cw), min(h,(r+1)*ch))).convert('L').resize((1,1), Image.BOX)
            cells.append(abs(ca.getpixel((0,0)) - cb.getpixel((0,0))))
    return cells

if __name__ == '__main__':
    os.environ['Q3_TEST_SOURCE_ID'] = 'anim-t5'
    print(f'=== capturing tourney5 animation sequence (16 frames, stride 5) ===', flush=True)
    try:
        cc.run(VIEW, 'raster', validation=False)
    except SystemExit as e:
        print(f'run() SystemExit {e.code}', flush=True)
    except Exception as e:
        print(f'run() error {e!r}', flush=True)
    out = cc.B/'frames'/'t5_anim_raster'
    # PNGs are named with the module-level IDENT (anim-default), not the per-run id.
    pngs = sorted(out.glob('t5_anim_raster_*_frame_*.png'))
    print(f'captured {len(pngs)} PNGs', flush=True)
    report = dict(map='q3tourney5', mode='raster (r_rt_mix 0)',
                  frames_captured=len(pngs),
                  draw_counts=None, whole_frame_mae=[], cell_grid_max=None)
    # draw counts from run.log
    text = (out/'run.log').read_text(errors='replace')
    wc = re.findall(r'\bworld=(\d+)', text); ec = re.findall(r'\bentity=(\d+)', text)
    if wc: report['draw_counts'] = dict(world=max(int(x) for x in wc), entity=max(int(x) for x in ec))
    report['rt_pipeline_ready'] = '[RT] rtKernel pipeline ready' in text
    if len(pngs) >= 2:
        imgs = [Image.open(p).convert('RGB') for p in pngs]
        whole = []
        allcells = []
        for i in range(len(imgs)-1):
            m = mae(imgs[i], imgs[i+1])
            whole.append(round(m, 3))
            allcells.extend(grid_mae(imgs[i], imgs[i+1]))
        report['whole_frame_mae'] = whole
        report['whole_frame_mae_median'] = round(statistics.median(whole), 3)
        report['cell_grid_max'] = max(allcells) if allcells else None
        report['cell_grid_median'] = round(statistics.median(allcells), 3)
        animated = statistics.median(whole) > 1.0
        report['map_animates'] = bool(animated)
    out.parent.parent.joinpath('anim_report.json').write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
