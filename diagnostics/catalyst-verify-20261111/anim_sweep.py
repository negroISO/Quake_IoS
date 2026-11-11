#!/usr/bin/env python3
"""Ground-level animation sweep for q3tourney5 (cv1111).

The elevated arena vantage (z~124) was static: animated water/lava/pools are at
floor level. This sweeps a ground-level 360 (4 yaws) plus one steep-down
elevated vantage, fog OFF, raster (r_rt_mix 0), and diffs consecutive
readback frames on an 8x12 cell grid.

Discriminator: per-cell MAE MEDIAN across all consecutive frame-pairs.
Continuous animation (water/lava/turbulence) keeps a cell hot across MOST
pairs -> high median. A one-off pickup/door spike is hot in 1 pair -> low
median. Sustained animated cell = cell median > SUSTAIN (2.0 bytes).
"""
import json, os, sys, statistics, shutil
from pathlib import Path
from PIL import Image

R = Path('/Users/targus/Projects/Quake_IoS_Phase9_Fork')
os.environ.setdefault('Q3_CATALYST_APP',
    str(R/'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app'))
os.environ.setdefault('Q3_WINDOW_HELPER',
    '/Users/targus/Movies/Quake3-Overnight-20261013/catalyst-motion-20261014/windows_all')
os.environ['Q3_TEST_SOURCE_ID'] = 'anim-sweep'   # capture_catalyst reads it at import
sys.path.insert(0, str(R/'build/saved-map-materials-20261014'))
import capture_catalyst as cc

PBR = ("set r_pbrMaterials 1;set r_rt_normal_scale 1;set r_rt_lightmap_scale 1;set r_rt_gi 1;"
       "set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;set r_rt_perf_hud 0;"
       "set r_fogAmount 0;set r_fogDensity 0")

LOOK = 'cl_pitchspeed 8;+lookdown;wait 5;-lookdown;'
LOOK_DOWN = 'cl_pitchspeed 8;+lookdown;wait 11;-lookdown;'
VANTS = [
    ('t5_sw0',   [2042, 2220,  24,  0], LOOK),
    ('t5_sw90',  [2042, 2220,  24,  90], LOOK),
    ('t5_sw180', [2042, 2220,  24, 180], LOOK),
    ('t5_sw270', [2042, 2220,  24, 270], LOOK),
    ('t5_elvdn', [2042, 2220, 124,  0], LOOK_DOWN),
]
SUSTAIN = 2.0
ROWS, COLS = 8, 12

def mae(a, b):
    if a.size != b.size: b = b.resize(a.size, Image.BOX)
    pa = a.load(); pb = b.load(); w, h = a.size
    sx = max(1, w//240); sy = max(1, h//180); tot = 0; n = 0
    for y in range(0, h, sy):
        for x in range(0, w, sx):
            r1,g1,b1 = pa[x,y][:3]; r2,g2,b2 = pb[x,y][:3]
            tot += abs(r1-r2)+abs(g1-g2)+abs(b1-b2); n += 3
    return tot/n if n else 0.0

def grid2(a, b, rows=ROWS, cols=COLS):
    if a.size != b.size: b = b.resize(a.size, Image.BOX)
    w, h = a.size; cw, ch = w//cols, h//rows; g = []
    for r in range(rows):
        row = []
        for c in range(cols):
            ca = a.crop((c*cw, r*ch, min(w,(c+1)*cw), min(h,(r+1)*ch))).convert('L').resize((1,1), Image.BOX)
            cb = b.crop((c*cw, r*ch, min(w,(c+1)*cw), min(h,(r+1)*ch))).convert('L').resize((1,1), Image.BOX)
            row.append(abs(ca.getpixel((0,0)) - cb.getpixel((0,0))))
        g.append(row)
    return g

def analyze(name):
    out = cc.B/'frames'/f'{name}_raster'
    pngs = sorted(out.glob(f'{name}_raster_*_frame_*.png'))
    res = dict(name=name, frames=len(pngs), whole_mae=[], cell_median_max=None,
               sustained_cells=0, top_cells=[])
    if len(pngs) < 2:
        return res
    imgs = [Image.open(p).convert('RGB') for p in pngs]
    whole = [mae(imgs[i], imgs[i+1]) for i in range(len(imgs)-1)]
    pairs = [grid2(imgs[i], imgs[i+1]) for i in range(len(imgs)-1)]
    res['whole_mae'] = [round(x,3) for x in whole]
    res['whole_mae_median'] = round(statistics.median(whole),3)
    # per-cell median across pairs
    cellmed = []
    for r in range(ROWS):
        for c in range(COLS):
            vals = [p[r][c] for p in pairs]
            cellmed.append((r,c,round(statistics.median(vals),2),round(max(vals),2)))
    cellmed.sort(key=lambda t:-t[2])
    res['cell_median_max'] = cellmed[0][2]
    res['sustained_cells'] = sum(1 for t in cellmed if t[2] > SUSTAIN)
    res['top_cells'] = [{'row':t[0],'col':t[1],'median':t[2],'max':t[3]} for t in cellmed[:5]]
    return res

if __name__ == '__main__':
    names = sys.argv[1:] or [v[0] for v in VANTS]
    report = dict(map='q3tourney5', mode='raster (r_rt_mix 0)', sustain_threshold=SUSTAIN, vantages=[])
    for (name, pos, extra) in VANTS:
        if name not in names: continue
        d = cc.B/'frames'/f'{name}_raster'
        if d.exists():
            shutil.rmtree(d)
        view = dict(name=name, map='q3tourney5', pos=pos, prefix=PBR, extra=extra,
                    environment=dict(Q3_MATCH_PROFILE='metal_1280_25', Q3_RT_REACTIVE_FX='0',
                                     Q3_CAPTURE_FRAMES='16', Q3_CAPTURE_START_FRAME='100',
                                     Q3_CAPTURE_STRIDE='5', MTL_DEBUG_LAYER='0'))
        print(f'=== {name} pos={pos} ===', flush=True)
        try:
            cc.run(view, 'raster', validation=False)
        except SystemExit as e:
            print(f'  run() SystemExit {e.code}', flush=True)
        except Exception as e:
            print(f'  run() error {e!r}', flush=True)
        report['vantages'].append(analyze(name))
    R.joinpath('diagnostics/catalyst-verify-20261111/anim_sweep_report.json').write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
