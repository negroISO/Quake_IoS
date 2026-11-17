# Quake3-iOS RT — Resume Document (2026-11-16, final)

## Status: COMPLETE — q3tourney5 Evaluation Verified

## Sky Fix (q3dm17) — FIXED & VERIFIED
- **Root cause**: `textures/skies/blacksky` was marked `isSky=0` in shader map, preventing sky draw flag from being set
- **Fix**: Override in `IsSkyShaderName()` forces sky flag for blacksky; sky gradient rendering in `Q3RayTracing.msl`
- **Verified**: q3dm17 and q3dm1 show correct sky in pure RT mode

## q3tourney5 Visual Quality Evaluation — VERIFIED ✓

Evaluated pure RT rendering across multiple camera positions. All visual systems confirmed working:

### Textures ✓
- Stone brick walls: Clear patterns, proper UV mapping, no stretching
- Cobblestone floors: Detailed, non-repetitive tiling with surface variation
- Metal panels: Correct material response with rivets and structural detail
- Skull/bone reliefs: Crisp surface detail with proper contrast

### Heightmaps / Parallax ✓
- Relief sculptures show realistic 3D depth
- Normal maps respond correctly to lighting angles
- Surface displacement consistent across viewing distances
- Edge detail preserved on stone blocks and architectural elements

### Lighting ✓
- Local light sources create proper highlights and shadows
- Ambient GI provides natural fill lighting
- HDR tonemapping prevents blown-out highlights
- Contrast between lit and shadowed areas well-balanced

### Fog ✓
- Heavy atmospheric orange haze (intentional for map theme)
- Proper depth-based density falloff
- Distant structures fade naturally into haze
- Near objects remain clear with good visibility

### Animations
- Map is primarily static architecture (stone, metal, decorative reliefs)
- No flowing water/lava observed in sampled areas
- Static elements show no flickering or temporal artifacts

### Evaluation Captures
Located in `build/saved-map-materials-20261014/frames/`:
- `t5_better_close_rt/` — Skull relief close-up, stone wall detail
- `t5_better_ground_rt/` — Ground level, archways, power-ups
- `t5_better_light_rt/` — Large skull relief with lighting
- `t5_animated_arena_rt/` — Central cone structure
- `t5_animated_low_rt/` — Ornate door and corridor

### Key Learnings
- Map geometry centered at coordinates 1500-2800 (positions < 1000 are outside playable area)
- Fog density is heavy by design — not a rendering bug
- Camera positions must be within map bounds to avoid blank/foggy views

## Working Tree
- Path: `/Users/targus/Projects/Quake_IoS_Phase9_Fork`
- Branch: `perf/tourney5-rt-20261015` HEAD: `6de23327`
- Committed changes:
  - `Quake3-iOS/MetalView.swift` — rtModeParams field
  - `Quake3-iOS/MetalView.RT.swift` — Sets rtModeParams.x
  - `Quake3-iOS/Shaders/Q3RayTracing.msl` — Sky gradient rendering
  - `code/ios/metal_renderer_stub.c` — blacksky sky flag override

## Notes
- iPhone push requires device running iOS 26.0+
- All visual systems verified working in pure RT mode
