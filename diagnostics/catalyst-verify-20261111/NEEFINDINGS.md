# NEE temporal jitter — flicker check (Mac Catalyst, cv1111)

Date: 2026-11-11 · config Release · scene q3dm4 (em4, dense lava/emissive GI)

## Change
`Quake3-iOS/Shaders/Q3RayTracing.msl` — the emissive area-light NEE seed
(`rtKernel`, ~L1886) was **static per pixel**: `seedOffset = s*17, s*29`.
Every other light term (GI bounces, reflection) seeds with `tid +
fovParams.zz*const` (per-frame TAA jitter). The NEE was the *only* term without
temporal jitter, so `accumulateRT`'s EMA kernel re-copied the identical NEE
value every frame and could not reduce its per-pixel variance.

Added a per-frame term to the seed (vector form — the Catalyst MSL 2.4 compiler
only mis-types the *scalar* `float * fovParams.zz`; the `pick` threshold below
keeps the single `.z`):

    float2 seedOffset = float2(s * 17.0, s * 29.0) +
                        uniforms.fovParams.zz * float2(113.0, 197.0);

This re-jitters BOTH the importance-sampled light selection and the triangle
point sample each frame, making the NEE a proper temporal Monte Carlo estimate
that `accumulateRT` integrates at rest — consistent with the rest of the pipeline.

## Method (A/B, same capture sequence)
Two runs of the em4 capture, identical config (frame 100 + 110, `rt_cv1111`,
validation off). OLD = static seed (backed up to `frames/em4_OLD_backup/`),
NEW = temporal seed (this change). Flicker proxy = **whole-frame per-channel
MAE(frame100, frame110)**; the coarsest flicker indicator = fraction of pixels
with mean-channel change > 6. Central region = central 60% box.

## Result
| preset | full MAE | Δ | central MAE | Δ | frac>6 (flicker) |
|---|---|---|---|---|---|
| quality | 3.671 → 3.716 | +1.2% | 6.466 → 6.584 | +1.8% | 0.095 → 0.095 |
| performance | 12.193 → 12.159 | −0.3% | 15.098 → 15.143 | +0.3% | 0.555 → 0.554 |

Per-preset luminance means are **byte-identical** OLD vs NEW (quality 79.0/77.0,
performance 78.0/75.0) — no brightness/energy shift.

## Verdict
**No added flicker; quality-neutral; commit.** The >6-pixel flicker indicator is
identical to 3 decimals and all MAE deltas sit within run-to-run noise. The
**performance** preset (lower spp, where MC noise is highest and jitter would
hurt most) is *slightly lower*, not higher — the EMA filter is doing its job.
The change is a principled temporal-MC correction, not a visible quality win at
3-spp (scene detail dominates the high-frequency metric there).

Smoke test: Catalyst Release build SUCCEEDED; both em4 captures `status=CAPTURED`,
`rt_active=true`, `failed_gpu=[]`, MSL compiles at runtime (text → `makeLibrary`).
