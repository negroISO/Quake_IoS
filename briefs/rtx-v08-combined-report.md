# RTX 0.8 combined material prototype

Worktree: ~/Documents/Skydive/quake3-v08-combined-20261229, branch skydive/rtx-v08-combined-20261229 at 67ad3be. This is an isolated diagnostic prototype, not a complete remaster.

Scope: blocks15 authored height and normal; pitted_rust2 authored height and 0.02 displacement range; iron01_c2 authored metallic map, retaining the prior constant fallback. Unrelated material rows are preserved. The prior source trees were not modified. The tracked patch is combined-materials-diagnostic.patch; the four DDS assets are ignored and not included in that patch.

Validation so far: all three patches applied cleanly; parsed JSON equals the baseline plus the six candidate hash/name rows. Each hash/name C lookup resolves readable assets and the alias/fallback test passes. The four selected DDS files byte-match the independently audited candidate inputs; 14 copied pk3s compared without mismatch. See the three individual diagnostic reports for provenance and A/B limitations.

Open: integrated runtime and package check, actual iOS device memory/performance, GPU sampling, more angles/maps, and a qualitative RTX 0.8 comparison. Remaining remastered materials, lights, models and animation are not integrated by this prototype. Do not infer parity or release readiness.

Catalyst Release build succeeded with signing disabled. Packaged JSON and all four candidate DDS byte-compare to the combined worktree; the executable is arm64. This verifies compilation and packaging, not iOS execution or device acceptance.

Combined Catalyst runtime diagnostics: an ad-hoc-signed unique-ID copy of the unsigned Release build passed strict codesign verification. q3dm1 and q3dm3 ran with Metal API/shader validation, profile metal_1280_25, RT mix/trace scale/denoise/TAA/reflections set and queried as 1, roughness max 0.45, unlimited texture budget, and parallax scale 0.02. Frame 180 was captured after view-ready at 1280x960 in each run. q3dm1 loaded pitted_rust2 height at 3840x3840 (handle 99) and blocks15 normal/height at 4096x4096 (handle 98). q3dm3 loaded iron01_c2 metallic at 2048x2048 (handle 111). A limited error/assertion search found the shared MetalFX ANE assertion fallback to legacy denoise. These runs exercise the combined prototype but do not prove GPU sampling, RTX 0.8 visual parity, device performance, or release readiness. Logs: combined-dm1.log and combined-dm3.log; captures in the org.skydive.Q3V08Combined sandbox diag folders. Both processes terminated after capture.

Combined generic iOS Release build succeeded with CODE_SIGNING_ALLOWED=NO (xcodebuild-exit=0). The arm64 Mach-O, packaged JSON and four selected DDS were checked; JSON and DDS byte-compare to the combined worktree at Q3_RT.app/baseq3/pbr. An initial comparison against a nonexistent Resources/baseq3/pbr path failed; the corrected package-root comparison passed. This is compile/package evidence only, not an installation or device test. Diagnostic frame copies: combined-q3dm1-frame180.tga and combined-q3dm3-frame180.tga in this staging folder.

Snapshot note: The repository ignores the four candidate DDS assets. They are not included in this Git snapshot; their local paths and SHA-256 hashes are in rtx-v08-candidate-sha256.txt. The local combined worktree retains them. This branch is a WIP checkpoint, not promotion or acceptance.
