# Catalyst RT-kernel cost — differential measurement (cv1111)

Release-mode (validation off) per-frame GPU cost of the RT pass, measured by
differencing a `r_rt_mix 0` raster baseline against the RT presets on the same
map + camera. RT cvars are path-isolated (no effect at mix 0), so the raster
baseline is a fair RT-off reference. Numbers are the **post-warmup median**
(`[MTL-FRAME]` frames >= 100, status==4), so they exclude map-load and
first-frame spikes. See `perf.py` (harness) + `perf_report.json` (raw).

## Results

| view | map (scene) | raster GPU | RT @ 0.25 | total @ 0.25 | RT @ 1.0 | total @ 1.0 |
|------|-------------|-----------:|----------:|-------------:|---------:|------------:|
| em4   | q3dm4 (dense lava/GI) | 0.96 ms | **+2.83 ms** | 3.79 ms | +24.6 ms | 25.56 ms |
| sky17 | q3dm17 (big outdoor)  | 0.46 ms | **+1.17 ms** | 1.63 ms | +9.95 ms | 10.41 ms |

120 Hz frame budget = 8.33 ms; RT-kernel target @ 0.25 scale = 4.0 ms.

## Verdict

- **Performance preset (0.25 scale) MEETS the 120 Hz target on both maps.**
  RT adds 1.17–2.83 ms; total frame GPU is 1.6–3.8 ms, well under 8.33 ms. The
  0.25-scale performance preset is validated for 120 Hz on Catalyst.
- **Quality preset (1.0 scale) is capture-only** (RT adds ~10–25 ms → 13–20 FPS
  RT contribution). Not viable for real-time at full scale; keep it for high
  quality stills.
- The raster baseline is < 1 ms on this Mac (Q3 is a simple 1999 raster scene),
  so when RT is on, the RT pass is effectively the *entire* GPU cost.

## Key insight — validation was inflating the earlier numbers

The validation-**on** visual captures (this same turn) reported ~8–10 ms (perf)
and ~75–79 ms (quality) total GPU with a 3-slot semaphore stall (inflight
3/3/2, sem 57–66 ms). Turning off `MTL_DEBUG_LAYER` + shader validation drops
quality to ~25 ms and removes the fence stall (inflight 1/1/0, sem 0.00 ms).
**Metal API-validation overhead, not the RT kernel, was the dominant term in the
earlier "77 ms quality" figure.** For any real perf number on Catalyst, measure
with validation off; reserve validation-on runs for correctness, not timing.
