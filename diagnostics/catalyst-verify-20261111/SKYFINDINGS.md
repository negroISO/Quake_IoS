# Sky Fix Visual Confirm — q3dm17 (Mac Catalyst, cv1111)

Date: 2026-11-11 · HEAD `277a9700` · config Release · vantage q3dm17
`[2527.57,99.75,280.13]` yaw -160 pitch -50 (look up at the sky)

## Verdict
**Blue-blocky sky bug (`ca014e72`) CONFIRMED fixed.** The skybox renders as a
smooth vertical gradient with no blue dominance, no block pattern, and is
temporally stable. It passes visual acceptance.
**Secondary (separate, not the blue-blocky bug):** the sky pass contributes no
HDR luminance, so in `r_rt_hdr 1` (quality) a dark skybox tone-maps to flat black.

## Method
`capture.py sky17_quality sky17_performance` (both `status=CAPTURED`, `rt_active`
true, `failed_gpu=[]`). PIL band/gradient/blockiness analysis of the sky region
(top ~45-55%); `view_image` is unavailable so structure is measured, not eyeballed.

## Result — LDR / performance preset (r_rt_hdr 0, the visible render)
- 8-band vertical brightness profile (top→bottom):
  `24.5 14.7 8.2 3.8 1.2 0.4 5.4 1.0` — smooth sky gradient falling to the
  horizon, ground bump at band 6. 7/8 bands non-zero.
- blue_dom ≈ 0 (slightly warm R>G>B, **not** blue).
- high-freq detail 0.98 (smooth; a low-res block texture would be far higher).
- sky tempMAE(frame100,110) 0.377 — stable, not flickering.

## Secondary finding — HDR sky luminance (quality preset)
Quality 8-band profile: `0 0 0 0 0 0 4.5 0.1`. The sky (bands 0-5) is flat 0
while the **dimmer** ground (band 6) survives at 4.5 — i.e. the *brighter* sky is
crushed while the dimmer ground is kept, the opposite of what an exposure model
predicts. ⇒ the sky pass is not writing HDR luminance; after tone-map a dark
skybox becomes black. LDR (performance) renders the same skybox correctly. This
is a distinct RT/sky/HDR pipeline item (sky pass HDR contribution), not the
addressing-based blue-blocky artifact — candidate for a later stage.

## Confirm
Blue-blocky artifact gone; sky is a proper stable gradient. **Confirmed.**
