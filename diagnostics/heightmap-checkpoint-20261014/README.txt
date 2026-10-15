User-accepted Mac Catalyst heightmap checkpoint — 2026-10-14

This preserves the renderer source that was running when the user confirmed
heightmaps were working well and requested a push before further fixes.
No tile/animation fixes are included in this checkpoint.

Run: ./script/run_heightmap_checkpoint.sh
Build only: ./script/run_heightmap_checkpoint.sh --build-only
The preset restores authored displacement factor 1, parallax enabled (0.02
legacy fallback), normal maps 1, trace scale 1, native upscale, FI off, the
accepted lightmap/GI settings, and launches q3dm1. Source defaults deliberately
retain authored displacement as opt-in. Q3_LAUNCH_COMMAND may override map/view.

Includes authored material-depth propagation and asymmetric POM neutral plane,
the existing motion-vector jitter correction, and the local build/run entrypoint.
Source diff matched the running launch snapshot byte-for-byte. Executable hash
matched the launch record. checkpoint.json records source/binary hashes and the
launch settings. Game PK3/PBR assets remain local and are not uploaded here;
restore the existing asset set before building a fresh checkout.

Validation already completed for this exact renderer: Catalyst build; C material
loader tests including real wall materials; actual MSL POM helper GPU tests;
seven accepted API+shader-validated q3tourney5/q3dm1 runs (14 completed captured
GPU frames). User accepted the q3tourney5 result, then inspected other maps.
Local evidence: build/t5-authored-depth-20261014/RESULT.txt and frames/.
This is an accepted heightmap checkpoint, not a claim of global visual parity.

saved-defect-views.json preserves eight user-marked locations for the next
investigation. Player origin differs from camera eye by view height. Angles
are pitch,yaw,roll. A later request labeled q3dm4 was actually q3dm2, verified
from live cgs.mapname; both locations are retained separately.
