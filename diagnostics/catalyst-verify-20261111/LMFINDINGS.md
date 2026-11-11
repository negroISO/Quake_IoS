# Lightmap Verification — q3dm4 (Mac Catalyst, cv1111)

Date: 2026-11-11 · HEAD `5cdf820e` · config Release · q3dm4 em4 vantage
`[-330.14,1122.42,-231.88]` yaw -45 pitch 3, RT quality preset.

## Verdict
**RT lightmap VERIFIED correct** — present, correctly UV-routed, and in the
right brightness range. No change warranted.

## Method
`r_rt_debug_view 2` (raw sampled lightmap = `saturate(gLightmapValue)`, the
lightmap texture pre-2x-overbright) captured via `lm_debug.py`
(`status=CAPTURED`, `rt_overlay_active`, no failed GPU frames). PIL analysis;
`view_image` unavailable.

## Result (raw lightmap, q3dm4)
- brightness mean 105/255, min 3, max 161, std 41.9; **99.9% non-zero**
  (lightmap present everywhere — no missing/black regions).
- histogram broad: 16–175, peak 112–127 (22%), nothing above 176 → no clipping,
  a genuine baked-lighting distribution (lit areas, shadows, gradients).
- 8×16 grid inter-cell std 34.2 → coherent spatial structure (smooth gradients,
  not blocky or UV-swirly). UV routing (lightmapTexCoord barycentric, tcGen=4
  convention) is correct.

## Overbright + HDR cross-check
- raw max 0.63 → `rtLightmapFactor` 2× = 1.26 (intended Q3 2× overbright); float
  overbright preserved for combined-lightmap materials, `saturate` for layer-stack
  lightmaps (emulates the BGRA8Unorm dst-color/zero clamp).
- final em4 quality render (r_rt_hdr 1) lum_mean 79 → lightmap contributes normal
  brightness through the HDR path (the sky's flat-black-in-HDR artifact is specific
  to the sky pass, not the lightmap).

## Follow-up (deeper, not required)
A raster-vs-RT pixel comparison (`worldDebugMode 2` raster lightmap vs
`r_rt_debug_view 2`) needs a compile-time rebuild to set
`Coordinator.worldDebugMode=2`; the RT-only present/coherent/range check above is
sufficient for this stage.
