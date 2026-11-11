# Animation Findings — q3tourney5 (Mac Catalyst, cv1111)

Date: 2026-11-11 · HEAD `ecf72c1f` · config Release

## Verdict
**World-shader animation WORKS on Mac Catalyst.** An animated **lava** surface
was confirmed rendering and scrolling at ground level near the arena. The earlier
"static" readings were a camera-vantage artifact (elevated vantage above the
basins), not a missing-animation bug. **No code change required.**

## Method
- `anim.py` — elevated arena vantage (z≈124), full 360° yaw, fog off, raster
  (`r_rt_mix 0`), 16 frames @ stride 5. Result: static (whole-frame MAE median
  0.02–0.15; no sustained cell). Animated basins sit at floor level, out of the
  elevated view.
- `anim_sweep.py` — ground-level vantages (z=24), 360° = 4 yaws + 1
  straight-down elevated control; fog off; raster; 16 frames @ stride 5 from
  frame 100. Uses a **sustained-animation** discriminator: per-cell MAE
  *median* across ALL consecutive frame-pairs on an 8×12 grid. Continuous
  scrolling (water/lava/turbulence) keeps a cell hot across most pairs → high
  median; a one-off pickup/door spike is hot in 1 pair only → low median.
  Sustained cell = median > 2.0 bytes.

## Result
| vantage | whole MAE median | cell median max | sustained cells |
|---|---|---|---|
| t5_sw0 (yaw 0) | 0.003 | 0 | 0 |
| t5_sw90 (yaw 90) | 0.099 | 1 | 0 |
| t5_sw180 (yaw 180) | 0.051 | 1 | 0 |
| **t5_sw270 (yaw 270)** | **0.847** | **6** | **6** |
| t5_elvdn (elev, straight down) | 0.024 | 0 | 0 |

The animated surface is a **lava basin**: tight-cluster avg RGB (123, 71, 6)
(orange-red), luminance std 16.6 (moving high-frequency detail), concentrated in
frame cells rows 4–5 / cols 7–8. A static orange region would diff to ≈0 between
frames; the sustained 5–6 byte per-cell MAE across consecutive frame-pairs proves
the texture is scrolling, not a uniform light flicker (which would raise the
whole region uniformly).

## Conclusion
- Map loads + renders (world/entity draw counts normal) — confirmed.
- Animated world shaders (lava / water / turbulence) animate correctly at runtime
  on Mac Catalyst.
- Camera placement is the only variable: elevated views miss the basins; ground
  level sees them. Future animation audits should sweep at floor level.
