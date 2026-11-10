import SwiftUI
import Foundation
import MetalKit
import ImageIO
#if canImport(MetalFX)
import MetalFX
#endif
import GameController
import QuartzCore
import simd

/// Runtime output pixel target for the active iOS/iPadOS screen.
///
/// Keep boot-time Q3 `r_customwidth/height` and MTKView drawableSize in the
/// same coordinate system. `nativeBounds` can describe the physical panel while
/// SwiftUI/MTKView are using a different logical screen (iPad/OLED/external
/// display), which crops the 2D menu/HUD. `bounds * nativeScale` tracks the
/// actual UIKit screen and is normalized to landscape.
@MainActor
func Q3MetalOutputTargetSize(screen: UIScreen? = nil) -> CGSize {
    // Offline exports have an explicit pixel target independent of the Mac window.
    if ProcessInfo.processInfo.environment["Q3_OFFLINE_DIR"] != nil,
       let w = Int(ProcessInfo.processInfo.environment["Q3_OFFLINE_WIDTH"] ?? ""),
       let h = Int(ProcessInfo.processInfo.environment["Q3_OFFLINE_HEIGHT"] ?? ""),
       (1...8192).contains(w), (1...8192).contains(h) {
        return CGSize(width: w, height: h)
    }
    // The boot path, initial drawable and resize callback must honor the same
    // explicit capture geometry, regardless of UIKit window/screen dimensions.
    switch ProcessInfo.processInfo.environment["Q3_MATCH_PROFILE"] {
    case "metal_1280_25": return CGSize(width: 1280, height: 960)
    case "metal_960_25": return CGSize(width: 960, height: 444)
    case "native_ipad_25":
        let size = (screen ?? UIScreen.main).nativeBounds.size
        return CGSize(width: max(size.width, size.height), height: min(size.width, size.height))
    default: break
    }
    #if targetEnvironment(macCatalyst)
    // On Catalyst, UIScreen describes the whole macOS display while the app
    // can live in an arbitrarily sized UIKit window. Deriving the drawable from
    // UIScreen therefore renders a 3456x2234 image into the default 4:3 window,
    // non-uniformly compressing every entity silhouette. Use the actual key
    // window's pixel bounds when the scene is available; keep the display-sized
    // fallback only for pre-window startup paths.
    if let window = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .compactMap(\.keyWindow)
        .first {
        let scale = window.screen.nativeScale > 0 ? window.screen.nativeScale : window.screen.scale
        let px = CGSize(width: window.bounds.width * scale,
                        height: window.bounds.height * scale)
        let w = max(1, floor(max(px.width, px.height)))
        let h = max(1, floor(min(px.width, px.height)))
        return CGSize(width: w, height: h)
    }
    #endif
    let screen = screen ?? UIScreen.main
    let scale = screen.nativeScale > 0 ? screen.nativeScale : screen.scale
    let px = CGSize(width: screen.bounds.width * scale,
                    height: screen.bounds.height * scale)
    let w = max(1, floor(max(px.width, px.height)))
    let h = max(1, floor(min(px.width, px.height)))
    return CGSize(width: w, height: h)
}

/// MetalFX upscale quality picker. Persists via UserDefaults; the launcher
/// menu sets it before Quake3_Init runs. C-side cmdline picks up the input
/// render resolution via Q3_SetRenderResolution; Coordinator creates an
/// offscreen RT at that size and uses MTLFXSpatialScaler to upscale to the
/// drawable each frame. Native quality bypasses the RT — Q3 renders direct
/// to the drawable as before (no MetalFX overhead).
enum Q3UpscaleQuality: String, CaseIterable {
    case native = "native"
    case high = "high"
    case medium = "medium"
    case low = "low"

    static let userDefaultsKey = "q3_upscale_quality"

    static var current: Q3UpscaleQuality {
        // Env var override (terminal capture workflow, e.g.
        // `xcrun devicectl ... --environment-variables {"Q3_UPSCALE_QUALITY":"medium"}`).
        // Takes precedence over UserDefaults so scripts/iphone_q3_avi.sh
        // can record one .mov per quality without tapping the picker.
        if let envRaw = ProcessInfo.processInfo.environment["Q3_UPSCALE_QUALITY"]?.lowercased(),
           let envQ = Q3UpscaleQuality(rawValue: envRaw) {
            NSLog("[Q3-UPSCALE] using env var Q3_UPSCALE_QUALITY=%@", envRaw)
            return envQ
        }
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? "native"
        return Q3UpscaleQuality(rawValue: raw) ?? .native
    }

    static func save(_ q: Q3UpscaleQuality) {
        UserDefaults.standard.set(q.rawValue, forKey: userDefaultsKey)
        UserDefaults.standard.synchronize()
    }

    var label: String {
        switch self {
        case .native: return "Native"
        case .high:   return "High"
        case .medium: return "Medium"
        case .low:    return "Low"
        }
    }

    /// Compute Q3's render-input dimensions given the drawable's output
    /// target dimensions (the existing iPhone/iPad lock — typically
    /// 1920×888 on iPhone, 2560×1920 on iPad).
    func renderSize(forOutput out: CGSize) -> CGSize {
        switch self {
        case .native:
            return out
        case .high:
            return CGSize(width: floor(out.width * 0.75),
                          height: floor(out.height * 0.75))
        case .medium:
            return CGSize(width: floor(out.width * 0.5),
                          height: floor(out.height * 0.5))
        case .low:
            // 480 vertical px (480p), preserve aspect for width.
            let h: CGFloat = 480
            let aspect = (out.height > 0) ? out.width / out.height : 16.0 / 9.0
            return CGSize(width: floor(h * aspect), height: h)
        }
    }

    /// One-line summary suitable for the launcher row subtitle.
    func subtitle(forOutput out: CGSize) -> String {
        let r = renderSize(forOutput: out)
        switch self {
        case .native:
            return "Render at \(Int(r.width))×\(Int(r.height)) — no upscale"
        default:
            return "Render at \(Int(r.width))×\(Int(r.height)) → MetalFX upscale to \(Int(out.width))×\(Int(out.height))"
        }
    }
}

/// MetalFX frame interpolation toggle. When .on, Stage23 creates an
/// MTLFXFrameInterpolator for the RT/native path, inserts one synthesized
/// frame between real rendered 3D frames, then draws HUD/UI normally over
/// every presented frame. Off by default.
enum Q3FrameInterpolation: String, CaseIterable {
    case off = "off"
    case on  = "on"

    static let userDefaultsKey = "q3_frame_interpolation"

    static var current: Q3FrameInterpolation {
        if let envRaw = ProcessInfo.processInfo.environment["Q3_FRAME_INTERPOLATION"]?.lowercased(),
           let envQ = Q3FrameInterpolation(rawValue: envRaw) {
            NSLog("[Q3-FRAMEINTERP] using env var Q3_FRAME_INTERPOLATION=%@", envRaw)
            return envQ
        }
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? "off"
        return Q3FrameInterpolation(rawValue: raw) ?? .off
    }

    static func save(_ q: Q3FrameInterpolation) {
        UserDefaults.standard.set(q.rawValue, forKey: userDefaultsKey)
        UserDefaults.standard.synchronize()
    }

    var label: String {
        switch self {
        case .off: return "Off"
        case .on:  return "On (Experimental)"
        }
    }

    var subtitle: String {
        switch self {
        case .off: return "Engine fps presented as-is"
        case .on:  return "MetalFX inserts RT scene frames · HUD/UI stays raster"
        }
    }
}

/// RT temporal anti-aliasing toggle. This is a launch-menu convenience around
/// `r_rt_taa`: .on queues `r_rt_taa 1`, .off queues `r_rt_taa 0` after engine
/// init. Environment overrides win so capture scripts can force either path.
enum Q3TemporalAA: String, CaseIterable {
    case on  = "on"
    case off = "off"

    static let userDefaultsKey = "q3_temporal_aa"

    static var current: Q3TemporalAA {
        if let envRaw = ProcessInfo.processInfo.environment["Q3_TEMPORAL_AA"]?.lowercased() {
            if let envQ = Q3TemporalAA(rawValue: envRaw) {
                NSLog("[Q3-TAA] using env var Q3_TEMPORAL_AA=%@", envRaw)
                return envQ
            }
            let envAlias: Q3TemporalAA?
            switch envRaw {
            case "on", "1", "true", "yes":
                envAlias = .on
            case "off", "0", "false", "no":
                envAlias = .off
            default:
                envAlias = nil
            }
            if let envAlias {
                NSLog("[Q3-TAA] using env var Q3_TEMPORAL_AA=%@ (alias mapped)", envRaw)
                return envAlias
            }
            NSLog("[Q3-TAA] unrecognized Q3_TEMPORAL_AA=%@", envRaw)
        }
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? "on"
        return Q3TemporalAA(rawValue: raw) ?? .on
    }

    static func save(_ q: Q3TemporalAA) {
        UserDefaults.standard.set(q.rawValue, forKey: userDefaultsKey)
        UserDefaults.standard.synchronize()
    }

    var label: String {
        switch self {
        case .on:  return "On"
        case .off: return "Off"
        }
    }

    var subtitle: String {
        switch self {
        case .on:  return "r_rt_taa 1"
        case .off: return "r_rt_taa 0"
        }
    }

    var enabledInt: CInt { self == .on ? 1 : 0 }
    var consoleCommand: String { "r_rt_taa \(self == .on ? "1" : "0")" }
}


/// Runtime ray-tracing overlay mix. This is a launch-menu convenience
/// around the existing `r_rt_mix` cvar: 0 = raster only, 0.5 = blended
/// A/B view, 1 = pure RT output. Persisted so Q3_RT can boot directly
/// into the user's last selected RT mode.
enum Q3RTMix: String, CaseIterable {
    case off = "0"
    case blend = "0.5"
    case pure = "1"

    static let userDefaultsKey = "q3_rt_mix"

    static var current: Q3RTMix {
        if let envRaw = ProcessInfo.processInfo.environment["Q3_RT_MIX"]?.lowercased() {
            if let envQ = Q3RTMix(rawValue: envRaw) {
                NSLog("[Q3-RT] using env var Q3_RT_MIX=%@", envRaw)
                return envQ
            }
            let envAlias: Q3RTMix?
            switch envRaw {
            case "off", "0", "zero", "raster", "raster-only", "false", "no":
                envAlias = .off
            case "blend", "0.5", "half", "mixed", "mixed-on", "intermediate":
                envAlias = .blend
            case "pure", "1", "true", "yes", "on", "rt":
                envAlias = .pure
            default:
                envAlias = nil
            }
            if let envAlias {
                NSLog("[Q3-RT] using env var Q3_RT_MIX=%@ (alias mapped)", envRaw)
                return envAlias
            }
            NSLog("[Q3-RT] unrecognized Q3_RT_MIX=%@", envRaw)
        }
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? "0"
        return Q3RTMix(rawValue: raw) ?? .off
    }

    static func save(_ q: Q3RTMix) {
        UserDefaults.standard.set(q.rawValue, forKey: userDefaultsKey)
        UserDefaults.standard.synchronize()
    }

    var label: String {
        switch self {
        case .off: return "Raster"
        case .blend: return "RT Blend"
        case .pure: return "Pure RT"
        }
    }

    var subtitle: String {
        switch self {
        case .off: return "r_rt_mix 0"
        case .blend: return "r_rt_mix 0.5"
        case .pure: return "r_rt_mix 1"
        }
    }

    var value: Float { Float(rawValue) ?? 0 }
    var consoleCommand: String { "r_rt_mix \(rawValue)" }
}

struct MetalView: UIViewRepresentable {
    func makeUIView(context: Context) -> Q3InputView {
        let view = Q3InputView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.delegate = context.coordinator
        #if os(visionOS)
        let maxFPS = 90
        #else
        /* Prefer ProMotion-rate rendering when available. Some Simulator
         * runtimes report 60 even for Pro-class devices, but setting a
         * 120Hz range is harmless there and lets real iPhone Pro/Max
         * hardware run past 60 when the renderer has headroom. */
        let mainScreen: UIScreen = view.window?.windowScene?.screen ?? UIScreen.main
        let maxFPS = max(mainScreen.maximumFramesPerSecond, 120)
        #endif
        view.preferredFramesPerSecond = maxFPS
        print("[Metal] display config screenMaxFPS=\(mainScreen.maximumFramesPerSecond) preferredFPS=\(view.preferredFramesPerSecond) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0) bounds=\(mainScreen.bounds) nativeBounds=\(mainScreen.nativeBounds) nativeScale=\(mainScreen.nativeScale) outputTarget=\(Q3MetalOutputTargetSize())")
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        context.coordinator.configureFramePacer(for: view, preferredFPS: maxFPS)
        // Lock the MTKView's drawable to the engine's logical render
        // resolution so the AVI muxer captures pixels at exactly the
        // resolution Q3's r_customwidth/r_customheight set. Without
        // this, MTKView auto-sizes drawableSize to bounds *
        // contentScaleFactor (Retina), which on iPad's SwiftUI layout
        // resolves to ~592×720 — wrong size AND wrong aspect (5:6 vs
        // engine's 4:3). All AVI parity diffs against Vulkan refs at
        // 1280×960 then become invalid resize-distorted comparisons.
        // contentScaleFactor=1.0 disables Retina doubling so
        // drawableSize equals the explicit value below.
        // Drawable lock applied lazily in drawableSizeWillChange (the
        // view doesn't have valid bounds yet here; setting drawableSize
        // pre-window produces a NaN drawable). We only mark the
        // intent here — the delegate enforces it on every resize.
        view.autoResizeDrawable = false
        if let metalLayer = view.layer as? CAMetalLayer {
            /* Keep three drawables in flight on ProMotion devices. q3dm4
             * showed low CPU encode time but ~13ms stalls in
             * MTKView.currentDrawable on iPad; double buffering turns a
             * short GPU/present delay into a visible 60Hz cap. */
            if #available(iOS 13.0, visionOS 1.0, *) {
                metalLayer.maximumDrawableCount = 3
                print("[Metal] layer maximumDrawableCount=\(metalLayer.maximumDrawableCount)")
            }
            metalLayer.presentsWithTransaction = false
            if #available(iOS 16.0, visionOS 1.0, *) {
                metalLayer.developerHUDProperties = ["mode": "hidden"]
            }
        }
        return view
    }

    func updateUIView(_ uiView: Q3InputView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private weak var pacedView: MTKView?
        private var displayLink: CADisplayLink?

        deinit {
            displayLink?.invalidate()
        }

        func configureFramePacer(for view: MTKView, preferredFPS: Int) {
            pacedView = view
            displayLink?.invalidate()

            let link = CADisplayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if #available(iOS 15.0, *) {
                let rtPacingActive = Q3RTMix.current != .off
                let rtTargetFPS = preferredFPS >= 120 ? 40 : 30
                let minimum = Float(rtPacingActive ? rtTargetFPS : min(60, preferredFPS))
                let maximum = Float(rtPacingActive ? rtTargetFPS : preferredFPS)
                let target = Float(rtPacingActive ? rtTargetFPS : preferredFPS)
                link.preferredFrameRateRange = CAFrameRateRange(minimum: minimum,
                                                                maximum: maximum,
                                                                preferred: target)
                print("[Metal] display link range min=\(minimum) max=\(maximum) preferred=\(target) rtPacing=\(rtPacingActive ? 1 : 0)")
            } else {
                link.preferredFramesPerSecond = preferredFPS
                print("[Metal] display link preferredFPS=\(link.preferredFramesPerSecond)")
            }
            #else
            link.preferredFramesPerSecond = preferredFPS
            print("[Metal] display link preferredFPS=\(link.preferredFramesPerSecond)")
            #endif
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc @MainActor private func displayLinkDidFire(_ link: CADisplayLink) {
            pacedView?.draw()
        }

        struct GPUVertex {
            var position: SIMD2<Float>
            var texCoord: SIMD2<Float>
            var color: SIMD4<Float>
        }

        struct Uniforms {
            var projection: simd_float4x4
        }

        struct GPUWorldVertex {
            var position: SIMD3<Float>
            var texCoord: SIMD2<Float>
            var lightmapTexCoord: SIMD2<Float>
            /* World-space vertex normal from drawVert_t.normal. Smooth-
             * interpolated by the rasterizer; the fragment uses it for
             * env-map reflections so curved patches stop looking
             * faceted. Zero lets the fragment dfdx/dfdy fallback fire. */
            var normal: SIMD3<Float>
            var color: SIMD4<Float>
            /* Per-quad center for autosprite surfaces; vertex shader
             * uses center + cameraRight/Up to emit a camera-aligned
             * billboard. xyz used, .w pad. Zero (length≈0) means
             * "not an autosprite vertex" — pass-through. Filled by
             * the BSP load post-pass in metal_renderer_stub.c. */
            var autospriteCenter: SIMD4<Float>
            /* Per-quad long-axis unit vector for autoSprite2 surfaces
             * only. xyz = direction of the quad's long edge pair (the
             * axis the deform must preserve); .w pad. Zero for non-
             * autoSprite2 verts. Mode 2 vertex shader projects camera
             * basis perpendicular to this axis to build the billboard. */
            var autospriteLongAxis: SIMD4<Float>
            /* Per-vertex CGEN_LIGHTING_DIFFUSE — ambient + directed *
             * Lambert from the BSP lightgrid sampled at this vertex's
             * world position. Computed C-side in EmitWorldVertex.
             * Consumed by the world fragment's ComputeRGBGen mode 2.
             * SIMD3 stride = 16 (3 floats + pad); matches MSL float3. */
            var lightingDiffuse: SIMD3<Float>
        }

        struct WorldUniforms {
            var viewProjection: simd_float4x4
            var cameraPos: SIMD3<Float>    // for sky sphere-mapping
            var _pad: Float = 0            // pad to 16-byte alignment
            /* Camera basis for autosprite billboard transform —
             * cameraRight = sceneView.viewAxis[1] (Q3 "left" → negate
             * to get screen-right; we store the right vector here),
             * cameraUp = viewAxis[2]. .xyz used, .w pad. */
            var cameraRight: SIMD3<Float> = SIMD3<Float>(1, 0, 0)
            var _padR: Float = 0
            var cameraUp: SIMD3<Float> = SIMD3<Float>(0, 0, 1)
            var _padU: Float = 0
            /* USD-authored sun. Sourced from rtLightsCPU[0] when the
             * per-map light JSON contains a DistantLight (type=0); slot 0
             * is reserved for the sun by ensureRTLightBuffer's sort. The
             * MSL fragment uses sunColor.w as a 0/1 enable flag — when 0
             * it falls back to the legacy hardcoded float3(0.4, 0.5, 0.6)
             * direction so maps without USD lighting (or with no DistantLight)
             * still get the prior visual.
             *   sunDir   — direction TOWARD the sun in world space (per
             *              rt_lights_from_usda.py rot_xyz_dir = local -Z
             *              of the USDA rotateXYZ).
             *   sunIntensity — USD inputs:intensity * 2^exposure.
             *   sunColor.xyz — linear RGB color from USD inputs:color.
             *   sunColor.w   — 0=fall back to hardcoded sunDir, 1=use sunDir. */
            var sunDir: SIMD3<Float> = SIMD3<Float>(0.4, 0.5, 0.6)
            var sunIntensity: Float = 0
            var sunColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 0)
            // Raster PCF sun shadow. Append-only; mirrors MSL WorldUniforms tail.
            var sunShadowMatrix: simd_float4x4 = matrix_identity_float4x4
            // x=bias, y=strength, z=texelSize, w=enabled
            var sunShadowParams: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
        }

        struct FogVolumeUniforms {
            var viewProjection: simd_float4x4
            var inverseViewProjection: simd_float4x4
            var cameraPos: SIMD3<Float>
            var _pad: Float = 0
            var fogColorDistance: SIMD4<Float>
            var boundsMin: SIMD4<Float>
            var boundsMax: SIMD4<Float>
            // xyz = fog.surface, w = fog.surface[3]
            var fogSurface: SIMD4<Float>
            // Reserved for future depth-limited fog tuning.
            var fogParams: SIMD4<Float>
        }

        struct RayTracingUniforms {
            var viewProjection: simd_float4x4
            var invViewProjection: simd_float4x4
            var cameraPos: SIMD4<Float>
            var cameraForward: SIMD4<Float>
            var cameraRight: SIMD4<Float>
            var cameraUp: SIMD4<Float>
            var jitterNearFar: SIMD4<Float> // xy=jitter, z=near, w=far
            var fovParams: SIMD4<Float>     // x=tanHalfFovX, y=tanHalfFovY, z=time, w=entity AS mode
            var rtToneParams: SIMD4<Float>  // x=exposure, y=gamma exponent, z=ambient floor, w=normal mix
            var rtControlParams: SIMD4<Float> // x=resolutionScale, y=bounces, z=taaAlpha, w=taaEnabled
            // P1/P3 (must mirror MSL): x=lightCount, y=r_rt_light_scale,
            // z=r_rt_reflections, w=r_rt_refl_roughness_max
            var rtLightParams: SIMD4<Float> = SIMD4(0, 1, 0, 0.45)
            // RT atmosphere / miss-fill (must mirror MSL):
            // x=density, y=grey, z=sky/miss alpha, w=max fog factor.
            var rtAtmosphereParams: SIMD4<Float> = SIMD4(0, 0.22, 0, 0.85)
            // Step 2c: global RT PBR params (must mirror MSL append-only tail).
            // x = r_rt_normal_scale (0 = off), y = r_rt_debug_gbuffer
            // (0=off, 1=motion, 2=normal, 3=depth), z=lightmap scale,
            // w=direct-light scale. Reuses the old y pad to avoid a layout
            // insert; prevViewProjection below is append-only for Stage 17.
            var rtPBRGlobal: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            // Stage 17: append-only tail field. Do not insert fields above this:
            // Swift and MSL RayTracingUniforms are bound as raw bytes.
            var prevViewProjection: simd_float4x4 = matrix_identity_float4x4
            // Stage 19/24 append-only budget/debug controls:
            // x = r_rt_shadow_budget, y = emissive NEE light count,
            // z = r_rt_emissive_nee enabled, w = r_rt_debug_view.
            var rtBudgetParams: SIMD4<Float> = SIMD4(2, 0, 0, 0)
            // Stage 60/61 append-only entity-reflection controls:
            // x = r_rt_entity_refl_roughness_max,
            // y = entity-reflection counter enabled (perf HUD 2 or AS demand feedback),
            // z = r_rt_entity_reflections requested even if AS maintenance is suspended,
            // w = sun-shadow diagnostic counters enabled. xyz gates ENTITY-AS traversal; world reflections still use
            // rtLightParams.w.
            var rtEntityReflectionParams: SIMD4<Float> = SIMD4(0.25, 0, 0, 0)
            // Stage 67 append-only colored GI controls:
            // x = r_rt_gi user strength (0 = exact legacy/no-op; 1 =
            // calibrated single-bounce visible transport), y = r_rt_gi_clamp
            // per-pixel firefly ceiling, z = Stage72 dark-direct chroma
            // blend strength, w = pre-tonemap luma knee.
            var rtGIParams: SIMD4<Float> = SIMD4(0, 1.25, 0, 0)
            // Stage 75 append-only GI controls:
            // x = r_rt_gi_bounces (1=current path, 2=one extra diffuse bounce),
            // yzw reserved.
            var rtGIExtraParams: SIMD4<Float> = SIMD4(1, 0, 0, 0)
            // Scene animation time for texture transforms:
            // x = world scene shaderTime, y = atlas animation time, in seconds.
            // Do not insert fields above this; Swift and MSL are byte-bound.
            var sceneAnimationTime: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            // Append-only: x enables moving-mesh direct-light shadow traversal.
            var rtEntityShadowParams: SIMD4<Float> = .zero
        }

        struct RTPrimitiveMaterial {
            var albedoSlot: UInt32
            var lightmapSlot: UInt32
            var tcModCount: UInt32
            var _pad0: UInt32 = UInt32.max // next classic overlay record; max = end
            var alphaTcModControl: SIMD4<Float> // x=alphaTestThreshold, y=tcCount, z=classic rgbGen
            var materialFlags: SIMD4<UInt32>    // x=isSky, y=isEmissive
            var materialParams: SIMD4<Float>    // x=emissiveIntensity
            var tcModTypes: SIMD4<UInt32>       // up to 4 tcMod types, 0=none
            var tcModParams0: SIMD4<Float>
            var tcModParams1: SIMD4<Float>
            var tcModParams2: SIMD4<Float>
            var tcModParams3: SIMD4<Float>
            // RT-only mirror of WorldDrawUniforms.spriteAtlasParams for PBR animation atlases.
            // x=cols, y=rows, z=fps, w=padding. 0 cols disables remap.
            var spriteAtlasParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            // RT PBR sidecars — packed as a single uint4 (16-byte aligned,
            // unambiguous Swift/MSL layout). x=normal, y=roughness, z=metallic,
            // w=height texture-table slot index; UInt32.max = no authored
            // sidecar for that channel. The RT kernel samples rough/metal maps
            // only when y/z are valid; otherwise it keeps materialParams.z/.w.
            var pbrSlots: SIMD4<UInt32> = SIMD4(UInt32.max, UInt32.max, UInt32.max, UInt32.max)
            // x = parallax scale (0 disables), y = normal scale, z = normal encoding, w = pad.
            var rtPBRParams: SIMD4<Float> = SIMD4(0, 1, 0, 0)
            // RT emissive Increment 2: xyz = authored emissive tint, w = 1 when
            // the kernel should sample texTable.emissive[albedoSlot]. w = 0 keeps
            // the legacy additive-stage albedo fallback used by r_rt_emissive 0.
            var emissiveTintMode: SIMD4<Float> = SIMD4(1, 1, 1, 0)
            // x = raster stage cull mode: 0 none, 1 back, 2 front.
            // Append only; matches the MSL RTPrimitiveMaterial tail.
            var rasterCullMode: SIMD4<UInt32> = .zero
            // Separate post-lightmap chain: x=next record (root=head),
            // y=parser rgbGen, z=rgbWaveFunc, w=wrapClampMode. Never reuse
            // _pad0: that exclusively owns validated pre-lightmap masks.
            var postLightmapLayer: SIMD4<UInt32> = SIMD4(UInt32.max, 0, 0, 0)
            var postLightmapWaveParams: SIMD4<Float> = .zero
            // x=1 only for a validated three-stage transparent flame carrier.
            // Full-additive carrier metadata; offset remains 256.
            var additiveCarrier: SIMD4<UInt32> = .zero
            // Authored height in texture-repeat units: x=in, y=out, z=enabled.
            // Append-only Swift/MSL tail; primitive stride is now 288.
            var displacementRange: SIMD4<Float> = .zero
        }

        struct RTEntityPrimitiveMaterial {
            var albedoSlot: UInt32
            var flags: UInt32
            var _pad0: UInt32 = 0
            var _pad1: UInt32 = 0
            // xyz = normalized refEntity tint fallback; w reserved.
            var color: SIMD4<Float> = SIMD4(1, 1, 1, 1)
            // x = alphaTestThreshold (same sign convention as world/entity
            // raster uniforms), y = reflected blendMode (0 opaque, 1 additive
            // src-alpha, 2 alpha-tested alpha, 5 additive-full), z = authored
            // PBR albedo bound in texTable, w reserved.
            var params: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            // Separate from reflection layers: x=slot, y=alpha test, z=caster, w=clamp.
            var shadow: SIMD4<Float> = .zero
        }

        struct WorldDrawUniforms {
            var tcGen: Float
            var tcModCount: Int32
            var rgbGen: Float
            var alphaGen: Float = 0
            var blendMode: Float = 0
            var timeSeconds: Float
            var rgbWaveFunc: UInt32 = 0
            var alphaWaveFunc: UInt32 = 0
            var _wavePad: UInt32 = 0
            var tcModType: SIMD4<Float>
            var tcModParams0: SIMD4<Float>
            var tcModParams1: SIMD4<Float>
            var tcModParams2: SIMD4<Float>
            var tcModParams3: SIMD4<Float>
            var rgbWaveParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            var alphaWaveParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            /* CGEN_CONST tint + AGEN_CONST alpha. .xyz = const rgb,
             * .w = const alpha (mirrors EntityUniforms.rgbConstColor).
             * Defaults to (1,1,1,1) so non-CONST stages no-op. */
            var rgbConstColor: SIMD4<Float> = SIMD4(1, 1, 1, 1)
            /* CGEN_ENTITY rgb + AGEN_ENTITY alpha. .xyz = entity rgb,
             * .w = entity alpha. World draws populate as identity;
             * entity shaders use the dedicated EntityUniforms path. */
            var entityColor: SIMD4<Float> = SIMD4(1, 1, 1, 1)
            // Fog for this draw. xyz = linear fog color, w = fog distance
            // (units of world space). w == 0 ⇒ no fog, fragment skips the
            // mix entirely. Populated per-draw from s_worldFogs[fogIndex].
            var fogColorDistance: SIMD4<Float>
            // x = ioq3 fog tcScale (1 / (fogDistance * 8)), y = has surface
            // plane. fogSurface is ioq3's fog.surface[4].
            var fogParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            var fogSurface: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            /* RTX Remix sprite-sheet atlas params. When the bound PBR
             * albedo is a `*_animation` DDS (cols×rows grid of frames at
             * fps), the MSL world fragment sub-rect-samples one frame
             * based on shader time. .x = cols (0 = not an atlas; skip
             * remap), .y = rows, .z = fps, .w = padding. Atlas grid
             * applies to all of albedo / normal / roughness / metallic
             * since the per-material DDS quartet share the same layout
             * per materials.json remixConstants. */
            var spriteAtlasParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            /* Emissive contribution. .xyz = sRGB color tint (1,1,1 = no
             * tint), .w = intensity multiplier. When .w == 0, the MSL
             * fragment skips the emissive add (cheap branch). Default
             * (1,1,1,0) means "tint white, intensity zero" — sampling the
             * default 1×1 black emissive texture yields 0 contribution. */
            var emissiveParams: SIMD4<Float> = SIMD4(1, 1, 1, 0)
            // tcGen vector basis. Only consulted when tcGen == 2. .xyz =
            // world-space basis vector, .w padding (ignored). UV is
            // (dot(worldPos, .xyz0), dot(worldPos, .xyz1)). Matches ioq3
            // RB_CalcTexCoords TCGEN_VECTOR.
            var tcGenVec0: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            var tcGenVec1: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            // deformVertexes wave parameters. Read by the world VERTEX
            // shader: func 0 = no deform; otherwise scale = wave(func,
            // base, amp, phase + (xyz.x+y+z)/div, freq, time); pos +=
            // normal * scale. Matches ioq3 DeformVertex_Wave.
            var deformWaveFunc: UInt32 = 0
            var deformWaveDiv: Float = 1.0
            var deformWaveBase: Float = 0
            var deformWaveAmp: Float = 0
            var deformWavePhase: Float = 0
            var deformWaveFreq: Float = 0
            var deformMoveFunc: UInt32 = 0
            var deformMoveVector: SIMD3<Float> = SIMD3<Float>(0, 0, 0)
            var deformMoveBase: Float = 0
            var deformMoveAmp: Float = 0
            var deformMovePhase: Float = 0
            var deformMoveFreq: Float = 0
            // deformVertexes bulge — per-vertex ST-coord-driven sine
            // displacement along normal. Used by q3dm4's gothic_block
            // organic tubes. bulgeWidth=0 means no bulge.
            // Math: phase = st.s*width + time*speed; pos += n * sin(phase) * height.
            var deformBulgeWidth: Float = 0
            var deformBulgeHeight: Float = 0
            var deformBulgeSpeed: Float = 0
            // deformVertexes autosprite/autoSprite2 mode. 0 = none,
            // 1 = autosprite (full billboard), 2 = autoSprite2
            // (elongated; transform pending).
            var autospriteMode: UInt32 = 0
            var debugMode: Float
            var forceWhiteVertColor: Float
            var alphaTestThreshold: Float
            var fogOnly: Float = 0
            var stageUsesLightmap: Float = 0
            var drawHasLightmapStage: Float = 0
            var pbrRoughness: Float = 0.55
            var pbrMetallic: Float = 0.30
            var _pad0: Float = 0
            /* Parallax (height map) params — keep this offset stable and
             * mirror the MSL struct tail exactly. .x = parallax scale
             * (r_pbr_parallax_scale, 0 = off / no height map bound),
             * .y/.z = pad, .w = parallax debug tint gate (r_pbr_parallax_tint). */
            var parallaxParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            // Append-only, matching MSL: x=0 RGB, 1 BC5 UNORM, 2 BC5 SNORM.
            var normalDecodeParams: SIMD4<Float> = .zero
            // Append-only Swift/MSL tail. x=1 correct stock masked additive;
            // x=2 missing original mask (zero that contribution); 0=no-op.
            var classicMaskedAdditiveParams: SIMD4<Float> = .zero
        }

        private var normalSourceEncodings: [ObjectIdentifier: Float] = [:]

        private func recordNormalSourceEncoding(_ texture: MTLTexture, path: String) {
            // MetalKit can expand BC5 DDS into BGRA8 without reconstructing Z.
            // Keep the source encoding; do not change its pixels or load path.
            let sourceFormat = pbrDDSInfo(path: path, srgb: false)?.pixelFormat
            let filename = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            // These three sources were sampled on the GPU and compared with
            // their white-high height fields: +V is unchanged by loading, but
            // encoded normal Y follows +dH/dV rather than the outward -dH/dV.
            // Mode 3 corrects only this measured source convention. Other
            // materials retain their existing decode, including signed BC5.
            let invertY = filename == "fd5edee1b6a7f4d5_normal_new_oth_normal.n.rtex.dds"
                || filename == "53fcf4ae8cf3facc_normal_oth_normal.n.rtex.dds"
                || filename == "5c1db9d950fa846e_normal_oth_normal.n.rtex.dds"
            let mode: Float = sourceFormat == .bc5_rgUnorm ? (invertY ? 3 : 1) : 0
            normalSourceEncodings[ObjectIdentifier(texture)] = mode
            if mode == 3 {
                pbrLog("[Q3-PBR-NORMAL] source=\(filename) decode=3 convention=unsigned-bc5-invert-y")
            }
        }

        func normalDecodeMode(_ texture: MTLTexture?) -> Float {
            // Preserve the recorded convention for native BC5 as well as
            // MetalKit's expanded texture; GPU format alone cannot encode it.
            if let texture, normalSourceEncodings[ObjectIdentifier(texture)] == 3 { return 3 }
            switch texture?.pixelFormat {
            case .bc5_rgUnorm: return 1
            case .bc5_rgSnorm: return 2
            default: return texture.map { normalSourceEncodings[ObjectIdentifier($0)] ?? 0 } ?? 0
            }
        }

        // Render debug: 0 = normal, 1 = base only, 2 = lightmap only,
        // 3 = uv1 visualization, 4 = vertex color only. Flip to diagnose
        // lightmap / uv1 issues without touching the build pipeline.
        private static let worldDebugMode: Float = 0
        /// FOG-DIAG: which fog indices we've already printed (one-shot per unique index).
        nonisolated(unsafe) static var fogSeen: Set<Int> = []

        // One-shot: logs the first sky draw's stage layout once per launch.
        // Confirms killsky_1 + killsky_2 are both wired through as stages.
        // Instance property (not static) to sidestep Swift 6 strict global
        // concurrency — Coordinator itself is main-actor driven, so the
        // bool is safe here without any isolation attribute.
        private var skyStagesLogged: Bool = false

        private static func metalCullMode(for stageCullMode: UInt32) -> MTLCullMode {
            Q3MetalStateMap.cullMode(stageCullMode)
        }

        private static func mirroredCullMode(for stageCullMode: UInt32) -> MTLCullMode {
            switch Q3MetalStateMap.cullMode(stageCullMode) {
            case .front:
                return .back
            case .back:
                return .front
            default:
                return .none
            }
        }

        private static func blendClass(src: UInt32, dst: UInt32) -> Int {
            switch (src, dst) {
            case (Q3GLBlendFactor.one.rawValue, Q3GLBlendFactor.one.rawValue):
                return 5
            case (Q3GLBlendFactor.srcAlpha.rawValue, Q3GLBlendFactor.one.rawValue):
                return 1
            case (Q3GLBlendFactor.srcAlpha.rawValue, Q3GLBlendFactor.oneMinusSrcAlpha.rawValue):
                return 2
            case (Q3GLBlendFactor.dstColor.rawValue, Q3GLBlendFactor.zero.rawValue),
                 (Q3GLBlendFactor.zero.rawValue, Q3GLBlendFactor.srcColor.rawValue):
                return 3
            case (Q3GLBlendFactor.zero.rawValue, Q3GLBlendFactor.oneMinusSrcColor.rawValue):
                return 4
            default:
                return 0
            }
        }

        static func worldBlendClass(for stage: Q3MetalWorldStage) -> Int {
            Self.blendClass(src: stage.srcBlend, dst: stage.dstBlend)
        }

        private static func worldRenderPass(for stage: Q3MetalWorldStage) -> Int {
            let blendMode = Self.worldBlendClass(for: stage)
            return (stage.useLightmap != 0) ? 1
                 : (blendMode == 5) ? 4
                 : (blendMode == 1) ? 3
                 : (blendMode == 2) ? 2
                 : (blendMode == 3) ? 1
                 : 0
        }

        private static func configureBlend(_ attachment: MTLRenderPipelineColorAttachmentDescriptor,
                                           src: UInt32,
                                           dst: UInt32) {
            attachment.isBlendingEnabled = true
            attachment.writeMask = .all
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = Q3MetalStateMap.blendFactor(src)
            attachment.sourceAlphaBlendFactor = Q3MetalStateMap.blendFactor(src)
            attachment.destinationRGBBlendFactor = Q3MetalStateMap.blendFactor(dst)
            attachment.destinationAlphaBlendFactor = Q3MetalStateMap.blendFactor(dst)
        }

        static func alphaTestThreshold(for alphaFunc: UInt32) -> Float {
            switch alphaFunc {
            case 1: return 0.004 // GT0
            case 2: return 0.5   // GE128
            case 3: return -0.5  // LT128 (negative means invert test)
            default: return 0.0  // disabled
            }
        }

        static func worldStage(_ draw: Q3MetalWorldDrawCmd, _ index: Int) -> Q3MetalWorldStage {
            switch index {
            case 0: return draw.stages.0
            case 1: return draw.stages.1
            case 2: return draw.stages.2
            case 3: return draw.stages.3
            case 4: return draw.stages.4
            case 5: return draw.stages.5
            case 6: return draw.stages.6
            default: return draw.stages.7
            }
        }

        private var loggedClassicMaskedAdditiveHandles = Set<UInt32>()
        private var loggedClassicMaskedRejections = Set<String>()

        private func bindClassicMaskedAdditive(_ draw: Q3MetalWorldDrawCmd,
                                               stage: Q3MetalWorldStage,
                                               device: MTLDevice?,
                                               encoder: MTLRenderCommandEncoder,
                                               uniforms: inout WorldDrawUniforms) {
            guard (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_MASKED_ADDITIVE)) != 0,
                  stage.useLightmap == 0, Self.worldBlendClass(for: stage) == 5 else { return }
            guard uniforms.debugMode == 0, uniforms.tcGen == 0,
                  uniforms._pad0 == 0, uniforms.stageUsesLightmap == 0,
                  uniforms.parallaxParams.x == 0, uniforms.spriteAtlasParams.x == 0,
                  uniforms.emissiveParams.w == 0 else {
                uniforms.classicMaskedAdditiveParams.x = 2
                let reason = "h=\(stage.textureHandle) debug=\(uniforms.debugMode) tcGen=\(uniforms.tcGen) combined=\(uniforms._pad0) height=\(uniforms.parallaxParams.x) atlas=\(uniforms.spriteAtlasParams.x) emissive=\(uniforms.emissiveParams.w)"
                if loggedClassicMaskedRejections.insert(reason).inserted {
                    print("[Q3-CLASSIC-MASK] rejected unsupported draw \(reason); waveform suppressed")
                }
                return
            }
            // C eligibility guarantees stationary base==mask, no height/atlas,
            // original repeat sampling, and an original-mask owner handle.
            guard stage.pbrMaterialHandle != 0,
                  let mask = texture(for: stage.pbrMaterialHandle, device: device) else {
                uniforms.classicMaskedAdditiveParams.x = 2
                if loggedClassicMaskedAdditiveHandles.insert(stage.textureHandle).inserted {
                    print("[Q3-CLASSIC-MASK] missing original mask handle=\(stage.pbrMaterialHandle); waveform suppressed")
                }
                return
            }
            // Slot6 is unused when classic-layer emission is disabled.
            // Restore/bind it independently on every draw through existing code.
            encoder.setFragmentTexture(mask, index: 6)
            uniforms.classicMaskedAdditiveParams.x = 1
            if loggedClassicMaskedAdditiveHandles.insert(stage.textureHandle).inserted {
                print("[Q3-CLASSIC-MASK] waveform=\(stage.textureHandle) mask=\(stage.pbrMaterialHandle) originalUV=1 height=0 emissive=0 slot=6")
            }
        }

        func isClassicReliefStage(_ stage: Q3MetalWorldStage, drawFlags: UInt32) -> Bool {
            // Only the stationary masks of the shader shapes checked by the C
            // emitter own these sidecars. Fire/scrolling layers retain their UVs.
            guard pbrMaterialsEnabled,
                  (drawFlags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS)) != 0,
                  stage.useLightmap == 0, stage.tcGen == 0, stage.tcModCount == 0,
                  stage.alphaFunc == 0, Self.worldBlendClass(for: stage) == 2 else { return false }
            let name = textureNameForLog(stage.textureHandle).lowercased()
            return name == "textures/gothic_floor/largerblock3b_ow.tga" ||
                   name == "textures/gothic_floor/largerblock3b_ow" ||
                   name == "textures/gothic_block/killblockgeomtrn.tga" ||
                   name == "textures/gothic_block/killblockgeomtrn" ||
                   name == "textures/base_floor/diamond2c_ow.tga" ||
                   name == "textures/base_floor/diamond2c_ow" ||
                   name == "textures/base_wall/concrete_ow.tga" ||
                   name == "textures/base_wall/concrete_ow" ||
                   name == "textures/gothic_block/blocks18b_ow.tga" ||
                   name == "textures/gothic_block/blocks18b_ow" ||
                   name == "textures/base_wall/atech1_alpha.tga" ||
                   name == "textures/base_wall/atech1_alpha" ||
                   name == "textures/base_wall/metaltechgeomtrn.tga" ||
                   name == "textures/base_wall/metaltechgeomtrn" ||
                   name == "models/mapobjects/baph/baphomet_gold.tga" ||
                   name == "models/mapobjects/baph/baphomet_gold"
        }

        static func worldPBRMaterialHandle(for stage: Q3MetalWorldStage) -> UInt32 {
            (stage.pbrMaterialHandle != 0) ? stage.pbrMaterialHandle : stage.textureHandle
        }

        static func rtDebugSlotColor(slot: UInt32) -> SIMD3<Float> {
            var x = slot &+ 1
            x ^= x >> 16
            x &*= 0x7feb352d
            x ^= x >> 15
            x &*= 0x846ca68b
            x ^= x >> 16
            return SIMD3<Float>(
                Float((x >> 0) & 0xff) / 255.0,
                Float((x >> 8) & 0xff) / 255.0,
                Float((x >> 16) & 0xff) / 255.0)
        }

        static func isRTPostLightmapLayer(_ stage: Q3MetalWorldStage,
                                                  drawFlags: UInt32) -> Bool {
            (drawFlags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_POST_LIGHTMAP_LAYERS)) != 0 &&
            stage.useLightmap == 0 && Self.worldBlendClass(for: stage) == 5
        }

        static func rtRepresentativeStage(for draw: Q3MetalWorldDrawCmd) -> Q3MetalWorldStage? {
            let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
            guard stageCount > 0 else { return nil }

            func candidates(_ predicate: (Q3MetalWorldStage) -> Bool) -> Q3MetalWorldStage? {
                for i in 0..<stageCount {
                    let s = Self.worldStage(draw, i)
                    if s.useLightmap == 0 && s.textureHandle != 0 && predicate(s) { return s }
                }
                return nil
            }

            // RT has one material per primitive. Several stock Q3 shaders place
            // envmap/chrome/lightmap overlay stages before the real base texture
            // (q3tourney4: chrome_metal, pewter_shiney, etc.). Using stage 0 makes
            // solid walls sample chrome/water-like FX. Prefer the first non-env
            // opaque base stage, then any non-env base stage, and only fall back
            // when no better albedo-bearing stage exists.
            if let s = candidates({ $0.tcGen != 1 && Self.worldBlendClass(for: $0) == 0 }) { return s }
            if let s = candidates({ $0.tcGen != 1 }) { return s }
            if let s = candidates({ _ in true }) { return s }
            return nil
        }

        private struct WorldPassEntry {
            let drawIndex: Int
            /* -1 = sky draw (all sky stages), -2 = fog-only draw. */
            let stageIndex: Int
        }

        private struct WorldIndexBatch {
            let drawIndex: Int
            let stageIndex: Int
            var firstMergedIndex: Int
            var indexCount: Int
        }

        private struct PortalSurface {
            var origin: SIMD3<Float>
            var axis0: SIMD3<Float>
            var axis1: SIMD3<Float>
            var axis2: SIMD3<Float>
            var destinationOrigin: SIMD3<Float>
            var destinationAxes: [SIMD3<Float>]
            var firstIndex: UInt32
            var isMirror: Bool
        }

        private struct PortalCamera {
            var fovX: Float
            var fovY: Float
            var origin: SIMD3<Float>
            var axis0: SIMD3<Float>
            var axis1: SIMD3<Float>
            var axis2: SIMD3<Float>
            // World-space plane: keep dot(xyz, position) >= w in the portal view.
            // CPU camera state only; environment-cube cameras keep ordinary clipping.
            var clipPlane: SIMD4<Float>? = nil
            var isMirror: Bool = false
        }

        private var worldBatchIndexScratch: [UInt32] = []
        private var worldBatchIndexBuffers: [MTLBuffer?] = Array(repeating: nil, count: 3)
        private var worldBatchIndexBufferCapacities: [Int] = Array(repeating: 0, count: 3)

        private func ensureWorldBatchIndexBuffer(device: MTLDevice, indexCount: Int, slot: Int) -> MTLBuffer? {
            let byteCount = max(4, indexCount * MemoryLayout<UInt32>.stride)
            let clampedSlot = max(0, min(slot, worldBatchIndexBuffers.count - 1))
            if worldBatchIndexBuffers[clampedSlot] == nil || worldBatchIndexBufferCapacities[clampedSlot] < byteCount {
                worldBatchIndexBuffers[clampedSlot] = device.makeBuffer(length: byteCount, options: .storageModeShared)
                worldBatchIndexBufferCapacities[clampedSlot] = byteCount
            }
            return worldBatchIndexBuffers[clampedSlot]
        }

        private func ensureLivePBREnvBatchIndexBuffer(device: MTLDevice, indexCount: Int, slot: Int) -> MTLBuffer? {
            let byteCount = max(4, indexCount * MemoryLayout<UInt32>.stride)
            let clampedSlot = max(0, min(slot, pbrLiveEnvBatchIndexBuffers.count - 1))
            if pbrLiveEnvBatchIndexBuffers[clampedSlot] == nil || pbrLiveEnvBatchIndexBufferCapacities[clampedSlot] < byteCount {
                pbrLiveEnvBatchIndexBuffers[clampedSlot] = device.makeBuffer(length: byteCount, options: .storageModeShared)
                pbrLiveEnvBatchIndexBufferCapacities[clampedSlot] = byteCount
            }
            return pbrLiveEnvBatchIndexBuffers[clampedSlot]
        }

        private static func tcModEqual(_ a: Q3TcMod, _ b: Q3TcMod) -> Bool {
            a.type == b.type &&
            a.params.0 == b.params.0 &&
            a.params.1 == b.params.1 &&
            a.params.2 == b.params.2 &&
            a.params.3 == b.params.3
        }

        private static func float4Equal(_ a: (Float, Float, Float, Float),
                                        _ b: (Float, Float, Float, Float)) -> Bool {
            a.0 == b.0 && a.1 == b.1 && a.2 == b.2 && a.3 == b.3
        }

        private static func float3Equal(_ a: (Float, Float, Float),
                                        _ b: (Float, Float, Float)) -> Bool {
            a.0 == b.0 && a.1 == b.1 && a.2 == b.2
        }

        private static func worldDrawHasLightmapStage(_ draw: Q3MetalWorldDrawCmd) -> Bool {
            let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
            guard stageCount > 0 else { return false }
            for i in 0..<stageCount where Self.worldStage(draw, i).useLightmap != 0 {
                return true
            }
            return false
        }

        private static func hashCombine(_ hash: inout UInt64, _ value: UInt64) {
            hash ^= value &+ 0x9e3779b97f4a7c15 &+ (hash << 6) &+ (hash >> 2)
        }

        static func floatBits(_ value: Float) -> UInt64 {
            UInt64(value.bitPattern)
        }

        private func setWorldSamplerStateCached(clamp: Bool,
                                                 encoder: MTLRenderCommandEncoder,
                                                 lastWasClamp: inout Bool?) {
            if lastWasClamp != clamp {
                encoder.setFragmentSamplerState(clamp ? uiSamplerState : worldSamplerState, index: 0)
                lastWasClamp = clamp
            }
        }

        private static func worldBatchHash(draw: Q3MetalWorldDrawCmd,
                                           stage: Q3MetalWorldStage,
                                           pass: Int) -> UInt64 {
            var h: UInt64 = 0xcbf29ce484222325
            hashCombine(&h, UInt64(pass))
            hashCombine(&h, UInt64(draw.lightmapTextureHandle))
            hashCombine(&h, UInt64(draw.flags))
            hashCombine(&h, UInt64(draw.fogIndex))
            hashCombine(&h, Self.worldDrawHasLightmapStage(draw) ? 1 : 0)
            hashCombine(&h, UInt64(stage.textureHandle))
            hashCombine(&h, UInt64(Self.worldPBRMaterialHandle(for: stage)))
            hashCombine(&h, UInt64(stage.srcBlend))
            hashCombine(&h, UInt64(stage.dstBlend))
            hashCombine(&h, UInt64(stage.depthFunc))
            hashCombine(&h, UInt64(stage.tcGen))
            hashCombine(&h, UInt64(stage.tcModCount))
            hashCombine(&h, UInt64(stage.rgbGen))
            hashCombine(&h, UInt64(stage.alphaGen))
            hashCombine(&h, UInt64(stage.alphaFunc))
            hashCombine(&h, UInt64(stage.cullMode))
            hashCombine(&h, UInt64(stage.wrapClampMode))
            hashCombine(&h, UInt64(stage.useLightmap))
            hashCombine(&h, UInt64(stage.depthWrite))
            hashCombine(&h, UInt64(stage.rgbWaveFunc))
            hashCombine(&h, floatBits(stage.rgbWaveBase))
            hashCombine(&h, floatBits(stage.rgbWaveAmp))
            hashCombine(&h, floatBits(stage.rgbWavePhase))
            hashCombine(&h, floatBits(stage.rgbWaveFreq))
            hashCombine(&h, UInt64(stage.alphaWaveFunc))
            hashCombine(&h, floatBits(stage.alphaWaveBase))
            hashCombine(&h, floatBits(stage.alphaWaveAmp))
            hashCombine(&h, floatBits(stage.alphaWavePhase))
            hashCombine(&h, floatBits(stage.alphaWaveFreq))
            hashCombine(&h, floatBits(stage.pbrRoughness))
            hashCombine(&h, floatBits(stage.pbrMetallic))
            let mods = [stage.tcMods.0, stage.tcMods.1, stage.tcMods.2, stage.tcMods.3]
            for m in mods {
                hashCombine(&h, UInt64(m.type))
                hashCombine(&h, floatBits(m.params.0))
                hashCombine(&h, floatBits(m.params.1))
                hashCombine(&h, floatBits(m.params.2))
                hashCombine(&h, floatBits(m.params.3))
            }
            return h
        }

        private static func worldStagesEquivalentForMerge(_ a: Q3MetalWorldStage,
                                                          _ b: Q3MetalWorldStage) -> Bool {
            guard a.textureHandle == b.textureHandle,
                  a.blendMode == b.blendMode,
                  a.srcBlend == b.srcBlend,
                  a.dstBlend == b.dstBlend,
                  a.depthFunc == b.depthFunc,
                  a.tcGen == b.tcGen,
                  a.tcModCount == b.tcModCount,
                  a.deformWaveFunc == b.deformWaveFunc,
                  a.deformWaveDiv == b.deformWaveDiv,
                  a.deformWaveBase == b.deformWaveBase,
                  a.deformWaveAmp == b.deformWaveAmp,
                  a.deformWavePhase == b.deformWavePhase,
                  a.deformWaveFreq == b.deformWaveFreq,
                  a.deformMoveFunc == b.deformMoveFunc,
                  float3Equal(a.deformMoveVector, b.deformMoveVector),
                  a.deformMoveBase == b.deformMoveBase,
                  a.deformMoveAmp == b.deformMoveAmp,
                  a.deformMovePhase == b.deformMovePhase,
                  a.deformMoveFreq == b.deformMoveFreq,
                  a.autospriteMode == b.autospriteMode,
                  a.rgbGen == b.rgbGen,
                  a.alphaGen == b.alphaGen,
                  a.alphaFunc == b.alphaFunc,
                  a.cullMode == b.cullMode,
                  a.wrapClampMode == b.wrapClampMode,
                  a.useLightmap == b.useLightmap,
                  a.depthWrite == b.depthWrite,
                  a.rgbWaveFunc == b.rgbWaveFunc,
                  a.rgbWaveBase == b.rgbWaveBase,
                  a.rgbWaveAmp == b.rgbWaveAmp,
                  a.rgbWavePhase == b.rgbWavePhase,
                  a.rgbWaveFreq == b.rgbWaveFreq,
                  a.alphaWaveFunc == b.alphaWaveFunc,
                  a.alphaWaveBase == b.alphaWaveBase,
                  a.alphaWaveAmp == b.alphaWaveAmp,
                  a.alphaWavePhase == b.alphaWavePhase,
                  a.alphaWaveFreq == b.alphaWaveFreq,
                  float3Equal(a.rgbConstColor, b.rgbConstColor),
                  a.alphaConst == b.alphaConst,
                  a.pbrRoughness == b.pbrRoughness,
                  a.pbrMetallic == b.pbrMetallic,
                  Self.worldPBRMaterialHandle(for: a) == Self.worldPBRMaterialHandle(for: b),
                  float4Equal(a.tcGenVec0, b.tcGenVec0),
                  float4Equal(a.tcGenVec1, b.tcGenVec1) else {
                return false
            }

            return tcModEqual(a.tcMods.0, b.tcMods.0) &&
                   tcModEqual(a.tcMods.1, b.tcMods.1) &&
                   tcModEqual(a.tcMods.2, b.tcMods.2) &&
                   tcModEqual(a.tcMods.3, b.tcMods.3)
        }

        private static func worldDrawsCanMerge(_ draw: Q3MetalWorldDrawCmd,
                                               stage: Q3MetalWorldStage,
                                               nextDraw: Q3MetalWorldDrawCmd,
                                               nextStage: Q3MetalWorldStage,
                                               pass: Int,
                                               mergedIndexCount: Int) -> Bool {
            guard nextDraw.indexCount > 0,
                  nextDraw.firstIndex == draw.firstIndex + UInt32(mergedIndexCount),
                  nextDraw.lightmapTextureHandle == draw.lightmapTextureHandle,
                  nextDraw.flags == draw.flags,
                  nextDraw.fogIndex == draw.fogIndex,
                  Self.worldRenderPass(for: nextStage) == pass,
                  Self.worldDrawHasLightmapStage(nextDraw) == Self.worldDrawHasLightmapStage(draw) else {
                return false
            }
            return Self.worldStagesEquivalentForMerge(stage, nextStage)
        }

        private static func worldDrawsCanBatch(_ draw: Q3MetalWorldDrawCmd,
                                               stage: Q3MetalWorldStage,
                                               nextDraw: Q3MetalWorldDrawCmd,
                                               nextStage: Q3MetalWorldStage,
                                               pass: Int) -> Bool {
            guard nextDraw.indexCount > 0,
                  nextDraw.lightmapTextureHandle == draw.lightmapTextureHandle,
                  nextDraw.flags == draw.flags,
                  nextDraw.fogIndex == draw.fogIndex,
                  Self.worldRenderPass(for: nextStage) == pass,
                  Self.worldDrawHasLightmapStage(nextDraw) == Self.worldDrawHasLightmapStage(draw) else {
                return false
            }
            return Self.worldStagesEquivalentForMerge(stage, nextStage)
        }

        typealias TcModChainPack = (types: SIMD4<Float>,
                                    p0: SIMD4<Float>, p1: SIMD4<Float>,
                                    p2: SIMD4<Float>, p3: SIMD4<Float>,
                                    count: Int32)

        /* Read the two tcGen basis vectors out of the C-bridge stage
         * and pack as SIMD4 for the WorldDrawUniforms fields. Each
         * basis comes through as `tcGenVec0: (Float,Float,Float,Float)`
         * (a flat 4-tuple — the C side stores them as `float[4]`
         * with .w pre-padded to 0). Only meaningful when stage.tcGen
         * == 2; safe to call always (returns zero vectors otherwise). */
        private static func tcGenVectors(_ stage: Q3MetalWorldStage) -> (SIMD4<Float>, SIMD4<Float>) {
            let v0 = stage.tcGenVec0
            let v1 = stage.tcGenVec1
            return (
                SIMD4<Float>(v0.0, v0.1, v0.2, v0.3),
                SIMD4<Float>(v1.0, v1.1, v1.2, v1.3)
            )
        }

        static func fillTcMods(_ stage: Q3MetalWorldStage) -> TcModChainPack {
            var types = SIMD4<Float>(0, 0, 0, 0)
            var p0 = SIMD4<Float>(0, 0, 0, 0)
            var p1 = SIMD4<Float>(0, 0, 0, 0)
            var p2 = SIMD4<Float>(0, 0, 0, 0)
            var p3 = SIMD4<Float>(0, 0, 0, 0)
            let n = Int(min(stage.tcModCount, 4))
            let chain = [stage.tcMods.0, stage.tcMods.1, stage.tcMods.2, stage.tcMods.3]
            for i in 0..<n {
                let m = chain[i]
                types[i] = Float(m.type)
                let pp = m.params
                let v: SIMD4<Float>
                if m.type == 3 {
                    /* applyTcMod(type=3) owns the degrees→radians
                     * conversion. Pack signed degrees/sec here only. */
                    v = SIMD4<Float>(-pp.0, 0, 0, 0)
                } else {
                    v = SIMD4<Float>(pp.0, pp.1, pp.2, pp.3)
                }
                switch i {
                case 0: p0 = v
                case 1: p1 = v
                case 2: p2 = v
                case 3: p3 = v
                default: break
                }
            }
            return (types, p0, p1, p2, p3, Int32(n))
        }

        private static func emptyTcMods() -> TcModChainPack {
            (SIMD4<Float>(0, 0, 0, 0),
             SIMD4<Float>(0, 0, 0, 0),
             SIMD4<Float>(0, 0, 0, 0),
             SIMD4<Float>(0, 0, 0, 0),
             SIMD4<Float>(0, 0, 0, 0),
             0)
        }

        struct GPUEntityVertex {
            var position: SIMD3<Float>
            var texCoord: SIMD2<Float>
            var color: SIMD4<Float>
            /* World-space normal — non-zero means MD3 emit path
             * supplied a smooth per-vertex normal; zero means non-MD3
             * path (sprite, beam, flare, synthetic) and the fragment
             * should fall back to dfdx/dfdy face-normal derivation. */
            var normal: SIMD3<Float>
            var lightmapTexCoord: SIMD2<Float> = .zero
        }

        /* Fetch the stage-0 tcMod chain for a texture handle and pack it
         * into the fragment-side slots of the provided EntityUniforms.
         * Scope is scroll (type=1) and rotate (type=3) only — any other
         * type is cleared to 0 so applyTcMod becomes a no-op. Rotate's
         * speed stays in degrees/sec; applyTcMod does the single
         * degrees→radians conversion. We only negate to match ioquake3's
         * `degs = -degsPerSecond * timeScale` sign convention. */
        /// Per-process one-time set of texture names we've already logged
        /// the tcMod-extraction result for. Filtered to powerup-shell-family
        /// names so the log stays small. Logs whether tcMods were found,
        /// types, and params — pinpoints which link in the texture →
        /// uniforms chain breaks when the chrome scroll doesn't animate.
        nonisolated(unsafe) private static var loggedTcModShaderNames: Set<String> = []
        /// Per-process one-time set of texture names we've already logged
        /// `entity-atlas-load` for. Filters repeated logs across draws.
        nonisolated(unsafe) private static var loggedEntityAtlasNames: Set<String> = []
        /// Dedup set for the "forcing atlas params off" log — one line per
        /// resolved name (envmapyel, envmapgold, envmapbfg), not per draw.
        nonisolated(unsafe) private static var loggedEntityAtlasSingleFrameNames: Set<String> = []
        /// One-shot world atlas diagnostics. Confirms that a surface has
        /// atlas metadata and that the shader receives a monotonic animation
        /// clock in spriteAtlasParams.w (independent of Q3 demo shaderTime).
        nonisolated(unsafe) private static var loggedWorldAtlasNames: Set<String> = []

        /// Mirror of the world atlas-binding step into the entity path.
        /// When the entity draw's bound texture handle resolves to a PBR
        /// material with sprite_sheet metadata, write cols/rows/fps to
        /// `EntityUniforms.spriteAtlasParams` so the MSL entity fragment
        /// sub-rect-samples the current frame from the atlas DDS.
        /// Targets: textures/effects/envmapyel/gold/bfg (chrome animation
        /// on health/armor pickups), models/mapobjects/lamps/flare03,
        /// gfx/misc/raildisc_mono2, etc.
        /// Indirect-name map for entity shaders bound under a shader-name
        /// like `models/powerups/health/yellow` whose atlas metadata is
        /// keyed in materials.json under the underlying envmap source
        /// (e.g. `textures/effects/envmapyel`). When the handle-based PBR
        /// lookup yields no sprite_sheet_*, we retry with these targets.
        /// Covers all health/armor pickups + BFG ammo + battlesuit chrome.
        private static let entityAtlasIndirectNames: [(prefix: String, target: String)] = [
            ("models/powerups/health/yellow", "textures/effects/envmapyel"),
            ("models/powerups/health/red",    "textures/effects/envmapgold"),
            ("models/powerups/health/blue",   "textures/effects/envmapbfg"),
            ("models/powerups/armor",         "textures/effects/envmapgold"),
            ("models/powerups/ammo",          "textures/effects/envmapyel"),
            ("models/powerups/instant/bfg",   "textures/effects/envmapbfg"),
            ("powerups/regen",                "textures/effects/envmapgold"),
            ("powerups/battlesuit",           "textures/effects/envmapgold"),
        ]

        private struct EntityAtlasResolution {
            var spriteAtlasParams: SIMD4<Float>
            var atlasTexture: MTLTexture?
        }

        private struct EntityAtlasCacheKey: Hashable {
            var handle: UInt32
            var allowsIndirectRedirect: Bool
        }

        private struct EntityFrameContext {
            var atlasByKey: [EntityAtlasCacheKey: EntityAtlasResolution] = [:]
        }

        private var entityAtlasResolutionCache: [EntityAtlasCacheKey: EntityAtlasResolution] = [:]
        private var entityAtlasResolutionMisses: Set<EntityAtlasCacheKey> = []

        /// Returns the atlas albedo MTLTexture to bind at fragment slot 0
        /// when the entity draw resolved to an animated atlas material.
        /// Caller must replace the original color texture with the returned
        /// texture; setting `spriteAtlasParams` alone is a no-op if slot 0
        /// is still pointing at the static 64×64 envmap .jpg.
        ///
        /// Two-tier lookup:
        ///   1. Direct: `Q3MetalRenderer_GetPBRMaterial(handle)` for materials
        ///      where the entity handle already maps to atlas metadata.
        ///   2. Indirect-name fallback via `entityAtlasIndirectNames` — the
        ///      MD3 shader path (e.g. `models/powerups/health/yellow`) is
        ///      mapped to the underlying envmap source path
        ///      (`textures/effects/envmapyel`) whose hash-keyed materials.json
        ///      block carries the sprite_sheet_* fields and the atlas DDS.
        private func resolveEntityAtlas(handle: UInt32,
                                        allowsIndirectRedirect: Bool) -> EntityAtlasResolution? {
            var sprite_cols: Int32 = 0
            var sprite_rows: Int32 = 0
            var sprite_fps: Float = 0
            var resolvedName: String? = nil
            var atlasTexture: MTLTexture? = nil

            // Tier 1 — direct handle lookup.
            // hasAuthoredAlbedo gates Tier 2: when the handle's own material
            // already has authored albedo content (e.g. plasammo hash
            // 18180F4164BB190D with the green plasma ammo box albedo), we
            // MUST NOT fall through to the envmap-atlas override at Tier 2.
            // Without this gate, plasammo / machammo stage 1 (base color
            // model skin) inherits the `ammo/`-prefix → `envmapyel` chrome
            // atlas redirect intended only for first-stage envmap reflections
            // on health/armor pickups, and the authored base color is lost.
            var hasAuthoredAlbedo = false
            if let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) {
                let mat = matPtr.pointee
                hasAuthoredAlbedo = (mat.albedo != nil)
                if mat.sprite_cols > 0 {
                    sprite_cols = mat.sprite_cols
                    sprite_rows = mat.sprite_rows > 0 ? mat.sprite_rows : 1
                    sprite_fps  = mat.sprite_fps
                    atlasTexture = pbrAlbedoTexture(for: handle)
                }
            }
            // Tier 2 — indirect-name fallback for envmap pickups
            // (health/armor/ammo + quad/regen/battlesuit/bfg). This class
            // fallback is legal only for a draw carrying TCGEN_ENV; a base-
            // skin stage from the same composite shader must keep its own Q3
            // diffuse texture. Tier 1 direct atlas metadata remains valid for
            // non-environment stages such as authored billboard sprites.
            // Also skip when Tier 1 already found authored albedo — the
            // authored asset wins over the catch-all envmap atlas.
            var isSingleFrameCapture = false
            if sprite_cols == 0,
               allowsIndirectRedirect,
               !hasAuthoredAlbedo,
               let cName = Q3MetalRenderer_GetTextureName(handle) {
                let name = String(cString: cName).lowercased()
                // Name-based authored-albedo check. Tier 1 above looks up by
                // HANDLE — but entity per-stage handles are composite names
                // like '*entity-stage:N:models/.../plasammo.TGA' that don't
                // resolve via Q3MetalRenderer_GetPBRMaterial(handle). The
                // name-based accessor normalizes the path and DOES hit the
                // authored materials_by_name entry (e.g. plasammo hash
                // 18180F4164BB190D). If it returns a non-nil albedo, this
                // material is authored — skip the envmap override.
                if let altPtr = Q3MetalRenderer_GetPBRMaterialByName(cName),
                   altPtr.pointee.albedo != nil {
                    return nil
                }
                for entry in Self.entityAtlasIndirectNames where name.contains(entry.prefix) {
                    if let altPtr = entry.target.withCString({ Q3MetalRenderer_GetPBRMaterialByName($0) }) {
                        let altMat = altPtr.pointee
                        if altMat.sprite_cols > 0 {
                            sprite_cols = altMat.sprite_cols
                            sprite_rows = altMat.sprite_rows > 0 ? altMat.sprite_rows : 1
                            sprite_fps  = altMat.sprite_fps
                            resolvedName = entry.target
                            let result = entityAtlasAlbedoTexture(name: entry.target)
                            atlasTexture = result.texture
                            isSingleFrameCapture = result.isCaptureFormat
                        }
                    }
                    break
                }
            }
            guard sprite_cols > 0 && sprite_rows > 0 else { return nil }
            var spriteAtlasParams = SIMD4<Float>(0, 0, 0, 0)
            // Single-frame capture DDS files (capture_textures_dds/<HASH>.dds)
            // are NOT real 4×4 atlases — they're snapshots of one envmap
            // moment. Treating them as atlases slices a coherent envmap
            // into 16 disjoint 16×16 tiles and cycles them, producing
            // scrambled chrome. Force atlas remap OFF for these so the
            // texture samples like a normal envmap under tcGen=environment.
            // Real ingested atlases (`_albedo_animation.a.rtex.dds`) loaded
            // via MTKTextureLoader keep their cols/rows/fps.
            if isSingleFrameCapture {
                if let n = resolvedName,
                   !Self.loggedEntityAtlasSingleFrameNames.contains(n) {
                    Self.loggedEntityAtlasSingleFrameNames.insert(n)
                    pbrLog("[Q3-PBR-SWIFT] entity-atlas single-frame capture name='\(n)' forcing atlas params off (capture DDS is not a 4x4 sprite sheet)")
                }
                spriteAtlasParams = SIMD4<Float>(0, 0, 0, 0)
            } else if atlasTexture == nil {
                // The atlas metadata is only valid when the replacement
                // atlas texture actually loaded. Some Remix animation strips
                // exceed iOS device limits (e.g. pipe02 at 1024x20480). If
                // loading fails, leave sprite remap off so the classic fallback
                // texture is sampled normally instead of being sliced into
                // bogus fractional frames.
                spriteAtlasParams = SIMD4<Float>(0, 0, 0, 0)
            } else {
                spriteAtlasParams = SIMD4<Float>(
                    Float(sprite_cols),
                    Float(sprite_rows),
                    sprite_fps,
                    0)
            }
            if let cName = Q3MetalRenderer_GetTextureName(handle) {
                let name = String(cString: cName)
                let logKey = resolvedName != nil ? "\(name)→\(resolvedName!)" : name
                if !Self.loggedEntityAtlasNames.contains(logKey) {
                    Self.loggedEntityAtlasNames.insert(logKey)
                    let fpsStr = String(format: "%.1f", sprite_fps)
                    pbrLog("[Q3-PBR-SWIFT] entity-atlas-load handle=\(handle) name='\(logKey)' cols=\(sprite_cols) rows=\(sprite_rows) fps=\(fpsStr) atlasTex=\(atlasTexture?.label ?? "nil")")
                }
            }
            if atlasTexture == nil && spriteAtlasParams.x == 0 {
                return nil
            }
            return EntityAtlasResolution(spriteAtlasParams: spriteAtlasParams,
                                         atlasTexture: atlasTexture)
        }

        private func applyEntityAtlas(_ resolution: EntityAtlasResolution?,
                                      into uniforms: inout EntityUniforms) -> MTLTexture? {
            guard var resolution else { return nil }
            if resolution.spriteAtlasParams.x > 0.5,
               resolution.spriteAtlasParams.y > 0.5 {
                resolution.spriteAtlasParams.w = Q3MetalRenderer_DiagnosticShaderTime(sceneAnimationClock)
            }
            uniforms.spriteAtlasParams = resolution.spriteAtlasParams
            return resolution.atlasTexture
        }

        private func packEntityAtlas(handle: UInt32,
                                     allowsIndirectRedirect: Bool,
                                     into uniforms: inout EntityUniforms) -> MTLTexture? {
            let resolution = cachedEntityAtlasResolution(handle: handle,
                                                         allowsIndirectRedirect: allowsIndirectRedirect)
            return applyEntityAtlas(resolution, into: &uniforms)
        }

        private func cachedEntityAtlasResolution(handle: UInt32,
                                                 allowsIndirectRedirect: Bool) -> EntityAtlasResolution? {
            guard pbrMaterialsEnabled else { return nil }
            let key = EntityAtlasCacheKey(handle: handle,
                                          allowsIndirectRedirect: allowsIndirectRedirect)
            if let cached = entityAtlasResolutionCache[key] {
                return cached
            }
            if entityAtlasResolutionMisses.contains(key) {
                return nil
            }
            if let resolved = resolveEntityAtlas(handle: handle,
                                                 allowsIndirectRedirect: allowsIndirectRedirect) {
                entityAtlasResolutionCache[key] = resolved
                return resolved
            }
            entityAtlasResolutionMisses.insert(key)
            return nil
        }

        private func buildEntityFrameContext(draws: UnsafeBufferPointer<Q3MetalEntityDrawCmd>,
                                             first: Int,
                                             end: Int) -> EntityFrameContext {
            var context = EntityFrameContext()
            let tcGenEnvBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_TCGEN_ENV)
            var seenKeys = Set<EntityAtlasCacheKey>()
            seenKeys.reserveCapacity(max(0, end - first))
            context.atlasByKey.reserveCapacity(min(max(0, end - first), 128))
            for drawIdx in first..<end {
                let draw = draws[drawIdx]
                let key = EntityAtlasCacheKey(
                    handle: draw.textureHandle,
                    allowsIndirectRedirect: (draw.flags & tcGenEnvBit) != 0)
                guard key.handle != 0, seenKeys.insert(key).inserted else { continue }
                if let resolution = cachedEntityAtlasResolution(
                    handle: key.handle,
                    allowsIndirectRedirect: key.allowsIndirectRedirect) {
                    context.atlasByKey[key] = resolution
                }
            }
            return context
        }

        private static func packEntityTcMods(handle: UInt32, into uniforms: inout EntityUniforms) {
            uniforms.tcModCount = 0
            uniforms.tcModType = SIMD4<Float>(0, 0, 0, 0)
            uniforms.tcModParams0 = SIMD4<Float>(0, 0, 0, 0)
            uniforms.tcModParams1 = SIMD4<Float>(0, 0, 0, 0)
            uniforms.tcModParams2 = SIMD4<Float>(0, 0, 0, 0)
            uniforms.tcModParams3 = SIMD4<Float>(0, 0, 0, 0)
            var info = Q3MetalTextureInfo()
            let infoOk = Q3MetalRenderer_GetTextureInfo(handle, &info) == 1
            // Diagnostic: log the tcMod chain for powerup-shell shaders so
            // we can see exactly what the entity pipeline sees at runtime.
            // Logs at most once per shader name to keep volume bounded.
            if let cName = Q3MetalRenderer_GetTextureName(handle) {
                let name = String(cString: cName).lowercased()
                if (name.contains("quad") || name.contains("regen") || name.contains("battle")
                    || name.contains("invuln") || name.contains("haste"))
                    && !Self.loggedTcModShaderNames.contains(name) {
                    Self.loggedTcModShaderNames.insert(name)
                    if infoOk {
                        let mods = [info.tcMods.0, info.tcMods.1, info.tcMods.2, info.tcMods.3]
                        NSLog("[Q3-TCMOD] '%@' handle=%u infoOk=1 tcModCount=%u type[0]=%d params[0]=(%.3f,%.3f,%.3f,%.3f)",
                              name, handle, info.tcModCount, Int32(mods[0].type),
                              mods[0].params.0, mods[0].params.1, mods[0].params.2, mods[0].params.3)
                    } else {
                        NSLog("[Q3-TCMOD] '%@' handle=%u infoOk=0 — Q3MetalRenderer_GetTextureInfo bailed (rgbaBytes likely NULL)",
                              name, handle)
                    }
                }
            }
            guard infoOk else { return }
            let count = Int(min(info.tcModCount, 4))
            if count == 0 { return }
            let chain = [info.tcMods.0, info.tcMods.1, info.tcMods.2, info.tcMods.3]
            var types = SIMD4<Float>(0, 0, 0, 0)
            var packed: [SIMD4<Float>] = [SIMD4(0,0,0,0), SIMD4(0,0,0,0), SIMD4(0,0,0,0), SIMD4(0,0,0,0)]
            for i in 0..<count {
                let m = chain[i]
                let pp = m.params
                switch m.type {
                case 1: /* scroll: params.xy = s/t speed, unchanged */
                    types[i] = 1
                    packed[i] = SIMD4(pp.0, pp.1, 0, 0)
                case 3: /* rotate: signed degrees/sec; MSL converts once */
                    types[i] = 3
                    packed[i] = SIMD4(-pp.0, 0, 0, 0)
                case 4: /* scale: params.xy = s/t scale factors, unchanged */
                    types[i] = 4
                    packed[i] = SIMD4(pp.0, pp.1, 0, 0)
                case 5: /* turb: (amp, freq, phase, _) — NOTE the MSL branch
                         * uses a UV-space sin perturbation, whereas upstream
                         * RB_CalcTurbulentTexCoords samples tess.xyz world
                         * space. Shared parity gap with world path; tracked
                         * for a follow-up that passes worldPos through. */
                    types[i] = 5
                    packed[i] = SIMD4(pp.0, pp.1, pp.2, 0)
                case 6: /* stretch: (base, amp, phase, freq) straight through */
                    types[i] = 6
                    packed[i] = SIMD4(pp.0, pp.1, pp.2, pp.3)
                case 7: /* transform matrix: m00 m01 m10 m11 */
                    types[i] = 7
                    packed[i] = SIMD4(pp.0, pp.1, pp.2, pp.3)
                case 8: /* transform translate: s t */
                    types[i] = 8
                    packed[i] = SIMD4(pp.0, pp.1, 0, 0)
                default:
                    /* outside scope — leave type=0 so applyTcMod no-ops */
                    break
                }
            }
            uniforms.tcModCount = Int32(count)
            uniforms.tcModType = types
            uniforms.tcModParams0 = packed[0]
            uniforms.tcModParams1 = packed[1]
            uniforms.tcModParams2 = packed[2]
            uniforms.tcModParams3 = packed[3]
        }

        /* Entity alphaFunc → alphaTestThreshold packing. Reuses the
         * world pipeline's sign convention: positive = discard below,
         * negative = discard at-or-above. Must be called per entity
         * draw so alpha-tested textures (grates, chain-link) get the
         * fragment-kill behavior upstream gets from qglAlphaFunc. */
        private static func packEntityAlphaFunc(handle: UInt32, into uniforms: inout EntityUniforms) {
            uniforms.alphaTestThreshold = 0
            var info = Q3MetalTextureInfo()
            guard Q3MetalRenderer_GetTextureInfo(handle, &info) == 1 else { return }
            switch info.alphaFunc {
            case 1: uniforms.alphaTestThreshold = 0.004  /* GT0  — discard alpha==0 */
            case 2: uniforms.alphaTestThreshold = 0.5    /* GE128 */
            case 3: uniforms.alphaTestThreshold = -0.5   /* LT128 — inverted */
            default: break
            }
        }

        /* Route rgbGen mode from the texture's resolved shader. Identity
         * (0) tells the fragment to render full-bright; all other modes
         * keep the existing Lambert-baked vertex color multiply. */
        private static func packEntityRgbGen(handle: UInt32, into uniforms: inout EntityUniforms) {
            uniforms.rgbGenMode = 2 /* default to lightingDiffuse to preserve existing behavior */
            uniforms.alphaGenMode = 1 /* default to vertex alpha so existing entity alpha fades still work */
            uniforms.rgbWaveFunc = 1
            uniforms.alphaWaveFunc = 1
            uniforms.rgbGenWaveParams = SIMD4<Float>(0, 0, 0, 0)
            uniforms.alphaGenWaveParams = SIMD4<Float>(0, 0, 0, 0)
            uniforms.rgbConstColor = SIMD4<Float>(1, 1, 1, 1)
            var info = Q3MetalTextureInfo()
            guard Q3MetalRenderer_GetTextureInfo(handle, &info) == 1 else { return }
            uniforms.rgbGenMode = info.rgbGen
            uniforms.alphaGenMode = info.alphaGen
            uniforms.rgbWaveFunc = max(info.rgbWaveFunc, 1)
            uniforms.alphaWaveFunc = max(info.alphaWaveFunc, 1)
            uniforms.rgbGenWaveParams = SIMD4<Float>(
                info.rgbWaveBase, info.rgbWaveAmp, info.rgbWavePhase, info.rgbWaveFreq)
            uniforms.alphaGenWaveParams = SIMD4<Float>(
                info.alphaWaveBase, info.alphaWaveAmp, info.alphaWavePhase, info.alphaWaveFreq)
            uniforms.rgbConstColor = SIMD4<Float>(
                info.rgbConstColor.0, info.rgbConstColor.1, info.rgbConstColor.2,
                info.alphaConst)
        }

        /* Route deformVertexes wave parameters (shader-level, stage 0)
         * to the entity vertex shader. Without this, customShader chrome
         * shells (powerups/quadWeapon, powerups/quad, regen, battlesuit)
         * render at the model's exact position and collapse into the
         * silhouette — user-visible bug: missing breathing halo around
         * the gun when quad damage is active. Default-zero func means
         * the vertex shader skips the deform branch entirely (per-vertex
         * cost: one int compare, branch-predictor-friendly). */
        private static func packEntityDeform(handle: UInt32, into uniforms: inout EntityUniforms) {
            uniforms.deformWaveFunc = 0
            uniforms.deformWaveDiv = 1.0
            uniforms.deformWaveBase = 0
            uniforms.deformWaveAmp = 0
            uniforms.deformWavePhase = 0
            uniforms.deformWaveFreq = 0
            var info = Q3MetalTextureInfo()
            guard Q3MetalRenderer_GetTextureInfo(handle, &info) == 1 else { return }
            uniforms.deformWaveFunc = info.deformWaveFunc
            /* Guard against pathological zero/negative div from a malformed
             * shader; div is used as 1/div in the MSL kernel. Canonical Q3
             * powerups shaders use div=100. */
            uniforms.deformWaveDiv = max(info.deformWaveDiv, 1e-4)
            uniforms.deformWaveBase = info.deformWaveBase
            uniforms.deformWaveAmp = info.deformWaveAmp
            uniforms.deformWavePhase = info.deformWavePhase
            uniforms.deformWaveFreq = info.deformWaveFreq
        }

        struct EntityUniforms {
            var viewProjection: simd_float4x4
            /* Camera origin in world space — used by q3_entity_fragment
             * when tcGen>0 to compute the reflection vector for chrome
             * shaders (quad shell, regen, battlesuit). 16-byte aligned
             * via SIMD3 (w is padding). */
            var cameraPos: SIMD3<Float> = SIMD3<Float>(0, 0, 0)
            var cameraForward: SIMD3<Float> = SIMD3<Float>(1, 0, 0)
            /* 1.0 when the current draw's shader has `tcGen environment`.
             * Set per entity based on Q3_METAL_ENTITY_DRAWFLAG_TCGEN_ENV.
             * 0.0 otherwise — fragment keeps mesh ST coords. */
            var tcGen: Float = 0
            /* Time in seconds for tcMod scroll/rotate — matches
             * tess.shaderTime upstream. */
            var timeSeconds: Float = 0
            /* tcMod chain (stage 0). applyTcMod matches the world
             * fragment's types (1=scroll, 3=rotate — others clamp no-op
             * per the entity scope limitation). Rotate.x is packed as
             * `-degsPerSecond * π/180` so MSL cos/sin treat it as
             * radians/sec with Q3's CW sign convention. */
            var tcModCount: Int32 = 0
            /* Entity alphaFunc packed the same way the world pipeline
             * does (alphaTestThreshold helper): positive = discard if
             * texel.a < t; negative = discard if texel.a >= -t; zero =
             * no alpha test. Populated from Q3MetalTextureInfo.alphaFunc
             * per draw. Lives in the former padding slot so layout stays
             * 176 bytes total (16-aligned). */
            var alphaTestThreshold: Float = 0
            var tcModType: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            var tcModParams0: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            var tcModParams1: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            var tcModParams2: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            var tcModParams3: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            /* 0=identity (ignore Lambert, full bright), 1=vertex,
             * 2=lightingDiffuse, 3=wave. Chrome shells use identity.
             * Three padding UInt32s keep the struct 16-byte aligned
             * and stride = 192 so setFragmentBytes works. */
            var rgbGenMode: UInt32 = 0
            /* 0=identity (force alpha 1.0), 1=vertex, 3=wave.
             * Mirrors AGEN_IDENTITY. */
            var alphaGenMode: UInt32 = 0
            /* Wave function index for rgbGen wave: 1=sin, 2=triangle,
             * 3=square, 4=sawtooth, 5=inverseSawtooth (evalWave MSL
             * helper handles all five). Reuses the former pad slot. */
            var rgbWaveFunc: UInt32 = 1
            var alphaWaveFunc: UInt32 = 1
            /* rgbGen wave params (only consulted when rgbGenMode == 3):
             * (base, amp, phase, freq). GF_SIN only for minimal scope —
             * matches ioquake3 RB_CalcWaveColor: glow = clamp(base +
             * sin(2π*(phase + t*freq)) * amp, 0, 1); rgb = texel.rgb *
             * glow. */
            var rgbGenWaveParams: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            /* alphaGen wave params (only consulted when alphaGenMode
             * == 3): (base, amp, phase, freq). Matches RB_CalcWaveAlpha:
             * alpha = clamp(base + sin(...)*amp, 0, 1). */
            var alphaGenWaveParams: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            /* rgbGen const tint (.xyz) + alphaGen const (.w).
             * Upstream CGEN_CONST sets per-vertex rgb = constant color;
             * AGEN_CONST does the same for alpha. Fragment multiplies
             * texel.rgb by .xyz when rgbGenMode == 4 and texel.a by
             * .w when alphaGenMode == 4. Defaults to (1,1,1,1) so
             * a no-op for shaders that don't opt in. */
            var rgbConstColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1)
            /* refEntity_t.shader.rgba in [0,1]. Read by the entity
             * fragment for rgbGen=entity (mode 5) / oneMinusEntity (6)
             * and alphaGen=entity (5) / oneMinusEntity (6). Distinct
             * from the per-vertex `color` path because that has Lambert
             * diffuse already baked in by the C entity build loop;
             * this carries the un-Lambert'd, raw entity color. */
            var entityColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1)
            var fogColorDistance: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            var fogParams: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            var fogSurface: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
            /* 1 for GL_ONE/GL_ONE entity draws. These shaders are already
             * authored as full-bright additive effects; applying dynamic
             * lights to the source texture itself double-brightens muzzle
             * flashes and projectile cores. */
            var suppressDlights: UInt32 = 0
            /* 1 for sprites/effects whose source/PBR texture may be RGB-only
             * even though shader blending expects alpha from luminance. */
            var forceLuminanceAlpha: UInt32 = 0
            /* deformVertexes wave (shader-level, stage 0). When
             * deformWaveFunc != 0, q3_entity_vertex offsets the vertex
             * along its normal by:
             *   spread = 1 / div
             *   off    = (pos.x + pos.y + pos.z) * spread
             *   scale  = wave(func, base, amp, phase + off, freq, time)
             *   pos   += normal * scale
             * Mirrors the world pipeline's deform block (line ~1444).
             * Drives the powerups/quadWeapon halo (+0.5 unit constant
             * offset), powerups/quad (+3 unit), regen / battlesuit
             * shells. func index: 1=sin 2=triangle 3=square 4=sawtooth
             * 5=inverseSawtooth — same as evalWave. */
            var deformWaveFunc: UInt32 = 0
            var deformWaveDiv: Float = 1.0
            var deformWaveBase: Float = 0
            var deformWaveAmp: Float = 0
            var deformWavePhase: Float = 0
            var deformWaveFreq: Float = 0
            /* Entity-side mirror of WorldDrawUniforms.spriteAtlasParams.
             * RTX Remix sprite-sheet atlas (cols×rows grid of frames at
             * fps) for materials like textures/effects/envmapyel,
             * envmapgold, envmapbfg (chrome animations on health/armor
             * pickups), models/mapobjects/lamps/flare03, etc. When x>0
             * the entity fragment sub-rect-samples the current frame
             * using shader time. x=cols, y=rows, z=fps, w=pad. */
            var spriteAtlasParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            /* Mirror of WorldDrawUniforms.emissiveParams. .xyz = tint,
             * .w = intensity. (1,1,1,0) means "no emissive contribution". */
            var emissiveParams: SIMD4<Float> = SIMD4(1, 1, 1, 0)
            /* 2026-06-10: viewmodel-only PBR base floor.
             *   .x = floor strength (from r_pbr_viewmodel_floor, default 0)
             *   .y = viewmodel gate (1.0 when RF_DEPTHHACK draw, 0.0 otherwise)
             *   .z, .w = pad
             * MSL applies `base.rgb = max(base.rgb, texel.rgb * .x)` only
             * when `.y > 0.5`. Default of (0,0,0,0) means off and is a
             * no-op for world entities + HUD sub-pass draws. */
            var viewmodelParams: SIMD4<Float> = SIMD4(0, 0, 0, 0)
            /* USD-authored sun for entity/viewmodel normal/specular path.
             * Append-only: MSL EntityUniforms mirrors these three fields at
             * the tail. sunColor.w = 0 means use legacy hardcoded direction. */
            var sunDir: SIMD3<Float> = SIMD3<Float>(0.3, 0.5, 0.7)
            var sunIntensity: Float = 0
            var sunColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 0)
            /* 2026-06-19: additive-stage brightness cap (append-only tail,
             * mirrored at the end of MSL EntityUniforms). .x = max per-channel
             * output for additive/additive-full entity stages (from
             * r_rt_entity_additive_max). Non-additive draws set .x to a huge
             * value so the MSL `min()` is a no-op. Tames blown-out chrome
             * envmap / explosion FX that bleed bright through dark RT walls.
             * .y/.z/.w pad. Default (1e9, 0, 0, 0) = no clamp. */
            var additiveClampParams: SIMD4<Float> = SIMD4<Float>(1e9, 0, 0, 0)
            // Append-only; keep texture encoding separate from normal strength.
            var normalDecodeParams: SIMD4<Float> = .zero
            // x=inline brush, y=lightmap present, z=height UV scale.
            var brushMaterialParams: SIMD4<Float> = .zero
        }

        /* Fragment-side dlight block bound at buffer(2) for both world and
         * entity passes. Layout: count + 12B pad (align to 16), then up to
         * 128 Q3MetalLight entries (32B each). This is 4112B, just over
         * Metal's set*Bytes comfort zone, so bindDlightBlock uses a tiny
         * MTLBuffer when the block exceeds 4KB. */
        private static let dlightMaxCount = 128
        private static let dlightHeaderSize = 16
        private static let dlightBlockSize = dlightHeaderSize + dlightMaxCount * MemoryLayout<Q3MetalLight>.stride

        /* Builds and binds the dlight block into the given encoder's
         * fragment buffer slot in a single step. MUST do the bind inside
         * the `withUnsafeMutableBytes` closure — the raw pointer is only
         * valid for the closure's duration, and setFragmentBytes copies
         * immediately, so the sequence is safe. Previously this returned
         * a `[UInt8]` and the caller used `&block` in setFragmentBytes,
         * which bound the Array struct metadata (8-byte heap pointer +
         * counters) instead of the buffer contents — the fragment read
         * garbage as `count` and iterated 32 junk lights, producing red
         * flood artifacts during high-action frames. */
        private static func bindDlightBlock(snapshot: Q3MetalFrameSnapshot,
                                            encoder: MTLRenderCommandEncoder,
                                            device: MTLDevice?,
                                            index: Int,
                                            extra: [Q3MetalLight] = []) {
            var block = [UInt8](repeating: 0, count: dlightBlockSize)
            let engineCount = min(Int(snapshot.lightCount), dlightMaxCount)
            let extraCount = min(extra.count, dlightMaxCount - engineCount)
            block.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                base.bindMemory(to: UInt32.self, capacity: 1).pointee = UInt32(engineCount + extraCount)
                if engineCount > 0, let src = Q3MetalRenderer_GetLights() {
                    memcpy(base.advanced(by: dlightHeaderSize), src,
                           engineCount * MemoryLayout<Q3MetalLight>.stride)
                }
                if extraCount > 0 {
                    extra.withUnsafeBytes { ex in
                        memcpy(base.advanced(by: dlightHeaderSize + engineCount * MemoryLayout<Q3MetalLight>.stride),
                               ex.baseAddress!, extraCount * MemoryLayout<Q3MetalLight>.stride)
                    }
                }
                if dlightBlockSize <= 4096 {
                    encoder.setFragmentBytes(base, length: dlightBlockSize, index: index)
                } else if let device,
                          let buffer = device.makeBuffer(bytes: base,
                                                         length: dlightBlockSize,
                                                         options: .storageModeShared) {
                    buffer.label = "Q3.dlightBlock.128"
                    encoder.setFragmentBuffer(buffer, offset: 0, index: index)
                } else {
                    // Should not happen on normal draw paths; bind a zero-count
                    // header rather than overrunning setFragmentBytes.
                    var zero = [UInt8](repeating: 0, count: dlightHeaderSize)
                    zero.withUnsafeMutableBytes { z in
                        if let zbase = z.baseAddress {
                            encoder.setFragmentBytes(zbase, length: dlightHeaderSize, index: index)
                        }
                    }
                }
            }
        }

        /// Raster-side light pop: the nearest authored Remix lights converted
        /// into static dlights so world surfaces, pickups, and the viewmodel
        /// react to map lighting even outside RT mode. Cached per frame.
        private var bakedDlights: [Q3MetalLight] = []
        private var bakedDlightsFrame: UInt32 = .max
        private func currentBakedDlights() -> [Q3MetalLight] {
            if bakedDlightsFrame == debugFrameCounter { return bakedDlights }
            bakedDlightsFrame = debugFrameCounter
            bakedDlights = []
            guard Q3_RTLights() != 0, !rtLightsCPU.isEmpty,
                  let sv = Q3MetalRenderer_GetSceneView()?.pointee else { return bakedDlights }
            let cam = SIMD3<Float>(sv.viewOrigin.0, sv.viewOrigin.1, sv.viewOrigin.2)
            let scale = Q3_RTLightScale()
            // Score = intensity / d²; take the strongest 10 local lights.
            var scored: [(Float, Int)] = []
            scored.reserveCapacity(rtLightsCPU.count)
            for (idx, l) in rtLightsCPU.enumerated() where l.dirType.w > 0.5 {
                let d = SIMD3<Float>(l.posRadius.x, l.posRadius.y, l.posRadius.z) - cam
                let d2 = max(simd_dot(d, d), 1.0)
                scored.append((l.colorIntensity.w / d2, idx))
            }
            scored.sort { $0.0 > $1.0 }
            for (_, idx) in scored.prefix(10) {
                let l = rtLightsCPU[idx]
                let intensity = l.colorIntensity.w * scale
                let radius = min(max(80.0 + 14.0 * sqrt(max(intensity, 0)), 120.0), 700.0)
                let bright = min(intensity * 0.01, 1.0) * 0.8
                guard bright > 0.01 else { continue }
                bakedDlights.append(Q3MetalLight(
                    origin: (l.posRadius.x, l.posRadius.y, l.posRadius.z),
                    radius: radius,
                    color: (l.colorIntensity.x * bright,
                            l.colorIntensity.y * bright,
                            l.colorIntensity.z * bright),
                    _pad: 0))
            }
            return bakedDlights
        }

        private let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        float3 q3DecodeNormal(float3 sampled, float encoding) {
            // BC5 has no blue channel. Reconstruct the positive tangent Z;
            // RGB textures (including flat fallbacks) retain their own Z.
            if (encoding > 0.5) {
                bool signedBC5 = encoding > 1.5 && encoding < 2.5;
                float2 xy = signedBC5 ? sampled.xy : sampled.xy * 2.0 - 1.0;
                if (encoding > 2.5 && encoding < 3.5) xy.y = -xy.y;
                return float3(xy, sqrt(max(0.0, 1.0 - dot(xy, xy))));
            }
            return sampled * 2.0 - 1.0;
        }

        struct VertexIn {
            float2 position;
            float2 texCoord;
            float4 color;
        };

        struct Uniforms {
            float4x4 projection;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
            float4 color;
        };

        vertex VertexOut q3_ui_vertex(const device VertexIn *vertices [[buffer(0)]],
                                      constant Uniforms &uniforms [[buffer(1)]],
                                      uint vertexID [[vertex_id]]) {
            VertexOut out;
            VertexIn inVertex = vertices[vertexID];
            out.position = uniforms.projection * float4(inVertex.position, 0.0, 1.0);
            out.texCoord = inVertex.texCoord;
            out.color = inVertex.color;
            return out;
        }

        fragment float4 q3_ui_fragment(VertexOut in [[stage_in]],
                                       texture2d<float> colorTexture [[texture(0)]],
                                       sampler textureSampler [[sampler(0)]]) {
            constexpr sampler fallbackSampler(filter::linear, address::clamp_to_edge);
            float4 texel = colorTexture.sample(textureSampler, in.texCoord);
            return texel * in.color;
        }

        struct WorldVertexIn {
            float3 position;
            float2 texCoord;
            float2 lightmapTexCoord;
            float3 normal;
            float4 color;
            float4 autospriteCenter;
            float4 autospriteLongAxis;
            // Per-vertex CGEN_LIGHTING_DIFFUSE (ambient + directed*Lambert
            // from the BSP lightgrid). Used by the fragment via WorldVertexOut.
            float3 lightingDiffuse;
        };

        struct WorldUniforms {
            float4x4 viewProjection;
            // Match Swift SIMD3 storage (16 bytes), including the explicit scalar pads.
            float3 cameraPos;
            float _pad;
            float3 cameraRight;
            float _padR;
            float3 cameraUp;
            float _padU;
            // USD sun (slot 0 of per-map light buffer when DistantLight).
            // sunColor.w 0=fall back to hardcoded sunDir; 1=use sunDir.
            float3 sunDir;
            float sunIntensity;
            float4 sunColor;
            float4x4 sunShadowMatrix;
            // x=bias, y=strength, z=texelSize, w=enabled
            float4 sunShadowParams;
        };

        struct FogVolumeUniforms {
            float4x4 viewProjection;
            float4x4 inverseViewProjection;
            // Swift SIMD3 occupies 16 bytes before the explicit _pad.
            // Keep this aligned: packed_float3 shifts every fog field by 16 bytes.
            float3 cameraPos;
            float _pad;
            float4 fogColorDistance;
            float4 boundsMin;
            float4 boundsMax;
            float4 fogSurface;
            float4 fogParams;
        };

        struct FogVolumeOut {
            float4 position [[position]];
            float2 ndc;
        };

        float3 q3ResolvedFogColor(float3 fogRGB) {
            /* Task #19: pass the AUTHORED fogparms color through unmodified.
             * The old `< 0.001 → float3(0.36)` grey fallback assumed black
             * fog meant "parse failed", but vanilla shaders genuinely author
             * black fog (nvidia.shader `fogparms ( 0 0 0 ) 1024`, sfx.shader
             * xblackfog/xfinalfog/darkness) — the fallback turned those into
             * the white/grey slabs and wall bands seen on q3dm4 and the
             * NV15 chapel. If a fog ever renders the WRONG color now, the
             * parse-site + load-site `[Q3-FOG]` lines in q3_diag.log give
             * ground truth — fix the parse, not the shader output. */
            return max(fogRGB, 0.0);
        }

        vertex FogVolumeOut q3_fog_volume_vertex(uint vertexID [[vertex_id]],
                                                 constant FogVolumeUniforms &uniforms [[buffer(1)]]) {
            const float2 positions[3] = {
                float2(-1.0, -1.0),
                float2( 3.0, -1.0),
                float2(-1.0,  3.0)
            };
            FogVolumeOut out;
            float2 p = positions[vertexID];
            out.position = float4(p, 0.0, 1.0);
            out.ndc = p;
            return out;
        }

        fragment float4 q3_fog_volume_fragment(FogVolumeOut in [[stage_in]],
                                               constant FogVolumeUniforms &uniforms [[buffer(1)]],
                                               depth2d<float> sceneDepth [[texture(0)]]) {
            constexpr sampler depthSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
            float2 depthSize = float2(float(sceneDepth.get_width()), float(sceneDepth.get_height()));
            float2 uv = (in.position.xy + float2(0.5)) / max(depthSize, float2(1.0));
            float sceneZ = sceneDepth.sample(depthSampler, uv);

            float3 bmin = uniforms.boundsMin.xyz;
            float3 bmax = uniforms.boundsMax.xyz;
            float4 farH = uniforms.inverseViewProjection * float4(in.ndc.xy, 1.0, 1.0);
            float3 farWorld = farH.xyz / max(farH.w, 1e-6);
            float3 origin = float3(uniforms.cameraPos);
            float3 dir = normalize(farWorld - origin);
            float3 safeDir = select(float3(1e-6), dir, abs(dir) > float3(1e-6));
            float3 invDir = 1.0 / safeDir;
            float3 t0 = (bmin - origin) * invDir;
            float3 t1 = (bmax - origin) * invDir;
            float3 tsmaller = min(t0, t1);
            float3 tbigger = max(t0, t1);
            float tEnter = max(max(tsmaller.x, tsmaller.y), tsmaller.z);
            float tExit = min(min(tbigger.x, tbigger.y), tbigger.z);
            float start = max(tEnter, 0.0);

            /* Clamp the ray-box integration to the scene depth.  The earlier
             * full-screen ray-box drew the whole fog box even when a wall or
             * ceiling was in front of it, making the mist look like a huge
             * misaligned box.  Reconstructing the visible world point keeps
             * the same true-volume behavior but stops at the first rendered
             * surface, matching how OpenGL Q3 fog is occluded by BSP depth. */
            float sceneT = 1.0e20;
            if (sceneZ < 0.999999) {
                float4 sceneH = uniforms.inverseViewProjection * float4(in.ndc.xy, sceneZ, 1.0);
                float3 sceneWorld = sceneH.xyz / max(sceneH.w, 1e-6);
                sceneT = max(dot(sceneWorld - origin, dir), 0.0);
            }
            float end = min(tExit, sceneT);
            float segment = max(end - start, 0.0);
            if (segment <= 0.0) {
                return float4(0.0);
            }

            float density = uniforms.fogParams.x > 0.0 ? uniforms.fogParams.x : 0.0013;
            float alpha = saturate(1.0 - exp(-segment * density));
            float3 fogRGB = q3ResolvedFogColor(uniforms.fogColorDistance.xyz);
            return float4(fogRGB, alpha);
        }

        struct WorldVertexOut {
            float4 position [[position]];
            float2 texCoord;
            float2 lightmapTexCoord;
            float4 color;
            // World-space vertex position. Needed so the fragment can
            // compute linear view distance for fog. Interpolated with
            // perspective correction automatically.
            float3 worldPos;
            // World-space vertex normal (smooth-interpolated). Zero
            // when the source path didn't supply normals — fragment
            // detects that and falls back to dfdx/dfdy face derivation.
            float3 worldNormal;
            // Per-vertex CGEN_LIGHTING_DIFFUSE — ambient + directed*Lambert
            // from the BSP lightgrid sampled at the vertex's world pos.
            // Smooth-interpolated; consumed by ComputeRGBGen mode 2.
            float3 lightingDiffuse;
            float2 fogTexCoord; // Native Q3 computes S/T at vertices.
        };

        /* Dynamic point light, matches C Q3MetalLight. */
        struct MSLLight {
            packed_float3 origin;
            float radius;
            packed_float3 color;
            float _pad;
        };

        /* Fragment-buffer(2) dlight block. count first, 12-byte pad aligns
         * the lights array to 16-byte boundary. */
        struct DLightBlock {
            uint count;
            uint _pad0;
            uint _pad1;
            uint _pad2;
            MSLLight lights[128];
        };

        /* Apply additive dlight contribution to a lit color. Each light is
         * a radial falloff: (1 - dist/radius)^2, clamped and scaled by color.
         * Called unconditionally by world + entity fragments except where the
         * stage blend mode explicitly masks it (filter/multiply would darken
         * the screen if we added to already-multiplied output). */
        float3 applyDlights(float3 lit,
                            float3 worldPos,
                            float3 surfaceNormal,
                            constant DLightBlock &block) {
            uint count = min(block.count, 128u);
            float3 accum = float3(0.0);
            float3 n = surfaceNormal;
            float nLen = length(n);
            bool hasNormal = nLen > 1e-4;
            if (hasNormal) {
                n /= nLen;
            }
            for (uint i = 0; i < count; ++i) {
                MSLLight L = block.lights[i];
                float r = max(L.radius, 1.0);
                float3 d = worldPos - float3(L.origin);
                float dist = length(d);
                float atten = saturate(1.0 - dist / r);
                atten = atten * atten;
                if (hasNormal && dist > 1e-4) {
                    /* Q3 dynamic lights are projected onto surfaces in an
                     * extra pass, not added as omnidirectional ambient. A
                     * normal-facing term prevents rocket/flame dlights from
                     * flooding through back sides and adjacent thin geometry
                     * while still leaving a small wrap term for curved meshes. */
                    float facing = saturate(dot(n, normalize(-d)));
                    atten *= (0.15 + 0.85 * facing);
                }
                accum += float3(L.color) * atten * 0.65;
            }
            /* Clamp accumulated contribution so stacked explosions don't
             * white out the scene. Dynamic lights are a polish layer over
             * baked lightmaps, not a replacement for Q3's projected dlight
             * pass. */
            accum = min(accum, float3(0.85));
            return lit + accum;
        }

        /* GGX specular from the same local-light block used by applyDlights.
         * The legacy Q3 contribution above is deliberately retained as the
         * entity's diffuse carrier; this helper adds only the missing
         * view-dependent response, which is essential for metallic=1
         * viewmodels in maps without a distant sun. */
        float3 entityDlightSpecular(float3 worldPos,
                                    float3 worldNormal,
                                    float3 viewDir,
                                    float roughness,
                                    float3 F0,
                                    constant DLightBlock &block) {
            uint count = min(block.count, 128u);
            float3 N = normalize(worldNormal);
            float3 V = normalize(viewDir);
            float NdotV = max(dot(N, V), 0.001);
            float alpha = max(roughness * roughness, 0.0625);
            float alpha2 = alpha * alpha;
            float3 accum = float3(0.0);
            for (uint i = 0; i < count; ++i) {
                MSLLight light = block.lights[i];
                float3 toLight = float3(light.origin) - worldPos;
                float dist = length(toLight);
                float radius = max(light.radius, 1.0);
                if (dist <= 1e-4 || dist >= radius) continue;
                float3 L = toLight / dist;
                float NdotL = max(dot(N, L), 0.0);
                if (NdotL <= 0.0) continue;
                float3 halfVector = V + L;
                float halfLength = length(halfVector);
                if (halfLength <= 1e-4) continue;
                float3 H = halfVector / halfLength;
                float NdotH = max(dot(N, H), 0.0);
                float VdotH = max(dot(V, H), 0.0);

                float d = (NdotH * alpha2 - NdotH) * NdotH + 1.0;
                float D = alpha2 / (M_PI_F * d * d + 1e-6);
                float Vis_SmithV = NdotL * (NdotV * (1.0 - alpha) + alpha);
                float Vis_SmithL = NdotV * (NdotL * (1.0 - alpha) + alpha);
                float G = 0.5 / max(Vis_SmithV + Vis_SmithL, 1e-6);
                float3 F = F0 + (float3(1.0) - F0) * pow(1.0 - VdotH, 5.0);

                float atten = saturate(1.0 - dist / radius);
                atten *= atten;
                atten *= (0.15 + 0.85 * NdotL);
                float3 radiance = float3(light.color) * atten * 0.65;
                accum += D * F * G * radiance * NdotL;
            }
            return min(accum, float3(1.0));
        }

        struct WorldDrawUniforms {
            float tcGen;
            int tcModCount;
            float rgbGen;
            float alphaGen;
            float blendMode;
            float timeSeconds;
            uint rgbWaveFunc;
            uint alphaWaveFunc;
            uint _wavePad;
            float4 tcModType;
            float4 tcModParams0;
            float4 tcModParams1;
            float4 tcModParams2;
            float4 tcModParams3;
            float4 rgbWaveParams;
            float4 alphaWaveParams;
            // CGEN_CONST tint + AGEN_CONST alpha. .xyz = const rgb, .w = const alpha.
            float4 rgbConstColor;
            // CGEN_ENTITY rgb + AGEN_ENTITY alpha. .xyz = entity rgb, .w = entity alpha.
            float4 entityColor;
            // Fog: xyz = color, w = distance (world units). w == 0 ⇒
            // no fog applies to this draw, fragment skips the mix.
            float4 fogColorDistance;
            // x = tcScale, y = has fog boundary surface.
            float4 fogParams;
            float4 fogSurface;
            // RTX Remix sprite-sheet atlas. .x=cols (0=no atlas),
            // .y=rows, .z=fps, .w=pad. World fragment remaps UV to
            // sub-rect when cols>0 (see albedo sample site).
            float4 spriteAtlasParams;
            // Emissive contribution. .xyz = sRGB tint, .w = intensity.
            // When .w > 0 the world fragment samples emissiveTexture and
            // adds (sample.rgb * tint * intensity) to finalColor.rgb.
            float4 emissiveParams;
            // tcGen vector basis. Only consulted when tcGen == 2.
            // s = dot(worldPos, tcGenVec0.xyz), t = dot(worldPos, tcGenVec1.xyz).
            float4 tcGenVec0;
            float4 tcGenVec1;
            // deformVertexes wave (shader-level). func 0 = no deform.
            uint  deformWaveFunc;
            float deformWaveDiv;
            float deformWaveBase;
            float deformWaveAmp;
            float deformWavePhase;
            float deformWaveFreq;
            uint  deformMoveFunc;
            float3 deformMoveVector;
            float deformMoveBase;
            float deformMoveAmp;
            float deformMovePhase;
            float deformMoveFreq;
            // deformVertexes bulge — see Swift WorldDrawUniforms / world
            // vertex shader for math + rationale.
            float deformBulgeWidth;
            float deformBulgeHeight;
            float deformBulgeSpeed;
            // deformVertexes autosprite mode (1=autosprite, 2=autoSprite2,
            // 0=none).
            uint  autospriteMode;
            float debugMode;
            float forceWhiteVertColor;
            float alphaTestThreshold;
            float fogOnly;
            float stageUsesLightmap;
            float drawHasLightmapStage;
            float pbrRoughness;
            float pbrMetallic;
            float _pad0;
            // Parallax params — fixed offset, mirrors Swift.
            // .x = scale (0 = off), .y/.z = pad, .w = debug tint gate.
            float4 parallaxParams;
            float4 normalDecodeParams; // x=0 RGB, 1 BC5 UNORM, 2 BC5 SNORM
            float4 classicMaskedAdditiveParams; // matching append-only Swift tail
        };

        /* Shared wave-function evaluator. Mirrors ioquake3's TableForFunc
         * + WAVEVALUE: phase wraps to [0,1), per-wave-shape value in
         * [-1,1] (sin/square/triangle) or [0,1] (sawtooth variants),
         * scaled by amplitude and offset by base. func: 1=sin,
         * 2=triangle, 3=square, 4=sawtooth, 5=inverse_sawtooth;
         * anything else falls back to sin. */
        float evalWave(uint func, float base, float amp, float phase, float freq, float timeSeconds) {
            float t = phase + timeSeconds * freq;
            float f = fract(t);
            float w;
            if (func == 3u) {
                w = (f < 0.5) ? 1.0 : -1.0;
            } else if (func == 4u) {
                w = f;
            } else if (func == 5u) {
                w = 1.0 - f;
            } else if (func == 2u) {
                /* triangle: 0 → 1 → 0 → -1 → 0 over one period */
                w = (f < 0.25) ? (4.0 * f)
                  : (f < 0.5)  ? (2.0 - 4.0 * f)
                  : (f < 0.75) ? (2.0 - 4.0 * f)
                               : (4.0 * f - 4.0);
            } else { /* 1=sin and fallback */
                w = sin(2.0 * 3.14159265 * f);
            }
            return base + w * amp;
        }

        /* ComputeRGBGen — exact ioq3 ComputeColors mapping using the
         * CURRENT Metal parser numbering at metal_renderer_stub.c:5503-
         * 5520. (Spec-literal CGEN_* numbering forbidden by the
         * directive's "DO NOT modify parser" rule.)
         *   0 IDENTITY         → (1,1,1)
         *   1 VERTEX/EXACTVERTEX → vertexColor
         *   2 LIGHTING_DIFFUSE → vertexColor   (BSP-baked diffuse already
         *                        lives in the per-vertex color stream;
         *                        ioq3 RB_CalcDiffuseColor recomputes
         *                        Lambert per-frame, but world surfaces
         *                        on iPad use the pre-baked path)
         *   3 WAVEFORM         → float3(waveVal) (replaces; doesn't
         *                        multiply by vertexColor — matches ioq3)
         *   4 CONST            → constColor.rgb
         *   5 ENTITY           → entityColor
         *   6 ONE_MINUS_ENTITY → (1,1,1) - entityColor
         *   7 IDENTITY_LIGHTING → (1,1,1) (parser doesn't emit; safety net)
         */
        float3 ComputeRGBGen(int rgbGen,
                             float3 vertexColor,
                             float4 constColor,
                             float3 entityColor,
                             float3 lightingDiffuse,
                             float waveVal) {
            switch (rgbGen) {
                case 1: return vertexColor;
                /* case 2 LIGHTING_DIFFUSE: per-vertex value pre-baked at
                 * world load by EmitWorldVertex calling SampleLightgrid +
                 * Lambert against the vertex normal (mirrors ioq3
                 * RB_CalcDiffuseColor / R_LightForPoint applied to world
                 * surfaces). Caller passes in.lightingDiffuse. */
                case 2: return lightingDiffuse;
                case 3: return float3(waveVal);
                case 4: return constColor.rgb;
                case 5: return entityColor;
                case 6: return float3(1.0) - entityColor;
                case 0: case 7: default: return float3(1.0);
            }
        }

        /* ComputeAlphaGen — ioq3 alphaGen, current Metal parser numbering
         * (parser switch at metal_renderer_stub.c:5578-5589).
         *   0 IDENTITY         → 1.0
         *   1 VERTEX           → vertexAlpha
         *   3 WAVEFORM         → waveVal
         *   4 CONST            → constAlpha
         *   5 ENTITY           → entityAlpha
         *   6 ONE_MINUS_ENTITY → 1.0 - entityAlpha
         */
        float ComputeAlphaGen(int alphaGen,
                              float vertexAlpha,
                              float constAlpha,
                              float entityAlpha,
                              float waveVal) {
            switch (alphaGen) {
                case 1: return vertexAlpha;
                case 7: return vertexAlpha; // portal range evaluated per vertex
                case 3: return waveVal;
                case 4: return constAlpha;
                case 5: return entityAlpha;
                case 6: return 1.0 - entityAlpha;
                case 0: default: return 1.0;
            }
        }

        float2 applyTcMod(float2 uv, float3 worldPos, int type, float4 params, float timeSeconds) {
            if (type == 1) {
                float2 adj = params.xy * timeSeconds;
                adj -= floor(adj);
                return uv + adj;
            } else if (type == 2) {
                float s = sin(timeSeconds * params.w) * params.y;
                return uv + float2(s, s);
            } else if (type == 3) {
                /* Params are signed degrees/second. Convert exactly once. */
                float degrees = fmod(params.x * timeSeconds, 360.0);
                float a = degrees * (3.14159265 / 180.0);
                float c = cos(a);
                float s = sin(a);
                float2 p = uv - 0.5;
                return float2(p.x * c - p.y * s, p.x * s + p.y * c) + 0.5;
            } else if (type == 4) {
                return uv * params.xy;
            } else if (type == 5) {
                /* Turbulent: upstream RB_CalcTurbulentTexCoords samples
                 * tr.sinTable with world-space xyz as the domain, NOT UV
                 * space. params = (amp, freq, phase, _). The expression
                 * `1/128 * 0.125 = 1/1024` matches upstream's world-unit
                 * scale so e.g. a 1024-unit-wide lava pool sees one full
                 * sin cycle of perturbation in-plane. */
                float amp = params.x;
                float freq = params.y;
                float phase = params.z;
                float now = fract(phase + timeSeconds * freq);
                float kX = (worldPos.x + worldPos.z) * (1.0 / 1024.0) + now;
                float kY = worldPos.y * (1.0 / 1024.0) + now;
                float twoPi = 2.0 * 3.14159265;
                return uv + float2(sin(kX * twoPi) * amp,
                                   sin(kY * twoPi) * amp);
            } else if (type == 6) {
                /* stretch: sin-wave zoom about texture center.
                 * params = (base, amp, phase, freq). Mirrors
                 * RB_CalcStretchTexCoords: eval = base + sin(2π(phase +
                 * t*freq)) * amp; p = 1/eval; dst = (uv-0.5)*p + 0.5.
                 * Guard eval==0 since upstream would divide by zero on
                 * an ill-configured shader; nudge to 1.0 to keep UVs
                 * sane and matching identity. */
                float angle = 2.0 * 3.14159265 * (params.z + timeSeconds * params.w);
                float eval = params.x + sin(angle) * params.y;
                if (abs(eval) < 0.0001) eval = 1.0;
                float p = 1.0 / eval;
                return (uv - 0.5) * p + 0.5;
            } else if (type == 7) {
                return float2(
                    uv.x * params.x + uv.y * params.y,
                    uv.x * params.z + uv.y * params.w
                );
            } else if (type == 8) {
                return uv + params.xy;
            }
            return uv;
        }

        /* Stock Q3's fog is sampled from a 256x32 fog ramp image whose
         * texels are generated by R_FogFactor() (see ioq3 tr_shade_calc.c).
         * The previous depth-based sqrt(saturate(depth*fogParams.x))
         * approximation returned a SINGLE coordinate that ignored the
         * fog-volume plane, which made q3dm4's pit fog render as a flat
         * white quad covering the whole surface. This version emulates
         * the actual image sample via bilinear filtering and the
         * fogSurface plane clip, matching what stock GL produces.
         * Ported from /tmp/q3_deepseek_overscope.patch. */

        float q3FogDirectFactor(float sCoord, float tCoord) {
            float s = sCoord - (1.0 / 512.0);
            float t = tCoord;
            if (s < 0.0 || t < (1.0 / 32.0)) {
                return 0.0;
            }
            if (t < (31.0 / 32.0)) {
                s *= (t - 1.0 / 32.0) / (30.0 / 32.0);
            }
            s *= 8.0;
            return sqrt(saturate(s));
        }
        float q3FogImageFactor(float sCoord, float tCoord) {
            /* Emulate linear sampling of tr.fogImage (FOG_S=256, FOG_T=32,
             * clamp-to-edge). The direct R_FogFactor approximation alone
             * returned exactly zero at T=1/32, which made q3dm4's visible
             * fog surface disappear even though stock GL samples halfway
             * into the first non-zero fog-image row. */
            constexpr float fogS = 256.0;
            constexpr float fogT = 32.0;
            float u = clamp(sCoord, 0.0, 1.0) * fogS - 0.5;
            float v = clamp(tCoord, 0.0, 1.0) * fogT - 0.5;
            float u0f = floor(u);
            float v0f = floor(v);
            float fu = clamp(u - u0f, 0.0, 1.0);
            float fv = clamp(v - v0f, 0.0, 1.0);
            float u0 = (clamp(u0f, 0.0, fogS - 1.0) + 0.5) / fogS;
            float u1 = (clamp(u0f + 1.0, 0.0, fogS - 1.0) + 0.5) / fogS;
            float v0 = (clamp(v0f, 0.0, fogT - 1.0) + 0.5) / fogT;
            float v1 = (clamp(v0f + 1.0, 0.0, fogT - 1.0) + 0.5) / fogT;
            float a00 = q3FogDirectFactor(u0, v0);
            float a10 = q3FogDirectFactor(u1, v0);
            float a01 = q3FogDirectFactor(u0, v1);
            float a11 = q3FogDirectFactor(u1, v1);
            return mix(mix(a00, a10, fu), mix(a01, a11, fu), fv);
        }
        struct Q3FogTexCoord { float s; float t; };
        Q3FogTexCoord q3FogTexCoords(float3 worldPos,
                                     constant WorldUniforms &uniforms,
                                     constant WorldDrawUniforms &drawUniforms) {
            Q3FogTexCoord out;
            out.s = -1.0;
            out.t = 0.0;
            if (drawUniforms.fogColorDistance.w <= 0.0 ||
                drawUniforms.fogParams.x <= 0.0) {
                return out;
            }
            // Q3 axis[1] is left; Swift stores cameraRight = -axis[1].
            // up x right therefore recovers axis[0] (forward). Reversing
            // this cross product made S negative for visible surfaces.
            float3 forward = normalize(cross(float3(uniforms.cameraUp),
                                             float3(uniforms.cameraRight)));
            float s = dot(worldPos - float3(uniforms.cameraPos), forward) *
                      drawUniforms.fogParams.x + (1.0 / 512.0);
            float t = 31.0 / 32.0;
            if (drawUniforms.fogParams.y > 0.5) {
                /* ioq3 stores fog.surface[3] as -plane.dist, then
                 * RB_CalcFogTexCoords builds fogDepthVector[3] as
                 * -fog->surface[3] for world geometry. The sign flip
                 * (-surface.w, was +surface.w earlier) treats cameras
                 * above q3dm4's low fog volume as inside, so the real
                 * pit fog is no longer clipped away. */
                float4 surface = drawUniforms.fogSurface;
                t = dot(worldPos, surface.xyz) - surface.w;
                float eyeT = dot(float3(uniforms.cameraPos), surface.xyz) - surface.w;
                if (eyeT < 0.0) {
                    if (t < 1.0) {
                        t = 1.0 / 32.0;
                    } else {
                        t = 1.0 / 32.0 + (30.0 / 32.0 * t) / (t - eyeT);
                    }
                } else {
                    t = (t < 0.0) ? (1.0 / 32.0) : (31.0 / 32.0);
                }
            }
            out.s = s;
            out.t = t;
            return out;
        }
        float q3InterpolatedFogFactor(float2 st) {
            if (st.x < 0.0 || st.y < (1.0 / 32.0)) { return 0.0; }
            return saturate(q3FogImageFactor(st.x, st.y));
        }

        struct EntityVertexIn {
            float3 position;
            float2 texCoord;
            float4 color;
            float3 normal;
            float2 lightmapTexCoord;
        };
        // Both uploadEntityBuffers and drawFlarePass convert packed C bridge
        // vertices to GPUEntityVertex. Keep this aligned layout in sync with
        // that Swift type; consuming Q3MetalEntityVertex directly reads beyond
        // the flare buffer (56-byte C stride versus 80-byte GPU stride).

        struct EntityUniforms {
            float4x4 viewProjection;
            /* Mirrors Swift-side struct — MSL packs float3 on 16-byte
             * boundaries, so the explicit pads keep offsets aligned with
             * the Swift layout. Read by q3_entity_fragment for tcGen env. */
            float3 cameraPos;
            float3 cameraForward;
            float  tcGen;
            float  timeSeconds;
            int    tcModCount;
            float  alphaTestThreshold;
            float4 tcModType;
            float4 tcModParams0;
            float4 tcModParams1;
            float4 tcModParams2;
            float4 tcModParams3;
            uint rgbGenMode;
            uint alphaGenMode;
            uint rgbWaveFunc;
            uint alphaWaveFunc;
            float4 rgbGenWaveParams;
            float4 alphaGenWaveParams;
            float4 rgbConstColor;
            float4 entityColor;
            float4 fogColorDistance;
            float4 fogParams;
            float4 fogSurface;
            uint suppressDlights;
            uint forceLuminanceAlpha;
            /* deformVertexes wave (shader-level). Applied in
             * q3_entity_vertex when deformWaveFunc != 0. Matches the
             * world pipeline's deform formula exactly. */
            uint  deformWaveFunc;
            float deformWaveDiv;
            float deformWaveBase;
            float deformWaveAmp;
            float deformWavePhase;
            float deformWaveFreq;
            // RTX Remix sprite-sheet atlas. .x=cols (0=no atlas), .y=rows,
            // .z=fps, .w=pad. Entity fragment remaps UV when cols>0.
            float4 spriteAtlasParams;
            // Emissive contribution. .xyz = sRGB tint, .w = intensity.
            // Same semantics as WorldDrawUniforms.emissiveParams.
            float4 emissiveParams;
            // 2026-06-10: viewmodel-only PBR base-color floor.
            // .x = floor strength (r_pbr_viewmodel_floor, default 0)
            // .y = viewmodel gate (1.0 for RF_DEPTHHACK, 0.0 otherwise)
            // .z, .w = pad. Fragment applies `base.rgb = max(base.rgb,
            // texel.rgb * .x)` only when `.y > 0.5`. Layout MUST match
            // Swift `EntityUniforms.viewmodelParams` (placed AFTER
            // emissiveParams) — moving this above emissiveParams scrambles
            // the GPU read offsets.
            float4 viewmodelParams;
            // USD-authored sun for entity/viewmodel normal/specular path.
            // sunColor.w = 0: use legacy hardcoded entity sun.
            float3 sunDir;
            float sunIntensity;
            float4 sunColor;
            // 2026-06-19: additive-stage brightness cap. .x = max per-channel
            // output for additive entity stages (no-op when .x is huge).
            float4 additiveClampParams;
            float4 normalDecodeParams;
            float4 brushMaterialParams;
        };

        float2 q3EntityFogTexCoords(float3 worldPos,
                                constant EntityUniforms &uniforms) {
            if (uniforms.fogColorDistance.w <= 0.0 ||
                uniforms.fogParams.x <= 0.0) {
                return float2(-1.0, 0.0);
            }

            float s = dot(worldPos - uniforms.cameraPos,
                          normalize(uniforms.cameraForward)) *
                      uniforms.fogParams.x + (1.0 / 512.0);
            float t = 31.0 / 32.0;

            if (uniforms.fogParams.y > 0.5) {
                float4 surface = uniforms.fogSurface;
                t = dot(worldPos, surface.xyz) - surface.w;
                float eyeT = dot(uniforms.cameraPos, surface.xyz) - surface.w;
                if (eyeT < 0.0) {
                    if (t < 1.0) {
                        t = 1.0 / 32.0;
                    } else {
                        t = 1.0 / 32.0 + (30.0 / 32.0 * t) / (t - eyeT);
                    }
                } else {
                    t = (t < 0.0) ? (1.0 / 32.0) : (31.0 / 32.0);
                }
            }

            return float2(s, t);
        }

        struct EntityVertexOut {
            float4 position [[position]];
            float2 texCoord;
            float4 color;
            // World-space position — entity verts are pre-transformed to
            // world space C-side so this is a direct pass-through.
            float3 worldPos;
            // World-space normal. Zero vector means "no normal supplied"
            // (sprite / beam / synthetic overlay); the fragment falls
            // back to a flat face normal via dfdx/dfdy of worldPos.
            float3 normal;
            float2 fogTexCoord;
            float2 lightmapTexCoord;
        };

        vertex WorldVertexOut q3_world_vertex(const device WorldVertexIn *vertices [[buffer(0)]],
                                              constant WorldUniforms &uniforms [[buffer(1)]],
                                              constant WorldDrawUniforms &drawUniforms [[buffer(2)]],
                                              uint vertexID [[vertex_id]]) {
            WorldVertexOut out;
            WorldVertexIn inVertex = vertices[vertexID];
            float3 worldPos = inVertex.position;
            /* deformVertexes wave: shader-level position deform.
             *   spread = 1 / div
             *   off    = (xyz.x + xyz.y + xyz.z) * spread
             *   scale  = wave(func, base, amp, phase + off, freq, time)
             *   pos   += normal * scale
             * Mirrors ioq3 DeformVertex_Wave (tr_shade_calc.c). func == 0
             * means no deform — common path branchless on most vertices
             * because the uniform value is constant per draw.
             *
             * Skip when length(normal) is near zero (legacy verts that
             * didn't fill the normal slot) to avoid a NaN axis. */
            if (drawUniforms.deformWaveFunc != 0u) {
                float3 n = inVertex.normal;
                float nLen = length(n);
                if (nLen > 1e-4) {
                    n /= nLen;
                    float spread = 1.0 / drawUniforms.deformWaveDiv;
                    float off = (worldPos.x + worldPos.y + worldPos.z) * spread;
                    float scale = evalWave(drawUniforms.deformWaveFunc,
                                           drawUniforms.deformWaveBase,
                                           drawUniforms.deformWaveAmp,
                                           drawUniforms.deformWavePhase + off,
                                           drawUniforms.deformWaveFreq,
                                           drawUniforms.timeSeconds);
                    worldPos += n * scale;
                }
            }
            /* deformVertexes bulge — per-vertex ST-coord-driven sine
             * displacement along normal. Closes the q3dm4 gothic_block /
             * wallhead organic tube/vein decoration gap (PC has them
             * undulating; iOS rendered them static because bulge was
             * silently unimplemented). Mirrors ioq3 RB_DeformTessGeometry
             * DEFORM_BULGE case from tr_shade_calc.c:
             *   phase = st.s * bulgeWidth + time * bulgeSpeed
             *   scale = sin(phase) * bulgeHeight
             *   pos  += normal * scale
             * Gated on bulgeWidth > 0 because canonical Q3 shaders only
             * specify bulge when actively using it (no default == 0
             * sentinel needed for the func bit). Uses the same per-vertex
             * normal as the wave deform above; same length-check guard
             * for sprite/beam vertices that didn't fill the normal slot. */
            if (drawUniforms.deformBulgeWidth != 0.0 ||
                drawUniforms.deformBulgeHeight != 0.0) {
                float3 nb = inVertex.normal;
                float nbLen = length(nb);
                if (nbLen > 1e-4) {
                    nb /= nbLen;
                    float bulgePhase = inVertex.texCoord.x * drawUniforms.deformBulgeWidth +
                                       drawUniforms.timeSeconds * drawUniforms.deformBulgeSpeed;
                    float bulgeScale = sin(bulgePhase) * drawUniforms.deformBulgeHeight;
                    worldPos += nb * bulgeScale;
                }
            }
            if (drawUniforms.deformMoveFunc != 0u) {
                float scale = evalWave(drawUniforms.deformMoveFunc,
                                       drawUniforms.deformMoveBase,
                                       drawUniforms.deformMoveAmp,
                                       drawUniforms.deformMovePhase,
                                       drawUniforms.deformMoveFreq,
                                       drawUniforms.timeSeconds);
                worldPos += drawUniforms.deformMoveVector * scale;
            }
            /* deformVertexes autosprite (mode 1): camera-aligned
             * billboard. Replaces the authored corner position with
             *   newPos = center + cameraRight * radius * sign(dot(offset, R))
             *                   + cameraUp    * radius * sign(dot(offset, U))
             * where offset = position - center and radius =
             * length(offset) * sqrt(2)/2. Matches ioq3 RB_AddQuadStampExt
             * substituted into RB_AutospriteDeform's per-quad emit step.
             *
             * Skip when autospriteCenter is zero (vertex is not part of
             * an autosprite quad — center bake at BSP load left it 0). */
            if (drawUniforms.autospriteMode == 1u
                && length(inVertex.autospriteCenter.xyz) > 1e-4) {
                float3 center = inVertex.autospriteCenter.xyz;
                float3 offset = worldPos - center;
                float  radius = length(offset) * 0.7071068;
                float  lProj  = dot(offset, float3(uniforms.cameraRight));
                float  uProj  = dot(offset, float3(uniforms.cameraUp));
                float  lSign  = lProj >= 0.0 ?  1.0 : -1.0;
                float  uSign  = uProj >= 0.0 ?  1.0 : -1.0;
                worldPos = center
                         + float3(uniforms.cameraRight) * (lSign * radius)
                         + float3(uniforms.cameraUp)    * (uSign * radius);
            }
            /* deformVertexes autoSprite2 (mode 2): elongated billboard.
             * Preserves the quad's authored long axis; only the
             * perpendicular short axis is camera-aligned. Used by lamp
             * wires, chains, exhaust trails, jets — geometry whose
             * long-axis orientation is meaningful and must not collapse.
             * Mirrors ioq3 RB_Autosprite2Deform (tr_shade_calc.c).
             *
             *   along       = dot(offset, longAxis)
             *   perpOffset  = offset − longAxis * along
             *   perpAxis    = normalize(cameraRight − longAxis * dot(R, L))
             *               (or cameraUp if R is nearly parallel to L)
             *   perpSign    = sign(dot(perpOffset, perpAxis))
             *   newPos      = center + longAxis * along
             *                        + perpAxis * (perpSign * |perpOffset|)
             *
             * Skip when long axis is zero (vertex not part of an
             * autoSprite2 quad). */
            if (drawUniforms.autospriteMode == 2u
                && length(inVertex.autospriteCenter.xyz) > 1e-4
                && length(inVertex.autospriteLongAxis.xyz) > 1e-4) {
                float3 center   = inVertex.autospriteCenter.xyz;
                float3 longAxis = inVertex.autospriteLongAxis.xyz;
                float3 offset   = worldPos - center;
                float  along    = dot(offset, longAxis);
                float3 perpOffset = offset - longAxis * along;
                float  perpLen  = length(perpOffset);
                float3 cR = float3(uniforms.cameraRight);
                float3 perpFromR = cR - longAxis * dot(cR, longAxis);
                float  perpFromR_len = length(perpFromR);
                float3 perpAxis;
                if (perpFromR_len > 1e-3) {
                    perpAxis = perpFromR / perpFromR_len;
                } else {
                    float3 cU = float3(uniforms.cameraUp);
                    float3 perpFromU = cU - longAxis * dot(cU, longAxis);
                    float perpFromU_len = length(perpFromU);
                    perpAxis = perpFromU_len > 1e-3
                             ? perpFromU / perpFromU_len
                             : float3(0.0, 0.0, 1.0);
                }
                float perpSign = dot(perpOffset, perpAxis) >= 0.0 ? 1.0 : -1.0;
                worldPos = center
                         + longAxis * along
                         + perpAxis * (perpSign * perpLen);
            }
            out.position = uniforms.viewProjection * float4(worldPos, 1.0);
            out.texCoord = inVertex.texCoord;
            out.lightmapTexCoord = inVertex.lightmapTexCoord;
            out.color = inVertex.color;
            if (int(drawUniforms.alphaGen + 0.5) == 7) {
                out.color.a = saturate(length(worldPos - uniforms.cameraPos) /
                                       max(drawUniforms.rgbConstColor.w, 0.001));
            }
            // World position remains available for lighting and tcGen.
            // Fog S/T uses native vertex evaluation before interpolation.
            out.worldPos = worldPos;
            // Smooth per-vertex normal. Pre-normalized at parse time
            // (drawVert_t.normal); after rasterizer interpolation the
            // fragment renormalizes before reflection math.
            out.worldNormal = inVertex.normal;
            // Pre-baked CGEN_LIGHTING_DIFFUSE: ambient + directed*Lambert
            // sampled C-side from the BSP lightgrid against the vertex
            // normal. Smooth-interpolated by the rasterizer; consumed by
            // ComputeRGBGen mode 2 in the fragment.
            out.lightingDiffuse = inVertex.lightingDiffuse;
            Q3FogTexCoord fogST = q3FogTexCoords(worldPos, uniforms, drawUniforms);
            out.fogTexCoord = float2(fogST.s, fogST.t);
            return out;
        }


        float q3SunShadowVisibility(float3 worldPos,
                                    float3 worldNormal,
                                    constant WorldUniforms &uniforms,
                                    depth2d<float> sunShadowMap) {
            if (uniforms.sunShadowParams.w <= 0.5 || is_null_texture(sunShadowMap)) {
                return 1.0;
            }
            float3 n = worldNormal;
            if (length(n) < 1e-4) {
                n = float3(0.0, 0.0, 1.0);
            } else {
                n = normalize(n);
            }
            float4 sh = uniforms.sunShadowMatrix * float4(worldPos + n * 1.5, 1.0);
            if (abs(sh.w) < 1e-6) { return 1.0; }
            float3 ndc = sh.xyz / sh.w;
            if (ndc.x < -1.0 || ndc.x > 1.0 || ndc.y < -1.0 || ndc.y > 1.0 ||
                ndc.z < 0.0 || ndc.z > 1.0) {
                return 1.0;
            }
            float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
            float texel = uniforms.sunShadowParams.z;
            float bias = uniforms.sunShadowParams.x;
            constexpr sampler shadowSampler(coord::normalized, address::clamp_to_edge, filter::linear);
            float receiver = ndc.z - bias;
            float visible = 0.0;
            for (int y = -1; y <= 1; ++y) {
                for (int x = -1; x <= 1; ++x) {
                    float d = sunShadowMap.sample(shadowSampler, uv + float2(x, y) * texel);
                    visible += (receiver <= d) ? 1.0 : 0.0;
                }
            }
            return visible * (1.0 / 9.0);
        }

        // Reconstruct only the exact classic floor base/mask lighting, whose
        // generated color is identity and whose PBR/height/atlas paths are off.
        // The same original UV/flat normal/dlights/sun operations as the normal
        // world path are required: raw albedo cannot predict UNorm clipping.
        float3 q3ClassicPanelBaseLit(float3 color, WorldVertexOut in,
                                     constant WorldUniforms &uniforms,
                                     constant DLightBlock &dlights,
                                     texture2d<float> normalMap,
                                     depth2d<float> sunShadowMap,
                                     sampler textureSampler, float normalEncoding) {
            float3 surfaceN = in.worldNormal;
            if (length(surfaceN) <= 1e-4) {
                surfaceN = normalize(cross(dfdx(in.worldPos), dfdy(in.worldPos)));
            }
            float3 lit = applyDlights(color, in.worldPos, surfaceN, dlights);
            float sunVis = q3SunShadowVisibility(in.worldPos, surfaceN, uniforms, sunShadowMap);
            lit *= mix(1.0 - saturate(uniforms.sunShadowParams.y), 1.0, sunVis);
            if (!is_null_texture(normalMap)) {
                float3 nMap = q3DecodeNormal(normalMap.sample(textureSampler, in.texCoord).xyz, normalEncoding);
                float3 dp1 = dfdx(in.worldPos);
                float3 dp2 = dfdy(in.worldPos);
                float3 N = in.worldNormal;
                if (length(N) < 1e-4) N = normalize(cross(dp1, dp2));
                else N = normalize(N);
                float2 duv1 = dfdx(in.texCoord);
                float2 duv2 = dfdy(in.texCoord);
                float3 dp2perp = cross(dp2, N);
                float3 dp1perp = cross(N, dp1);
                float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
                float3 B = dp2perp * duv1.y + dp1perp * duv2.y;
                float invmax = rsqrt(max(dot(T, T), dot(B, B)) + 1e-4);
                T *= invmax;
                B *= invmax;
                float3 worldN = normalize(T * nMap.x + B * nMap.y + N * nMap.z);
                float3 sunDir = uniforms.sunColor.w > 0.5
                    ? normalize(float3(uniforms.sunDir))
                    : normalize(float3(0.4, 0.5, 0.6));
                float NdotL = dot(worldN, sunDir) * 0.5 + 0.5;
                lit *= (0.65 + (NdotL * NdotL) * 0.70);
            }
            return lit;
        }

        float3 q3ClassicUNorm8(float3 value) {
            return rint(saturate(value) * 255.0) * (1.0 / 255.0);
        }

        fragment float4 q3_world_fragment(WorldVertexOut in [[stage_in]],
                                          constant WorldDrawUniforms &drawUniforms [[buffer(0)]],
                                          constant WorldUniforms &uniforms [[buffer(1)]],
                                          constant DLightBlock &dlights [[buffer(2)]],
                                          constant float4 &pbrWorldParams [[buffer(3)]],
                                          texture2d<float> colorTexture [[texture(0)]],
                                          texture2d<float> lightmapTexture [[texture(1)]],
                                          texture2d<float> worldNormalMap [[texture(2)]],
                                          texturecube<float> envCube [[texture(3)]],
                                          texture2d<float> roughnessMap [[texture(4)]],
                                          texture2d<float> metallicMap [[texture(5)]],
                                          texture2d<float> emissiveTexture [[texture(6)]],
                                          texture2d<float> heightMap [[texture(7)]],
                                          depth2d<float> sunShadowMap [[texture(8)]],
                                          texture2d<float> portalTexture [[texture(9)]],
                                          sampler textureSampler [[sampler(0)]],
                                          sampler envSampler [[sampler(1)]]) {
            float2 texCoord = in.texCoord;
            int rgbGen = int(drawUniforms.rgbGen + 0.5);
            int alphaGen = int(drawUniforms.alphaGen + 0.5);
            int blendMode = int(drawUniforms.blendMode + 0.5);
            bool additiveStage = (blendMode == 1 || blendMode == 5);
            if (drawUniforms.classicMaskedAdditiveParams.x > 1.5) {
                return float4(0.0, 0.0, 0.0, 1.0);
            }
            if (drawUniforms.forceWhiteVertColor > 0.5 && !is_null_texture(portalTexture)) {
                float2 targetSize = max(drawUniforms.parallaxParams.yz, float2(1.0));
                float2 portalUV = clamp(in.position.xy / targetSize, float2(0.0), float2(1.0));
                float4 portal = portalTexture.sample(textureSampler, portalUV);
                return float4(portal.rgb, 1.0);
            }
            /* tcGen modes:
             *   0 (default) — base UVs, mesh ST as authored.
             *   1 (environment) — chrome/reflective surfaces. Compute
             *       reflection vector and project per RB_CalcEnvironmentTexCoords
             *       (s = 0.5 + refl.y*0.5, t = 0.5 - refl.z*0.5). Prefer the
             *       smooth per-vertex normal (drawVert_t.normal interpolated
             *       by the rasterizer); fall back to dfdx/dfdy face normal of
             *       worldPos when the vertex normal is zero. Smooth path makes
             *       bezier-patch chrome stop looking faceted.
             *   2 (vector) — basis-projection. Per RB_CalcTexCoords TCGEN_VECTOR:
             *       s = dot(worldPos, tcGenVec0.xyz)
             *       t = dot(worldPos, tcGenVec1.xyz)
             *       Used by lava/water surfaces and a handful of parametric
             *       shaders. tcMod chain still applies AFTER. */
            int tcGenMode = int(drawUniforms.tcGen + 0.5);
            if (tcGenMode == 1) {
                float3 n;
                float nLen = length(in.worldNormal);
                if (nLen > 1e-4) {
                    n = in.worldNormal / nLen;
                } else {
                    float3 dx = dfdx(in.worldPos);
                    float3 dy = dfdy(in.worldPos);
                    n = normalize(cross(dx, dy));
                }
                float3 viewer = normalize(uniforms.cameraPos - in.worldPos);
                float d = 2.0 * dot(viewer, n);
                float3 refl = n * d - viewer;
                texCoord = float2(0.5 + refl.y * 0.5, 0.5 - refl.z * 0.5);
            } else if (tcGenMode == 2) {
                texCoord = float2(
                    dot(in.worldPos, drawUniforms.tcGenVec0.xyz),
                    dot(in.worldPos, drawUniforms.tcGenVec1.xyz)
                );
            } else if (tcGenMode == 4) {
                /* TCGEN_LIGHTMAP. Mirrors ioq3. The Swift draw loop sets
                 * tcGen=4 when stage.useLightmap != 0; the bound
                 * colorTexture for that stage IS the lightmap. */
                texCoord = in.lightmapTexCoord;
            }
            // tcMod chain — apply in order. Q3 shaders stack mods (e.g. scale
            // then scroll); order matters and cannot be reduced to one slot.
            int modCount = drawUniforms.tcModCount;
            int4 tcModTypes = int4(drawUniforms.tcModType + 0.5);
            if (modCount > 0) texCoord = applyTcMod(texCoord, in.worldPos, tcModTypes.x, drawUniforms.tcModParams0, drawUniforms.timeSeconds);
            if (modCount > 1) texCoord = applyTcMod(texCoord, in.worldPos, tcModTypes.y, drawUniforms.tcModParams1, drawUniforms.timeSeconds);
            if (modCount > 2) texCoord = applyTcMod(texCoord, in.worldPos, tcModTypes.z, drawUniforms.tcModParams2, drawUniforms.timeSeconds);
            if (modCount > 3) texCoord = applyTcMod(texCoord, in.worldPos, tcModTypes.w, drawUniforms.tcModParams3, drawUniforms.timeSeconds);

            /* RTX Remix sprite-sheet atlas sub-rect sampling. When the
             * bound PBR albedo is a `*_animation` DDS, the texture is a
             * cols×rows grid of frames. Pick the current frame by
             * (time * fps), then remap UV from full [0,1]² to the
             * frame's sub-rect [(col/cols), ((col+1)/cols)] ×
             * [(row/rows), ((row+1)/rows)]. Applies to albedo +
             * roughness + metallic since they share the atlas grid via
             * materials.json remixConstants.sprite_sheet_*. */
            if (drawUniforms.spriteAtlasParams.x > 0.5) {
                float aCols  = drawUniforms.spriteAtlasParams.x;
                float aRows  = drawUniforms.spriteAtlasParams.y;
                float aFps   = drawUniforms.spriteAtlasParams.z;
                float aTotal = aCols * aRows;
                float atlasTime = (drawUniforms.spriteAtlasParams.w > 0.0) ? drawUniforms.spriteAtlasParams.w : drawUniforms.timeSeconds;
                float frame  = floor(atlasTime * aFps);
                float idx    = fmod(frame, aTotal);
                if (idx < 0.0) { idx += aTotal; }
                float col = fmod(idx, aCols);
                float row = floor(idx / aCols);
                // fract() so upstream tcMod scrolls past [0,1] still
                // tile within the frame's sub-rect.
                float2 localUV = fract(texCoord);
                texCoord = float2((localUV.x + col) / aCols,
                                  (localUV.y + row) / aRows);
            }
            /* Parallax (height-map) offset. The old derivative frame built
             * T/B from perpendicular vectors without solving the UV
             * Jacobian, so many planar Q3 surfaces produced a near-zero
             * tangent-space view direction and scale=0 vs scale=2 frames
             * were visually identical. Solve the screen-space UV Jacobian
             * explicitly, then apply a bounded view-dependent offset before
             * albedo/normal/roughness/metallic/emissive sampling. */
            bool parallaxDebugTint = false;
            if (drawUniforms.parallaxParams.x > 0.0001 && tcGenMode == 0 &&
                !is_null_texture(heightMap)) {
                parallaxDebugTint = drawUniforms.parallaxParams.w > 0.5;
                float3 pdx = dfdx(in.worldPos);
                float3 pdy = dfdy(in.worldPos);
                float2 duvDx = dfdx(texCoord);
                float2 duvDy = dfdy(texCoord);
                float det = duvDx.x * duvDy.y - duvDx.y * duvDy.x;
                float3 Np = normalize(cross(pdx, pdy));
                float3 V = normalize(uniforms.cameraPos - in.worldPos);
                if (dot(Np, V) < 0.0) { Np = -Np; }
                if (abs(det) > 1.0e-7 && all(isfinite(Np)) && all(isfinite(V))) {
                    float invDet = 1.0 / det;
                    float3 T = normalize((pdx * duvDy.y - pdy * duvDx.y) * invDet);
                    float3 B = normalize((pdy * duvDx.x - pdx * duvDy.x) * invDet);
                    float vz = max(dot(V, Np), 0.08);
                    float2 viewTS = float2(dot(V, T), dot(V, B)) / vz;
                    viewTS = clamp(viewTS, float2(-4.0), float2(4.0));
                    // Remix height maps are authored as scalar relief. Keep
                    // normal gameplay default subtle (0.02), but make the
                    // diagnostic scale=2 sweep visibly move texels.
                    float h = heightMap.sample(textureSampler, texCoord).r;
                    float height = (h - 0.5) * drawUniforms.parallaxParams.x * 0.15;
                    float2 offset = viewTS * height;
                    if (all(isfinite(offset))) {
                        texCoord -= offset;
                    }
                }
            }
            /* Always sample the per-stage colorTexture using the tcGen-
             * resolved texCoord. For lightmap stages tcGenMode==4 above
             * routed texCoord to lightmapTexCoord and colorTexture *is*
             * the lightmap. Stage-driven via tcGen, no flag branch. */
            float4 texel = colorTexture.sample(textureSampler, texCoord);
            int mode = int(drawUniforms.debugMode + 0.5);
            if (mode == 1) {
                return float4(texel.rgb, 1.0);
            }
            if (mode == 2) {
                /* Debug mode 2 still samples the global lightmap binding
                 * for a "lightmap only" overlay. Localized so the read
                 * doesn't fire on the normal path. */
                float4 lightmap = lightmapTexture.sample(textureSampler, in.lightmapTexCoord);
                return float4(lightmap.rgb, 1.0);
            }
            if (mode == 3) {
                return float4(fract(in.lightmapTexCoord.x), fract(in.lightmapTexCoord.y), 0.0, 1.0);
            }
            if (mode == 4) {
                return float4(in.color.rgb, 1.0);
            }
            if (drawUniforms.fogOnly > 0.5) {
                if (drawUniforms.fogColorDistance.w <= 0.0) {
                    return float4(0.0);
                }
                float f = q3InterpolatedFogFactor(in.fogTexCoord);
                // Authored fog coordinates determine opacity; a fixed
                // boundary floor creates a visible slab outside the volume.
                return float4(q3ResolvedFogColor(drawUniforms.fogColorDistance.xyz), saturate(f));
            }

            // NOTE: No unconditional alpha-test discard here.
            //
            // ef21f24 introduced `if (result.a < 0.01) discard_fragment();` to
            // emulate GL alphaFunc, but Q3 alpha-test is a PER-SHADER-STAGE opt-in
            // (the `alphaFunc GT0|GE128|LT128` keyword on a stage), not a
            // world-wide rule. Forcing it on every fragment made q3dm1's two
            // ornamental arches go see-through whenever their stage0 texture
            // failed to resolve (see HUD "falling back to white" errors) or when
            // lightmap*vertexColor multiplied alpha below threshold.
            //
            // Until the per-stage shader driver is in place, world fragments must
            // always write. Alpha-tested stages will be reintroduced through the
            // Q3 shader parser, not as a global discard.
            //
            // Overbright: Q3 lightmaps are authored expecting a 2x boost (stock
            // r_overBrightBits default = 1, i.e. multiply by 2^1). Without the
            // boost the whole world renders at half brightness — user reported
            // the game was 'awfully dark even with phone brightness all the way
            // up'. saturate() clamps to [0,1] so bright spots don't wrap.
            // Per-shader alphaFunc: GT0 / GE128 / LT128.
            // Threshold >0 → discard if alpha < threshold (GT0=0.004, GE128=0.5)
            // Threshold <0 → discard if alpha >= |threshold| (LT128=-0.5)
            if (drawUniforms.alphaTestThreshold > 0.0) {
                if (texel.a < drawUniforms.alphaTestThreshold) discard_fragment();
            } else if (drawUniforms.alphaTestThreshold < 0.0) {
                if (texel.a >= -drawUniforms.alphaTestThreshold) discard_fragment();
            }

            /* Stage color via ioq3 ComputeColors helpers. No rgbGen↔
             * lightmap coupling, no blend-based force-white. Lightmap
             * stages receive vc=(1,1,1) naturally via parser
             * rgbGen=identity, and their GL_DST_COLOR/GL_ZERO blend
             * (worldFilterPipelineState) handles the framebuffer
             * multiply. Mode 2 (LIGHTING_DIFFUSE) returns vertex color
             * since BSP-baked diffuse already lives there. */
            float4 wp = drawUniforms.rgbWaveParams;
            float waveRGB = clamp(evalWave(drawUniforms.rgbWaveFunc,
                                           wp.x, wp.y, wp.z, wp.w,
                                           drawUniforms.timeSeconds),
                                  0.0, 1.0);
            float4 ap = drawUniforms.alphaWaveParams;
            float waveA = clamp(evalWave(drawUniforms.alphaWaveFunc,
                                         ap.x, ap.y, ap.z, ap.w,
                                         drawUniforms.timeSeconds),
                                0.0, 1.0);
            float3 vc = ComputeRGBGen(rgbGen,
                                      in.color.rgb,
                                      drawUniforms.rgbConstColor,
                                      drawUniforms.entityColor.xyz,
                                      in.lightingDiffuse,
                                      waveRGB);
            float va = ComputeAlphaGen(alphaGen,
                                       in.color.a,
                                       drawUniforms.rgbConstColor.w,
                                       drawUniforms.entityColor.w,
                                       waveA);
            float3 lit = texel.rgb * vc;
            /* Stock-Q3 2× overbright for multi-pass lightmap stages.
             * Ported from c026768 (metal-q3dm4-16_93 branch) — when THIS
             * draw IS the lightmap stage (useLightmap=1 → bound to the
             * filter pipeline `Q3.world.filter` with GL_DST_COLOR/GL_ZERO
             * blend), the fragment output is multiplied into the
             * framebuffer. Without the ×2 here, multi-stage shaders like
             * `textures/gothic_block/killblockgeomtrn` and
             * `textures/gothic_floor/center2trn` modulate the composite
             * by raw lightmap.rgb (~0.5 average), crushing the wall/floor
             * brightness to ~half of stock-Q3. The combined-lightmap fast
             * path below (`_pad0 > 0.5`) is single-pass and gets its own
             * 2× via the inline `lm * 2.0` line. */
            if (drawUniforms.stageUsesLightmap > 0.5) {
                lit *= 2.0;
            }
            if (drawUniforms._pad0 > 0.5) {
                /* Combined base+lightmap fast path for simple opaque world
                 * surfaces. Equivalent to Q3's base pass followed by the
                 * GL_DST_COLOR/GL_ZERO lightmap pass, but avoids one Metal
                 * encoder draw for the common case. Complex multi-stage
                 * shaders still use explicit stage draws. Apply the stock-Q3
                 * 2× overbright on the lightmap sample so single-pass and
                 * multi-pass lightmap composites land at the same brightness. */
                float3 lm = lightmapTexture.sample(textureSampler, in.lightmapTexCoord).rgb * 2.0;
                lit *= lm;
            }
            /* Dynamic lights only on non-additive stages — ioq3 runs
             * dlights as a separate iteration that skips src=ONE
             * additive blends; we don't have that separate iteration so
             * we gate inline. */
            float3 surfaceNForLighting = in.worldNormal;
            if (length(surfaceNForLighting) <= 1e-4) {
                float3 dx = dfdx(in.worldPos);
                float3 dy = dfdy(in.worldPos);
                surfaceNForLighting = normalize(cross(dx, dy));
            }
            if (!additiveStage) {
                lit = applyDlights(lit, in.worldPos, surfaceNForLighting, dlights);
            }
            if (!additiveStage && drawUniforms.stageUsesLightmap < 0.5 && drawUniforms.fogOnly < 0.5) {
                float sunVis = q3SunShadowVisibility(in.worldPos, surfaceNForLighting, uniforms, sunShadowMap);
                float strength = saturate(uniforms.sunShadowParams.y);
                lit *= mix(1.0 - strength, 1.0, sunVis);
            }
            // Each world draw now binds its own authored normal map. Sample
            // the same UV as albedo/height; the old 0.5 factor belonged to a
            // single generic metal-plate normal and misaligned material seams.
            if (!is_null_texture(worldNormalMap)) {
                float2 nmUV = texCoord;
                float3 nMap = q3DecodeNormal(worldNormalMap.sample(textureSampler, nmUV).xyz, drawUniforms.normalDecodeParams.x);

                float3 dp1 = dfdx(in.worldPos);
                float3 dp2 = dfdy(in.worldPos);

                float3 N = in.worldNormal;
                if (length(N) < 1e-4) {
                    N = normalize(cross(dp1, dp2));
                } else {
                    N = normalize(N);
                }

                float2 duv1 = dfdx(texCoord);
                float2 duv2 = dfdy(texCoord);
                float3 dp2perp = cross(dp2, N);
                float3 dp1perp = cross(N, dp1);
                float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
                float3 B = dp2perp * duv1.y + dp1perp * duv2.y;
                float invmax = rsqrt(max(dot(T, T), dot(B, B)) + 1e-4);
                T *= invmax;
                B *= invmax;

                float3 worldN = normalize(T * nMap.x + B * nMap.y + N * nMap.z);

                // Fake sun direction. Stronger contrast than the
                // initial 0.85..1.15 range — the subtle setting was
                // not visually noticeable per user feedback. Now
                // 0.65..1.35 which is more like the entity shader's
                // 0.6..1.2 range. Still gated below the BSP lightmap's
                // primary contribution but the relief actually reads
                // as 3D depth on screen now.
                // USD sun direction when WorldUniforms.sunColor.w > 0.5;
                // otherwise fall back to the legacy hardcoded vector so
                // maps without a baked DistantLight keep prior visuals.
                float3 sunDir = uniforms.sunColor.w > 0.5
                    ? normalize(float3(uniforms.sunDir))
                    : normalize(float3(0.4, 0.5, 0.6));
                float NdotL = dot(worldN, sunDir) * 0.5 + 0.5;
                float halfLambert = NdotL * NdotL;

                lit *= (0.65 + halfLambert * 0.70);

                /* PBR Phase 8 — Cook-Torrance + IBL on world surfaces.
                 *
                 * Gated by pbrWorldParams.x (r_pbr_world_textures cvar).
                 * Augments the Phase 3 Mikkelsen normal-map shading with:
                 *   - kD * diffuseIBL * lit * ambientBoost  (env-fill on
                 *     shadow side, compensates for no GI)
                 *   - F * specularIBL * specBoost           (metallic
                 *     highlight reflecting active map skybox cube via
                 *     Phase 6 v3 auto-detect)
                 *
                 * Uses synthetic defaults — Q3 stock textures don't ship
                 * authored roughness/metallic, so all world surfaces get
                 * the same 0.55 roughness / 0.50 metallic. Result is a
                 * "PBR shading layer on top of vanilla textures" — visible
                 * IBL chrome cue on walls, brighter shadow side, soft
                 * reflections — but no per-surface authored variety (that
                 * would require unlocking the mod's 2,804 hex-hashed DDS
                 * pool which our hash algorithm doesn't match yet).
                 *
                 * pbrWorldParams.x = enable gate (0 or 1)
                 * pbrWorldParams.y = ambientBoost scalar [0..1] — how much
                 *                    of diffuse IBL adds onto lit color
                 * pbrWorldParams.z = specBoost scalar [0..1] — metallic
                 *                    highlight intensity
                 * pbrWorldParams.w = class-match gate; 0 falls back to
                 *                    Phase 8 uniform rough/metal. */
                // Skip PBR IBL specular when the stage already uses tcGen
                // environment — that's Q3's vanilla "fake reflection" path
                // (samples a 2D envmap-source texture like envmapyel.tga
                // with view-derived UVs). Adding IBL specular on top
                // double-stacks the reflection and produces mirror-bright
                // chrome on q3dm10 walls, jump pads, and yellow/red health
                // pickups where the shader expects the simple Q3 sample.
                // For tcGen base (true diffuse surfaces) IBL still augments
                // normally.
                if (pbrWorldParams.x > 0.5 && !is_null_texture(envCube) && tcGenMode != 1) {
                    float3 V = normalize(uniforms.cameraPos - in.worldPos);
                    float NdotV = max(dot(worldN, V), 0.0);
                    // Middle-ground defaults. Metallic 0.30 — still mostly
                    // dielectric (stone surfaces look like stone) but high
                    // enough that the Fresnel rim picks up a visible
                    // tint on edges. Roughness 0.45 gives a moderately
                    // sharp highlight without painting chrome streaks
                    // across flat bricks.
                    float roughness = (pbrWorldParams.w > 0.5) ? drawUniforms.pbrRoughness : 0.45;
                    float metallic = (pbrWorldParams.w > 0.5) ? drawUniforms.pbrMetallic : 0.30;
                    // The RTX replacement world should read as PBR even when
                    // the JSON has only class/fallback roughness/metalness.
                    // Avoid fully-matte defaults and keep enough response for
                    // env/spec highlights on broad floor/wall surfaces.
                    if (!is_null_texture(roughnessMap)) {
                        roughness = roughnessMap.sample(textureSampler, texCoord).r;
                    }
                    if (!is_null_texture(metallicMap)) {
                        metallic = metallicMap.sample(textureSampler, texCoord).r;
                    }
                    roughness = clamp(roughness * 0.82, 0.16, 0.88);
                    metallic = clamp(metallic, 0.0, 1.0);

                    float maxMipF = float(envCube.get_num_mip_levels() - 1);
                    float3 diffuseIBL = envCube.sample(envSampler, worldN, level(maxMipF)).rgb;
                    float3 R = reflect(-V, worldN);
                    float specMip = roughness * maxMipF;
                    float3 specularIBL = envCube.sample(envSampler, R, level(specMip)).rgb;

                    float oneMinusNdotV = 1.0 - NdotV;
                    float3 F0 = mix(float3(0.04), lit, metallic);
                    float3 F_v = F0 + (max(float3(1.0 - roughness), F0) - F0)
                                       * pow(oneMinusNdotV, 5.0);
                    float3 kD_v = (float3(1.0) - F_v) * (1.0 - metallic);

                    float ambBoost  = pbrWorldParams.y;
                    float specBoost = pbrWorldParams.z;
                    // Twin gates on the spec contribution:
                    //   shadowMask = 1 - luma — kill spec on already-bright
                    //                pixels (no double-brighten on lit
                    //                corridors or emissive plaques).
                    //   fresnelGate = pow(1-NdotV, 2) — keep spec on
                    //                EDGE / GRAZING-angle pixels where
                    //                chrome physically lives. Center of
                    //                a flat brick face → NdotV ≈ 1 →
                    //                fresnelGate ≈ 0 → no flat mirror
                    //                streak. Door trim or curved alias
                    //                edge → low NdotV → fresnelGate high
                    //                → visible rim chrome cue.
                    //
                    // The diffuse fill stays gated by shadowMask alone
                    // so shadow side gets brightened uniformly (matches
                    // how PT bounce GI fills shadows in the reference
                    // video).
                    float litLuma = dot(lit, float3(0.2126, 0.7152, 0.0722));
                    float shadowMask  = 1.0 - saturate(litLuma);
                    float fresnelGate = pow(oneMinusNdotV, 1.35);
                    float fillScale = ambBoost * shadowMask;
                    float specMask  = specBoost
                                    * (0.35 * shadowMask + 0.65)  // keep highlights visible on lit faces
                                    * (0.45 + 0.55 * fresnelGate); // edge-weighted but not edge-only
                    lit = lit
                        + kD_v * diffuseIBL * fillScale
                        + F_v  * specularIBL * specMask;
                }
            }
            // Emissive accumulation (additive, post-lighting). intensity == 0
            // is the common case (default 1×1 black bound + intensity 0) —
            // gate the sample + add behind that. The sub-rect remap done
            // upstream for atlas materials still applies because we sample
            // at the same texCoord used for albedo.
            if (drawUniforms.emissiveParams.w > 0.0) {
                float3 eSample = emissiveTexture.sample(textureSampler, texCoord).rgb;
                lit += eSample * drawUniforms.emissiveParams.xyz * drawUniforms.emissiveParams.w;
            }
            if (parallaxDebugTint) {
                lit *= float3(0.6, 0.6, 1.4);
            }
            if (drawUniforms.classicMaskedAdditiveParams.x > 0.5) {
                // Only the waveform takes this branch. The mask uses original
                // stationary UVs, never the waveform scale/scroll or height UVs.
                float4 mask = emissiveTexture.sample(textureSampler, in.texCoord);
                float3 baseLit = saturate(q3ClassicPanelBaseLit(mask.rgb, in, uniforms,
                    dlights, worldNormalMap, sunShadowMap, textureSampler,
                    drawUniforms.normalDecodeParams.x));
                float a = saturate(mask.a); // Validator requires alphaGen identity.
                float3 storedBase = q3ClassicUNorm8(baseLit);
                float3 before = q3ClassicUNorm8(storedBase * (1.0 - a) + baseLit * a);
                float3 afterGlow = q3ClassicUNorm8(storedBase + saturate(lit));
                float3 authored = q3ClassicUNorm8(afterGlow * (1.0 - a) + baseLit * a);
                // Current order is base->mask->wave; add only the increment
                // needed to obtain authored base->wave->mask, including UNorm
                // clipping. Keep source alpha1 for identical opaque coverage.
                lit = max(authored - before, float3(0.0));
            }
            return float4(lit, texel.a * va);
        }

        vertex EntityVertexOut q3_entity_vertex(const device EntityVertexIn *vertices [[buffer(0)]],
                                                constant EntityUniforms &uniforms [[buffer(1)]],
                                                uint vertexID [[vertex_id]]) {
            EntityVertexOut out;
            EntityVertexIn inVertex = vertices[vertexID];
            float3 worldPos = inVertex.position;
            /* deformVertexes wave (shader-level). Mirrors the world
             * pipeline's deform block (search "deformVertexes wave:
             * shader-level position deform" in q3_world_vertex). Critical
             * for the powerups/quad family of shell shaders — without
             * this offset, customShader passes render at the model's
             * exact silhouette and collapse into invisibility instead
             * of forming the breathing halo around the gun / player.
             *
             *   spread = 1 / div
             *   off    = (pos.x + pos.y + pos.z) * spread
             *   scale  = wave(func, base, amp, phase + off, freq, t)
             *   pos   += normal * scale
             *
             * Branch is uniform across the draw — predictor-friendly.
             * Vertices with degenerate normals (sprites/beams that left
             * the normal slot at 0) skip the offset so chrome sprites
             * don't collapse. */
            if (uniforms.deformWaveFunc != 0u) {
                float3 n = inVertex.normal;
                float nLen = length(n);
                if (nLen > 1e-4) {
                    n /= nLen;
                    float spread = 1.0 / max(uniforms.deformWaveDiv, 1e-4);
                    float off = (worldPos.x + worldPos.y + worldPos.z) * spread;
                    float scale = evalWave(uniforms.deformWaveFunc,
                                           uniforms.deformWaveBase,
                                           uniforms.deformWaveAmp,
                                           uniforms.deformWavePhase + off,
                                           uniforms.deformWaveFreq,
                                           uniforms.timeSeconds);
                    worldPos += n * scale;
                }
            }
            out.position = uniforms.viewProjection * float4(worldPos, 1.0);
            out.texCoord = inVertex.texCoord;
            out.color = inVertex.color;
            /* Emit POST-deform world position so the fragment's tcGen
             * environment reflection vector projects from the expanded
             * shell surface rather than the original gun surface —
             * keeps the chrome reflection consistent with the visual
             * silhouette the player sees. */
            out.worldPos = worldPos;
            out.normal = inVertex.normal;
            out.fogTexCoord = q3EntityFogTexCoords(worldPos, uniforms);
            out.lightmapTexCoord = inVertex.lightmapTexCoord;
            return out;
        }

        fragment float4 q3_entity_fragment(EntityVertexOut in [[stage_in]],
                                           constant EntityUniforms &uniforms [[buffer(1)]],
                                           constant DLightBlock &dlights [[buffer(2)]],
                                           constant float &pbrNormalScale [[buffer(3)]],
                                           constant float2 &pbrRimParams [[buffer(4)]],
                                           texture2d<float> colorTexture [[texture(0)]],
                                           texture2d<float> normalTexture [[texture(1)]],
                                           texture2d<float> brushLightmap [[texture(2)]],
                                           texture2d<float> brushHeight [[texture(7)]],
                                           texture2d<float> roughnessTexture [[texture(3)]],
                                           texture2d<float> metallicTexture [[texture(4)]],
                                           texturecube<float> envCube [[texture(5)]],
                                           texture2d<float> emissiveTexture [[texture(6)]],
                                           sampler textureSampler [[sampler(0)]],
                                           sampler envSampler [[sampler(1)]]) {
            // tcGen environment (chrome / reflective shaders: powerups/
            // quad, powerups/regen, battleSuit). Mirrors ioquake3's
            // RB_CalcEnvironmentTexCoords in tr_shade_calc.c exactly:
            //   viewer = normalize(viewOrigin - vertex)
            //   d      = dot(normal, viewer)
            //   refl   = normal*2*d - viewer
            //   s      = 0.5 + refl.y * 0.5
            //   t      = 0.5 - refl.z * 0.5
            // Entity verts carry world-space position but no normal
            // attribute, so derive a flat face normal via screen-space
            // derivatives (same technique the world pipeline uses).
            float2 texCoord = in.texCoord;
            /* Entity tcGen modes: only mode 1 (environment) is meaningful
             * here — entity shaders that declare `tcGen vector` would route
             * to the world pipeline rather than the entity pipeline. Use an
             * exact integer compare rather than `tcGen > 0.5` so a tcGen=2
             * value (if it ever leaks through) doesn't masquerade as env. */
            int entTcGenMode = int(uniforms.tcGen + 0.5);
            if (entTcGenMode == 1) {
                /* Prefer the per-vertex normal supplied by the MD3 emit
                 * path; fall back to a flat face normal via dfdx/dfdy of
                 * worldPos when none was supplied (sprites, beams,
                 * flares, synthetic overlays) or when length²==0. */
                float3 n;
                if (dot(in.normal, in.normal) > 0.0001) {
                    n = normalize(in.normal);
                } else {
                    float3 dx = dfdx(in.worldPos);
                    float3 dy = dfdy(in.worldPos);
                    n = normalize(cross(dx, dy));
                }
                float3 viewer = normalize(uniforms.cameraPos - in.worldPos);
                float d = 2.0 * dot(viewer, n);
                float3 refl = n * d - viewer;
                texCoord = float2(0.5 + refl.y * 0.5, 0.5 - refl.z * 0.5);
            }
            /* Apply stage 0 tcMod chain after tcGen (matches upstream
             * order: tcGen first, then each tcMod directive sequentially).
             * Rotate param.x is packed as signed degrees/sec; applyTcMod
             * does the single degrees→radians conversion. */
            int entityModCount = uniforms.tcModCount;
            if (entityModCount > 0) texCoord = applyTcMod(texCoord, in.worldPos, int(uniforms.tcModType.x + 0.5), uniforms.tcModParams0, uniforms.timeSeconds);
            if (entityModCount > 1) texCoord = applyTcMod(texCoord, in.worldPos, int(uniforms.tcModType.y + 0.5), uniforms.tcModParams1, uniforms.timeSeconds);
            if (entityModCount > 2) texCoord = applyTcMod(texCoord, in.worldPos, int(uniforms.tcModType.z + 0.5), uniforms.tcModParams2, uniforms.timeSeconds);
            if (entityModCount > 3) texCoord = applyTcMod(texCoord, in.worldPos, int(uniforms.tcModType.w + 0.5), uniforms.tcModParams3, uniforms.timeSeconds);
            /* Alpha synthesis radial masks must operate in local tile UVs,
             * not the repeated/scrolling beam coordinate. RT_LIGHTNING uses
             * s=len/256 so final texCoord.x often exceeds 1.0; using that
             * directly drove radial to zero and erased most of the beam. */
            float2 alphaMaskUV = fract(texCoord);

            /* RTX Remix sprite-sheet atlas sub-rect sampling for entity
             * draws. Mirrors the world fragment block (see line ~1990).
             * Used by envmapyel/envmapgold/envmapbfg (chrome animation on
             * health/armor pickups), models/mapobjects/lamps/flare03,
             * gfx/misc/raildisc_mono2, etc. When cols==0 the branch is
             * skipped — atlas materials write x>0 from the entity bind
             * site; non-atlas materials leave x=0. */
            if (uniforms.spriteAtlasParams.x > 0.5) {
                float aCols  = uniforms.spriteAtlasParams.x;
                float aRows  = uniforms.spriteAtlasParams.y;
                float aFps   = uniforms.spriteAtlasParams.z;
                float aTotal = aCols * aRows;
                float atlasTime = (uniforms.spriteAtlasParams.w > 0.0) ? uniforms.spriteAtlasParams.w : uniforms.timeSeconds;
                float frame  = floor(atlasTime * aFps);
                float idx    = fmod(frame, aTotal);
                if (idx < 0.0) { idx += aTotal; }
                float col = fmod(idx, aCols);
                float row = floor(idx / aCols);
                float2 localUV = fract(texCoord);
                texCoord = float2((localUV.x + col) / aCols,
                                  (localUV.y + row) / aRows);
            }
            if (uniforms.brushMaterialParams.z > 0.0001 && entTcGenMode == 0) {
                float3 dx = dfdx(in.worldPos), dy = dfdy(in.worldPos);
                float2 ux = dfdx(texCoord), uy = dfdy(texCoord);
                float det = ux.x * uy.y - ux.y * uy.x;
                float3 N = normalize(in.normal);
                float3 V = normalize(uniforms.cameraPos - in.worldPos);
                if (abs(det) > 1e-7 && all(isfinite(N)) && all(isfinite(V))) {
                    float3 T = normalize((dx * uy.y - dy * ux.y) / det);
                    float3 B = normalize((dy * ux.x - dx * uy.x) / det);
                    float2 viewTS = clamp(float2(dot(V, T), dot(V, B)) / max(abs(dot(V, N)), 0.08),
                                         float2(-4.0), float2(4.0));
                    float h = brushHeight.sample(textureSampler, texCoord).r - 0.5;
                    float2 offset = viewTS * h * uniforms.brushMaterialParams.z * 0.15;
                    if (all(isfinite(offset))) texCoord -= offset;
                }
            }
            float4 texel = colorTexture.sample(textureSampler, texCoord);
            float2 materialUV = uniforms.brushMaterialParams.x > 0.5 ? texCoord : in.texCoord;
            /* Entity/effect alpha synthesis: PBR/RTX replacement DDS files for
             * sprites and additive effects can arrive as RGB-only (alpha=1
             * everywhere) while the Q3 shader expects a luminance mask. Recover
             * a soft mask in-shader for additive draws and alpha-tested entity
             * stages so smoke/flares/explosions do not become solid quads. */
            // Only explicitly selected replacement textures may reconstruct alpha.
            // Stock Q3 FX retain their authored masks and additive RGB.
            if (uniforms.forceLuminanceAlpha != 0u) {
                float lumAlpha = max(max(texel.r, texel.g), texel.b);
                float2 centered = alphaMaskUV - 0.5;
                float radial = saturate(1.0 - dot(centered, centered) * 2.0);
                radial = radial * radial * (3.0 - 2.0 * radial);
                /* forceLuminanceAlpha modes:
                 *   1 = luminance mask for black-background additive FX
                 *       (plasma bolts, muzzle flashes, bright cores).
                 *   2 = inverse-luminance mask for white-background smoke /
                 *       explosion captures. Apply forced modes regardless of
                 *       sampled alpha: several replacement/source effect
                 *       textures have bad semi-opaque alpha, not exactly 1.0,
                 *       so the old alpha>=0.995 gate left white quads alive. */
                float baseAlpha = (uniforms.forceLuminanceAlpha == 2u)
                                ? (1.0 - lumAlpha)
                                : lumAlpha;
                /* Force FX cutouts harder. The previous soft-only mask left
                 * semi-opaque white cards/halos on pickup orbs, muzzle
                 * flashes, smoke puffs, and capture-derived explosions. */
                float synthA;
                if (uniforms.forceLuminanceAlpha == 2u) {
                    synthA = saturate(baseAlpha * 1.65);
                    float chroma = max(texel.r, max(texel.g, texel.b)) - min(texel.r, min(texel.g, texel.b));
                    if (lumAlpha > 0.92 && chroma < 0.14) synthA = 0.0;
                } else {
                    /* Dark-background additive FX (muzzle flashes, beams,
                     * plasma/rail cores) are authored as straight RGB on
                     * black, not premultiplied alpha. The old squared alpha
                     * plus RGB premultiply made weapon shots nearly vanish,
                     * especially through the GL_SRC_ALPHA/GL_ONE path. */
                    synthA = saturate(baseAlpha * 1.50);
                }
                synthA *= radial;
                if (uniforms.forceLuminanceAlpha != 1u) {
                    texel.rgb *= synthA;
                } else if (uniforms.suppressDlights != 0u) {
                    /* GL_ONE/GL_ONE and GL_SRC_ALPHA/GL_ONE Q3 FX are
                     * authored for the classic overbright/additive path and
                     * often have very dark JPG RGB (lightning3new mean is
                     * ~0.04/0.06/0.09). Boost only black-background additive
                     * FX after reconstructing their mask so weapon shots read
                     * as visible beams/flashes without reviving white-card
                     * inverse-luminance smoke/orb artifacts. */
                    texel.rgb *= 2.75;
                }
                texel.a = synthA;
            }
            /* Entity alphaFunc discard — mirrors upstream GLS_ATEST_GT_0 /
             * GE_80 / LT_80 as fragment kills so grate-style meshes and
             * any entity using `alphaFunc GT0` (sparks, explosion puffs on
             * sprite quads once sprite path learns it) show their cutout
             * shape instead of a solid rectangle. Threshold packing
             * matches the world pipeline: positive = discard on below,
             * negative = discard on at-or-above (inverted LT_80). */
            if (uniforms.alphaTestThreshold > 0.0) {
                if (texel.a < uniforms.alphaTestThreshold) discard_fragment();
            } else if (uniforms.alphaTestThreshold < 0.0) {
                if (texel.a >= -uniforms.alphaTestThreshold) discard_fragment();
            } else if (uniforms.forceLuminanceAlpha != 0u && texel.a <= 0.025) {
                /* Several RTX/classic alias textures carry transparent UV
                 * padding but their Q3 shader stage has no explicit
                 * alphaFunc. Dropping fully transparent texels here removes
                 * the white fringe/outline around weapons, pickups, and ammo
                 * without changing normally opaque model interiors. */
                discard_fragment();
            }
            /* P0.2 debug — r_rt_debug_entity_mask 1: render the surviving
             * entity coverage as solid white. viewmodelParams.z is a pad
             * everywhere else (struct-default 0), set per-draw by the main
             * entity loop only, so HUD/scoreboard sub-pass draws are not
             * masked. Placed AFTER the alphaFunc/near-transparent discards
             * so the mask shows exactly the texels that survive and would
             * be preserved over the RT composite. */
            if (uniforms.viewmodelParams.z > 0.5) {
                return float4(1.0, 1.0, 1.0, 1.0);
            }
            /* rgbGen: identity (0) — ignore the per-vertex Lambert,
             * render at full brightness. Matches upstream CGEN_IDENTITY
             * which sets colors to 0xff. Other modes fall through to
             * the existing `texel * in.color` multiply (Lambert baked
             * into vertex color C-side). Alpha follows vertex color in
             * both cases so additive/alpha blends stay intact. */
            /* rgbGen selection:
             *   0 (identity) = texel.rgb * in.color.rgb. This is the
             *                  "no explicit rgbGen directive" path. PC
             *                  Q3 defaults alias-model contexts to
             *                  CGEN_LIGHTING_DIFFUSE here, generating
             *                  per-vertex Lambert at draw time via
             *                  RB_CalcDiffuseColor. Our C-side MD3 emit
             *                  bakes the same `ambient + directed * ndotl
             *                  * entityColor` into vertex.color (line
             *                  ~8773 in metal_renderer_stub.c) — so we
             *                  just multiply by it here. Effect: the
             *                  viewmodel + player + monster alias models
             *                  finally react to the BSP lightgrid (dark
             *                  hallways dim the gun, coloured wall
             *                  torches tint it, etc.) instead of rendering
             *                  full-bright regardless of player position.
             *                  Sprite/beam vertex.color = entity shaderRGBA
             *                  (set at sprite/beam emit time), so they
             *                  get correctly tinted via the same path
             *                  instead of being silently ignored. Was
             *                  returning bare `texel.rgb` — fixed
             *                  2026-06-02. PC reference behavior matches.
             *   3 (wave)     = texel.rgb * clamp(base + sin(2π*(phase +
             *                  t*freq)) * amp, 0, 1) — matches
             *                  RB_CalcWaveColor (GF_SIN scope)
             *   default      = texel.rgb * in.color.rgb (Lambert) */
            float3 baseRgb;
            if (uniforms.rgbGenMode == 0u) {
                baseRgb = texel.rgb * in.color.rgb;
            } else if (uniforms.rgbGenMode == 3u) {
                float4 wp = uniforms.rgbGenWaveParams; /* (base, amp, phase, freq) */
                float glow = clamp(evalWave(uniforms.rgbWaveFunc, wp.x, wp.y, wp.z, wp.w, uniforms.timeSeconds), 0.0, 1.0);
                baseRgb = texel.rgb * glow;
            } else if (uniforms.rgbGenMode == 4u) {
                /* CGEN_CONST: fixed RGB tint. Upstream builds a
                 * color4ub_t from pStage->constantColor and writes it
                 * to every vertex color. */
                baseRgb = texel.rgb * uniforms.rgbConstColor.rgb;
            } else if (uniforms.rgbGenMode == 5u) {
                /* CGEN_ENTITY: refEntity_t.shaderRGBA driven directly,
                 * NOT modulated by per-vertex Lambert. Used by pickup
                 * glow + a few weapon viewmodel stages where cgame
                 * sets shaderRGBA each frame to drive the tint. */
                baseRgb = texel.rgb * uniforms.entityColor.rgb;
            } else if (uniforms.rgbGenMode == 6u) {
                /* CGEN_ONE_MINUS_ENTITY: 1 - shaderRGBA. Inverse-tint
                 * fade used by some teleport / disintegrate shaders. */
                baseRgb = texel.rgb * (float3(1.0) - uniforms.entityColor.rgb);
            } else {
                baseRgb = texel.rgb * in.color.rgb;
            }
            /* alphaGen selection:
             *   0 (identity) = texel.a (force opaque)
             *   3 (wave)     = texel.a * clamp(base + sin(2π*(phase +
             *                  t*freq)) * amp, 0, 1) — RB_CalcWaveAlpha
             *   default      = texel.a * in.color.a (vertex alpha) */
            float baseA;
            if (uniforms.alphaGenMode == 0u) {
                baseA = texel.a;
            } else if (uniforms.alphaGenMode == 3u) {
                float4 ap = uniforms.alphaGenWaveParams;
                float aWave = clamp(evalWave(uniforms.alphaWaveFunc, ap.x, ap.y, ap.z, ap.w, uniforms.timeSeconds), 0.0, 1.0);
                baseA = texel.a * aWave;
            } else if (uniforms.alphaGenMode == 4u) {
                /* AGEN_CONST: fixed alpha multiplier, stashed in
                 * rgbConstColor.w (unused pad of the rgbGen const
                 * SIMD4). */
                baseA = texel.a * uniforms.rgbConstColor.w;
            } else if (uniforms.alphaGenMode == 5u) {
                /* AGEN_ENTITY: refEntity_t.shaderRGBA[3]. Drives
                 * fade-out animations on rocket explosions, gibs,
                 * plasma trails — cgame ramps this down each frame. */
                baseA = texel.a * uniforms.entityColor.a;
            } else if (uniforms.alphaGenMode == 6u) {
                /* AGEN_ONE_MINUS_ENTITY: 1 - shaderRGBA[3]. Inverse-fade
                 * for stages that should be visible only as the entity
                 * fades in/out the opposite direction. */
                baseA = texel.a * (1.0 - uniforms.entityColor.a);
            } else {
                baseA = texel.a * in.color.a;
            }
            if (uniforms.brushMaterialParams.y > 0.5) {
                constexpr sampler lightmapSampler(coord::normalized, address::clamp_to_edge, filter::linear);
                // Identity brush stages use the BSP lightmap rather than MD3
                // lightgrid color. Preserve explicit vertex/constant/wave tints.
                if (uniforms.rgbGenMode == 0u) baseRgb = texel.rgb;
                baseRgb *= brushLightmap.sample(lightmapSampler, in.lightmapTexCoord).rgb * 2.0;
            }
            if (uniforms.brushMaterialParams.x > 0.5) baseA = 1.0;
            float4 base = float4(baseRgb, baseA);
            if (uniforms.suppressDlights == 0u) {
                float3 dlightN = in.normal;
                if (length(dlightN) <= 1e-4) {
                    float3 dx = dfdx(in.worldPos);
                    float3 dy = dfdy(in.worldPos);
                    dlightN = normalize(cross(dx, dy));
                }
                base.rgb = applyDlights(base.rgb, in.worldPos, dlightN, dlights);
            }
            /* PBR Phase 2 — normal-mapped lighting modulation.
             *
             * When the Swift binder has a normal map bound to slot 1
             * (i.e. r_pbrMaterials is on AND the entity's texture handle
             * mapped to a PBR material with a real .n.rtex.dds normal
             * slot), apply tangent-space normal-mapped lighting on top
             * of the existing vertex-color shading.
             *
             * Per-pixel TBN basis derived via Mikkelsen's screen-space
             * derivative trick (Christian Schüler, 2013) — works on Q3
             * verts that don't carry a tangent attribute:
             *
             *   T = (dp2 × N) · duv1.x + (N × dp1) · duv2.x
             *   B = (dp2 × N) · duv1.y + (N × dp1) · duv2.y
             *
             * Lighting model: half-Lambert against a constant sun
             * direction. Output is a (0.6 .. 1.2) brightness multiplier
             * over the existing base color — visible 3D relief without
             * blowing out highlights. Vanilla weapons (no normal map
             * bound) skip the block entirely via is_null_texture.
             *
             * Cost: ~1 extra texture sample + ~12 ALU per fragment
             * when active, branchless skip when not. Apple Silicon
             * absorbs both in the fragment budget for the few hundred
             * pixels a weapon viewmodel occupies. */
            // Negative scale explicitly disables PBR; required flat/default
            // texture bindings alone cannot advertise an authored material.
            if (pbrNormalScale >= 0.0 && !is_null_texture(normalTexture)) {
                float3 nMap = q3DecodeNormal(normalTexture.sample(textureSampler, materialUV).xyz, uniforms.normalDecodeParams.x);

                float3 N = in.normal;
                if (length(N) < 1e-4) {
                    float3 dxN = dfdx(in.worldPos);
                    float3 dyN = dfdy(in.worldPos);
                    N = normalize(cross(dxN, dyN));
                } else {
                    N = normalize(N);
                }

                float3 dp1 = dfdx(in.worldPos);
                float3 dp2 = dfdy(in.worldPos);
                float2 duv1 = dfdx(in.texCoord);
                float2 duv2 = dfdy(in.texCoord);
                float3 dp2perp = cross(dp2, N);
                float3 dp1perp = cross(N, dp1);
                float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
                float3 B = dp2perp * duv1.y + dp1perp * duv2.y;
                float invmax = rsqrt(max(dot(T, T), dot(B, B)) + 1e-4);
                T *= invmax;
                B *= invmax;

                float3 worldN = normalize(T * nMap.x + B * nMap.y + N * nMap.z);

                // Half-Lambert against the map's USD DistantLight when
                // present; fallback preserves the older viewmodel look.
                //
                // PBR Phase 4 — viewmodel-vs-world entity gating.
                // The pbrNormalScale uniform is 1.0 for viewmodel
                // draws (RF_DEPTHHACK) and 0.0 for world entities.
                // Wide (0.6..1.2) range gives the headline 3D-relief
                // look on the held viewmodel; tight (0.78..1.18) range
                // suppresses the Mikkelsen TBN derivative instability
                // that produces high-contrast jagged shading on
                // rotating world pickups. Linear-mixed so future
                // half-strength values (e.g. 0.5 for animated but
                // non-rotating entities) read sensibly.
                float3 sunDir = uniforms.sunColor.w > 0.5
                    ? normalize(float3(uniforms.sunDir))
                    : normalize(float3(0.3, 0.5, 0.7));
                float NdotL = dot(worldN, sunDir) * 0.5 + 0.5;
                float halfLambert = NdotL * NdotL;

                float lo = mix(0.78, 0.6, pbrNormalScale);
                float hi = mix(1.18, 1.2, pbrNormalScale);
                base.rgb *= mix(lo, hi, halfLambert);

                /* PBR Phase 4 — Cook-Torrance specular accent.
                 *
                 * When the material ships both a roughness AND a
                 * metallic map (currently only rocket launcher), add a
                 * GGX-distributed Fresnel-tinted highlight on top of
                 * the half-Lambert diffuse modulation above. The
                 * specular contribution is the "shiny" the user asked
                 * for — visible bright highlights that move when you
                 * rotate the camera, tinted by base color on metallic
                 * surfaces.
                 *
                 * Gated by pbrNormalScale so only viewmodel draws get
                 * it — rotating world pickups would hit the same TBN
                 * derivative instability that broke the normal-map
                 * contrast on them.
                 *
                 * Cook-Torrance BRDF math:
                 *   D = GGX normal distribution (alpha=roughness²)
                 *   G = Schlick-GGX geometry term
                 *   F = Schlick Fresnel, F0 lerped from 0.04 (dielectric)
                 *       to base.rgb (metal) by metallic factor
                 *   spec = D*F*G / (4*NdotV*NdotL + eps)
                 *
                 * Reference: https://google.github.io/filament/Filament.md.html
                 */
                // PBR Phase 4 (production): Blinn-Phong specular highlight.
                //
                // GGX/Cook-Torrance produced mathematically correct but
                // visually invisible specular on the rocket viewmodel —
                // GGX peaks only at mirror angles which Q3 viewmodel
                // geometry rarely hits relative to a fixed sun direction.
                // Blinn-Phong with a moderate exponent gives a much
                // softer/wider highlight that reads as "shiny metal"
                // across more of the model surface.
                //
                // Path was proven alive via magenta diagnostic (the
                // conditional fires; textures are bound; the branch
                // taken). Switching to Blinn-Phong is purely a visual
                // tuning choice for what we render.
                //
                // Gating: roughness + metallic textures bound is enough;
                // pbrNormalScale viewmodel gate dropped because both
                // viewmodel and rotating pickups handled the highlight
                // gracefully in testing (the Mikkelsen TBN instability
                // affects the underlying worldN, but the specular
                // contribution is too smooth to amplify that artifact).
                // PBR Phase 4 production (v6). Always-on Fresnel rim:
                // fires for any weapon that has a normal map (which is
                // the gate for entering this enclosing block already).
                // When roughness + metallic textures are also bound
                // (rocket only at the moment), we sample them for
                // variable response. Otherwise we use sane defaults so
                // shotgun and lightning gun also get visible shine.
                //
                // Intensity tuned DOWN from v5 (rimStrength range
                // 0.20..0.55 instead of 0.45..1.00) — earlier setting
                // read as "marble" on the rocket. New range gives a
                // clearly visible bright edge without overwhelming the
                // base color in the interior.
                {
                    float roughness = 0.55;  // default — semi-rough
                    float metallic  = 0.50;  // default — partial metal
                    bool hasFullPBR = !is_null_texture(roughnessTexture) &&
                                      !is_null_texture(metallicTexture);
                    if (!is_null_texture(roughnessTexture)) {
                        roughness = roughnessTexture.sample(textureSampler, materialUV).r;
                    }
                    if (!is_null_texture(metallicTexture)) {
                        metallic = metallicTexture.sample(textureSampler, materialUV).r;
                    }

                    float3 V = normalize(uniforms.cameraPos - in.worldPos);
                    float NdotV = max(dot(worldN, V), 0.0);

                    if (hasFullPBR) {
                        /* PBR Phase 5 — Cook-Torrance GGX specular.
                         *
                         * Ported from SomaZ/OpenJK rend2 lightall.glsl —
                         * the gold-standard Q3-engine PBR reference. Adapted
                         * to MSL and our single fake-sun lighting model
                         * (vs their multi-light + IBL setup).
                         *
                         * The earlier Phase 4 v2 GGX attempt (fdf5f56) failed
                         * because:
                         *   1. NdotL term multiplication zeroed spec on
                         *      surfaces not facing the hardcoded sun
                         *   2. Single fake sun was so narrow that few pixels
                         *      hit the peak
                         *
                         * The preserved Q3-lit base now supplies diffuse and
                         * ambient response; this block supplements it with
                         * direct, local-light and environment specular.
                         */
                        float3 L = sunDir;  // already normalized above
                        float3 H = normalize(V + L);
                        float NdotL = max(dot(worldN, L), 0.0);
                        float NdotH = max(dot(worldN, H), 0.0);
                        float VdotH = max(dot(V, H), 0.0);
                        /* Preserve the complete legacy lighting result before
                         * adding PBR. It already contains the BSP lightgrid,
                         * authored/local dlights, fog, and normal relief. */
                        float3 q3LitBase = base.rgb;

                        // D — GGX normal distribution (OpenJK D_GGX)
                        float alpha  = max(roughness * roughness, 0.0625);
                        float alpha2 = alpha * alpha;
                        float d = (NdotH * alpha2 - NdotH) * NdotH + 1.0;
                        float D = alpha2 / (M_PI_F * d * d + 1e-6);

                        // G — Smith joint approx (OpenJK V_SmithJointApprox)
                        float Vis_SmithV = NdotL * (max(NdotV, 0.001) * (1.0 - alpha) + alpha);
                        float Vis_SmithL = NdotV * (NdotL * (1.0 - alpha) + alpha);
                        float G = 0.5 / max(Vis_SmithV + Vis_SmithL, 1e-6);

                        // F — Schlick Fresnel (OpenJK F_Schlick variant)
                        float3 F0 = mix(float3(0.04), texel.rgb, metallic);
                        float3 F  = F0 + (float3(1.0) - F0) * pow(1.0 - VdotH, 5.0);

                        // Specular (D * F * G), pre-multiplied by NdotL
                        float3 spec = D * F * G;

                        // Sun intensity scaled UP to compensate for our
                        // single-light no-IBL setup. Real PBR rigs have
                        // many lights + sky contribution; we approximate
                        // by boosting the one light we have.
                        float3 sunColor = uniforms.sunColor.w > 0.5
                            ? uniforms.sunColor.rgb * (2.4 * clamp(uniforms.sunIntensity, 0.25, 4.0))
                            : float3(2.4, 2.2, 1.9);  // warmish white sun

                        /* The Q3-lit base is the sole diffuse carrier. Add
                         * only direct specular here; retaining a second
                         * Burley diffuse term would double-light dielectrics,
                         * while multiplying the legacy base by (1-metallic)
                         * would make authored metals black again. */
                        float3 radiance = spec * sunColor * NdotL;

                        /* PBR Phase 6 — IBL specular reflection.
                         *
                         * The Q3 lightgrid/local-light result above is the
                         * diffuse/ambient carrier. The environment cube adds
                         * only its roughness-filtered specular response here.
                         * envCube is the 64²×6 procedural sky-gradient
                         * generated by ensurePBREnvCube() on first entity
                         * draw; mip chain via blit `generateMipmaps`.
                         *
                         * Specular: sample at reflection vector R = reflect(-V, N),
                         *   mip = roughness * maxMip (Epic split-sum
                         *   pre-filter approximation: rough surfaces sample
                         *   blurred mips, mirrors sample sharp mip 0).
                         * Fresnel at NdotV (Karis simplification — no half
                         *   vector for env sampling). max(1-roughness, F0)
                         *   guards against over-bright dim metals at rough=1.
                         * Null-guard: when envCube is unbound (cvar off or
                         * cube alloc failed), the specular term is zero while
                         * q3LitBase remains intact.
                         */
                        float3 iblTerm = float3(0.0);
                        // Skip IBL specular on stages that use tcGen
                        // environment — vanilla Q3 already samples a 2D
                        // envmap-source texture (envmapyel/gold etc.) via
                        // view-derived UVs; adding the cube IBL specular
                        // on top double-stacks the reflection and renders
                        // health/yellow + ammo pickups as mirror chrome of
                        // env/space1 instead of the intended yellow-tinted
                        // chrome. The Q3-lit base remains intact either way.
                        if (!is_null_texture(envCube) && entTcGenMode != 1) {
                            float maxMipF = float(envCube.get_num_mip_levels() - 1);
                            float3 R = reflect(-V, worldN);
                            float specMip = roughness * maxMipF;
                            float3 specularIBL = envCube.sample(envSampler, R, level(specMip)).rgb;
                            // Karis NdotV Fresnel with roughness floor
                            float3 F_v = F0 + (max(float3(1.0 - roughness), F0) - F0)
                                              * pow(1.0 - NdotV, 5.0);
                            /* Diffuse environment fill already exists in
                             * q3LitBase via the lightgrid/local-light path. */
                            iblTerm = F_v * specularIBL;
                        }

                        float3 localSpecular = float3(0.0);
                        if (uniforms.suppressDlights == 0u) {
                            localSpecular = entityDlightSpecular(
                                in.worldPos, worldN, V, roughness, F0, dlights);
                        }

                        // Preserve Q3 lightgrid + local diffuse, then layer
                        // sun, local-light and environment specular on top.
                        base.rgb = q3LitBase + radiance + localSpecular + iblTerm;
                    }

                    // Fresnel rim — fires for ALL entities (including the
                    // GGX-path rocket). For rough/matte surfaces it adds
                    // the silhouette accent that proper PBR alone produces
                    // via shadowed-edge contrast.
                    // Phase F — pbrRimParams.x = peak intensity (default 0.55),
                    // pbrRimParams.y = Fresnel exponent (default 2.5).
                    float fresnel = pow(1.0 - NdotV, pbrRimParams.y);
                    float3 rimColor = mix(
                        float3(0.75, 0.75, 0.78),
                        base.rgb * 1.25 + 0.15,
                        metallic
                    );
                    /*
                     * pbrRimParams.x is an actual intensity gate. The old
                     * mix(0.20, intensity, ...) left a non-zero rim even when
                     * Swift intentionally bound intensity=0 for entities, which
                     * showed up as the white halo/outline around weapons and
                     * pickups. Keep the roughness shaping, but multiply by the
                     * requested peak so 0 really means OFF.
                     */
                    float rimStrength = fresnel
                                      * pbrRimParams.x
                                      * mix(0.35, 1.0, 1.0 - roughness);
                    // GGX-path entities (full PBR) get a much subtler rim
                    // accent than rim-only entities — they already have
                    // proper specular from the BRDF.
                    rimStrength *= hasFullPBR ? 0.35 : 1.0;
                    base.rgb = mix(base.rgb, rimColor, saturate(rimStrength));
                }
            }
            // 2026-06-10: viewmodel base-color floor. Applied BEFORE emissive
            // so glow ride-alongs are unaffected. Gate: `.y > 0.5` means
            // "this draw is RF_DEPTHHACK (first-person weapon)". Floor:
            // `.x = r_pbr_viewmodel_floor` (default 0). Reads
            // `texel.rgb` as the unlit albedo sample so the viewmodel always
            // shows its real material color through low-energy IBL — a
            // gameplay readability exception, not a PBR correctness fix.
            // World, entity pickup, and HUD sub-pass draws keep the default
            // (0,0,0,0) which makes the gate false and the floor a no-op.
            if (uniforms.viewmodelParams.y > 0.5) {
                // 2026-06-19: albedo-PROPORTIONAL floor fails for dark-albedo
                // metal weapons. The rocket launcher (metallic=1.0, dark RTX
                // albedo) has zero PBR diffuse and reflects only the ~0.08
                // grey env cube, so the lit result is ~0.05; the proportional
                // lift `dark_albedo * 0.65` is still near-black. Add an
                // ABSOLUTE minimum (`floor * 0.25`) so even a near-black
                // albedo gets a readable grey silhouette, while bright-albedo
                // weapons (machinegun) still take the larger proportional
                // term and look unchanged. floor=0 → both terms 0 → no-op.
                float vmFloor = uniforms.viewmodelParams.x;
                float3 vmFloorTerm = max(texel.rgb * vmFloor, float3(vmFloor * 0.25));
                base.rgb = max(base.rgb, vmFloorTerm);
            }
            // World-entity readability floor (non-viewmodel pickups). Full-metal
            // items (rocket launcher, plasma, ammo, health: metallic=1.0) have
            // zero PBR diffuse and only reflect the IBL cube; under the near-black
            // procedural envcube they go near-invisible (black silhouette / faint
            // Fresnel edge). Lift world entities by their unlit albedo so pickups
            // stay visible. Gate `.y <= 0.5` = NOT a viewmodel; `.w` =
            // r_pbr_entity_floor strength (0 = off). `.z` is the RT debug mask.
            if (uniforms.viewmodelParams.y <= 0.5 && uniforms.viewmodelParams.w > 0.0) {
                // 2026-06-19: same absolute-minimum hybrid as the viewmodel
                // floor above. Dark-albedo metal PICKUPS (rocket launcher on
                // the ground) need a guaranteed minimum, not just albedo*floor
                // — otherwise they read as black silhouettes against the dark
                // env-cube reflection.
                float entFloor = uniforms.viewmodelParams.w;
                float3 entFloorTerm = max(texel.rgb * entFloor, float3(entFloor * 0.25));
                base.rgb = max(base.rgb, entFloorTerm);
            }
            // Emissive accumulation. Same pattern as q3_world_fragment;
            // gated on intensity > 0 so the default zero-emission path
            // skips the sample. Sub-rect atlas remap (when active) used
            // the same texCoord, so emissive ride-alongs are consistent.
            if (uniforms.emissiveParams.w > 0.0) {
                float3 eSample = emissiveTexture.sample(textureSampler, materialUV).rgb;
                base.rgb += eSample * uniforms.emissiveParams.xyz * uniforms.emissiveParams.w;
            }
            /* Entity fog must be the final material operation. Applying it
             * before the PBR and emissive layers lets those layers punch
             * through the fog. Additive stages attenuate source colour rather
             * than receiving a fog-coloured rectangle. */
            if (uniforms.fogColorDistance.w > 0.0) {
                float f = q3InterpolatedFogFactor(in.fogTexCoord);
                bool additiveEntity = (uniforms.additiveClampParams.y > 0.5 &&
                                       uniforms.additiveClampParams.y < 1.5) ||
                                      uniforms.additiveClampParams.y > 4.5;
                if (additiveEntity) {
                    base.rgb *= (1.0 - saturate(f));
                } else {
                    base.rgb = mix(base.rgb,
                                   q3ResolvedFogColor(uniforms.fogColorDistance.xyz),
                                   saturate(f));
                }
            }
            // 2026-06-19: additive-stage brightness cap. Additive/additive-full
            // entity stages pass `additiveClampParams.x = r_rt_entity_additive_max`
            // here; their bright chrome-envmap / explosion specular otherwise
            // blooms and reads through dark RT walls even though the .lessEqual
            // depth test passed. Non-additive draws pass a huge .x so this is a
            // no-op. Applied AFTER emissive so the cap bounds the full additive
            // contribution this draw blends onto the destination.
            base.rgb = min(base.rgb, float3(uniforms.additiveClampParams.x));
            return base;
        }


        /* ================ Sky rendering ================
         * Q3 sky is NOT drawn with mesh UVs. The BSP's sky brushes
         * mark a region of screen; actual sky texture is sampled by
         * view direction (spherical projection for cloud-dome skies,
         * or cubemap for skybox skies). We do the spherical map.
         *
         * Vertex: output world-space position.
         * Fragment: direction = normalize(worldPos - cameraPos);
         *           uv.x = atan2(dir.y, dir.x) mapped to [0,1]
         *           uv.y = asin(dir.z) mapped to [0,1]
         * Pipeline: no depth write, no lightmap, no vertex color.
         */
        struct SkyVertexOut {
            float4 position [[position]];
            float3 worldPos;
            float2 scrollTex;  // raw mesh UV (used for scrolling cloud uv-dome optional)
        };

        vertex SkyVertexOut q3_sky_vertex(const device WorldVertexIn *vertices [[buffer(0)]],
                                          constant WorldUniforms &uniforms [[buffer(1)]],
                                          uint vertexID [[vertex_id]]) {
            SkyVertexOut out;
            WorldVertexIn inVertex = vertices[vertexID];
            out.position = uniforms.viewProjection * float4(inVertex.position, 1.0);
            // Push to max depth so sky always renders behind everything
            out.position.z = out.position.w;
            out.worldPos = inVertex.position;
            out.scrollTex = inVertex.texCoord;
            return out;
        }

        fragment float4 q3_sky_fragment(SkyVertexOut in [[stage_in]],
                                        constant WorldUniforms &uniforms [[buffer(1)]],
                                        constant WorldDrawUniforms &drawUniforms [[buffer(0)]],
                                        texture2d<float> skyTexture [[texture(0)]],
                                        sampler textureSampler [[sampler(0)]]) {
            // Q3 cloud-dome sky: a single texture projected onto a
            // virtual sphere around the camera. NOT lat-lon (zenith
            // singularity), NOT hard cube-face switch (visible seams
            // where faces meet — the diagonal bands we saw in the
            // prior build). Instead we sample all three axis-aligned
            // cube projections and blend with weights that sharpen
            // toward the dominant axis, so the sum is smooth
            // everywhere. `pow(abs(dir), 4)` gives a narrow bell
            // around each axis; normalization keeps the final color
            // energy-preserving. This matches Q3's "fake spherical
            // projection without poles" look without true cubemaps.
            float3 dir = normalize(in.worldPos - uniforms.cameraPos);
            float3 a = abs(dir);

            // Blend weights: pow(|dir|, 4) sharpens each axis's
            // contribution near its face, softens it into adjacent
            // faces across the seams. Divide by sum to normalize —
            // keeps total contribution = 1.
            float3 w = pow(a, float3(4.0));
            float wSum = max(w.x + w.y + w.z, 1e-4);
            w /= wSum;

            // Three axis-aligned cube projections. NO V-flip on the
            // negative-axis half — with blended sampling the apparent
            // "mirror" at each axis center is invisible (the `pow(4)`
            // weight near zero collapses that face's contribution to
            // ~0 anyway). Adding a V-flip here would create a
            // discontinuity inside the blend, re-introducing seams.
            // 1e-4 floor prevents divide-by-zero exactly on the axis
            // (dir = (±1, 0, 0) etc.) where the other two components
            // collapse.
            float2 uvX = float2(-dir.y, dir.z) / max(a.x, 1e-4) * 0.5 + 0.5;
            float2 uvY = float2( dir.x, dir.z) / max(a.y, 1e-4) * 0.5 + 0.5;
            float2 uvZ = float2( dir.x, -dir.y) / max(a.z, 1e-4) * 0.5 + 0.5;

            // Apply the full tcMod chain to each of the three axis-aligned
            // projections uniformly. killsky stacks scale+scroll; order
            // matters. We iterate the chain the same as the world fragment.
            int skyModCount = drawUniforms.tcModCount;
            if (skyModCount > 0) {
                int t = int(drawUniforms.tcModType.x + 0.5);
                uvX = applyTcMod(uvX, in.worldPos, t, drawUniforms.tcModParams0, drawUniforms.timeSeconds);
                uvY = applyTcMod(uvY, in.worldPos, t, drawUniforms.tcModParams0, drawUniforms.timeSeconds);
                uvZ = applyTcMod(uvZ, in.worldPos, t, drawUniforms.tcModParams0, drawUniforms.timeSeconds);
            }
            if (skyModCount > 1) {
                int t = int(drawUniforms.tcModType.y + 0.5);
                uvX = applyTcMod(uvX, in.worldPos, t, drawUniforms.tcModParams1, drawUniforms.timeSeconds);
                uvY = applyTcMod(uvY, in.worldPos, t, drawUniforms.tcModParams1, drawUniforms.timeSeconds);
                uvZ = applyTcMod(uvZ, in.worldPos, t, drawUniforms.tcModParams1, drawUniforms.timeSeconds);
            }
            if (skyModCount > 2) {
                int t = int(drawUniforms.tcModType.z + 0.5);
                uvX = applyTcMod(uvX, in.worldPos, t, drawUniforms.tcModParams2, drawUniforms.timeSeconds);
                uvY = applyTcMod(uvY, in.worldPos, t, drawUniforms.tcModParams2, drawUniforms.timeSeconds);
                uvZ = applyTcMod(uvZ, in.worldPos, t, drawUniforms.tcModParams2, drawUniforms.timeSeconds);
            }
            if (skyModCount > 3) {
                int t = int(drawUniforms.tcModType.w + 0.5);
                uvX = applyTcMod(uvX, in.worldPos, t, drawUniforms.tcModParams3, drawUniforms.timeSeconds);
                uvY = applyTcMod(uvY, in.worldPos, t, drawUniforms.tcModParams3, drawUniforms.timeSeconds);
                uvZ = applyTcMod(uvZ, in.worldPos, t, drawUniforms.tcModParams3, drawUniforms.timeSeconds);
            }

            float4 sX = skyTexture.sample(textureSampler, uvX);
            float4 sY = skyTexture.sample(textureSampler, uvY);
            float4 sZ = skyTexture.sample(textureSampler, uvZ);

            float3 sky = sX.rgb * w.x + sY.rgb * w.y + sZ.rgb * w.z;
            return float4(sky, 1.0);
        }
        """

        private var commandQueue: MTLCommandQueue?
        private var portalColorTexture: MTLTexture?
        private var portalDepthTexture: MTLTexture?
        private var portalTextureSize = MTLSize(width: 0, height: 0, depth: 1)
        private var portalActiveLogKey: String?

        /* MetalFX spatial upscale (Q3UpscaleQuality picker).
         *   - upscaleQuality is read once from UserDefaults at Coordinator
         *     init. Quake3_iOSApp also calls Q3_SetRenderResolution() before
         *     Quake3_Init so Q3's cmdline gets r_customwidth/height matching
         *     upscaleColorTarget's dimensions.
         *   - When != .native: every frame's main render encoder is pointed
         *     at upscaleColorTarget instead of the drawable, viewport +
         *     depth attachment use the RT's size, and after encoder.endEncoding
         *     the spatialScaler upscales RT → drawable. encodePostprocess
         *     still runs on the drawable (full-res tone curve).
         *   - When .native: the RT is nil and we render direct to drawable
         *     like before. spatialScaler is also nil — no MetalFX overhead. */
        private var upscaleQuality: Q3UpscaleQuality = Q3UpscaleQuality.current
        private var frameInterpolation: Q3FrameInterpolation = Q3FrameInterpolation.current
        private var upscaleColorTarget: MTLTexture?
        /// HDR linear-color resolve target at drawable size before final LDR postprocess.
        private var upscaleResolvedColorTarget: MTLTexture?
        private var upscaleDepthTarget: MTLTexture?
        #if canImport(MetalFX)
        private var spatialScaler: MTLFXSpatialScaler?
        private var spatialToneMappedTexture: MTLTexture?
        private var metalFXSpatialKey: [Int] = []
        #endif
        // Opt-in until paired device captures and timings establish a winner.
        private let spatialUpscaleBackend = ProcessInfo.processInfo.environment["Q3_SPATIAL_UPSCALER"] ?? "bilinear"
        private var spatialUpscalePipelineState: MTLComputePipelineState?
        /// Cached (inputW, inputH, outputW, outputH) the scaler was built
        /// for; rebuild lazily on any change (drawable resize, quality flip).
        private var spatialScalerKey: (Int, Int, Int, Int, MTLPixelFormat) = (0, 0, 0, 0, .invalid)

        /* MetalFX frame interpolation (Q3FrameInterpolation). Stage23 keeps
         * this RT/native-only: Stage17 exports motion/depth only from the RT
         * path, and native output avoids mixing FI with the older spatial
         * upscale path. The scene color textures contain 3D only; HUD/UI is
         * drawn afterward into the drawable for both generated and real frames. */
        private let fiSceneRingCount = Coordinator.maxInflightFrames + 1
        private let fiOutputRingCount = Coordinator.maxInflightFrames + 1
        private var fiSceneColorTargets: [MTLTexture?] = Array(repeating: nil, count: Coordinator.maxInflightFrames + 1)
        private var fiOutputTargets: [MTLTexture?] = Array(repeating: nil, count: Coordinator.maxInflightFrames + 1)
        private var fiTextureKey: (Int, Int, MTLPixelFormat) = (0, 0, .invalid)
        private var fiNextSceneSlot = 0
        private var fiNextOutputSlot = 0
        private var fiPreviousSceneSlot: Int?
        private var fiPendingDisplayTexture: MTLTexture?
        private var fiPendingDisplaySlot: Int?
        private var fiLoggedReady = false
        private var fiLoggedUnavailableReasons = Set<String>()
        private var fiLastRealFrameWallTime: CFTimeInterval?
        var fiLastRTMotionWasReset = true
        var fiLastRTMotionResetReason = "not-ready"
        var fiLastRTTraceWidth = 0
        var fiLastRTTraceHeight = 0
        private var fiPresentedFrames: UInt64 = 0
        private var fiRenderedFrames: UInt64 = 0
        private var fiLastStatsTime: CFTimeInterval = CACurrentMediaTime()
        private var fiLastStatsPresented: UInt64 = 0
        private var fiLastStatsRendered: UInt64 = 0

        /// (Re)build the offscreen color + depth RT and the MTLFXSpatialScaler
        /// for the given input/output dimensions. Returns false if the device
        /// can't host MetalFX (very old hardware) — caller falls back to direct
        /// rendering. Called from draw() lazily when upscaleQuality != .native.
        private func ensureSpatialUpscaleTargets(device: MTLDevice,
                                                 inputW: Int, inputH: Int,
                                                 outputW: Int, outputH: Int,
                                                 colorFormat: MTLPixelFormat) -> Bool {
            let sceneColorFormat = colorFormat == .invalid ? MTLPixelFormat.bgra8Unorm : colorFormat
            let resolveColorFormat = MTLPixelFormat.rgba16Float
            let key = (inputW, inputH, outputW, outputH, sceneColorFormat)
            if upscaleColorTarget != nil && upscaleResolvedColorTarget != nil &&
                upscaleDepthTarget != nil && spatialScalerKey == key { return true }

            // Color RT (.private, [renderTarget, shaderRead] — Q3 renders
            // INTO this, compute scaler READS this. The format must match the
            // render pipeline states, which are built against MTKView's
            // colorPixelFormat; using RGBA16F here trips Metal validation and
            // corrupts unvalidated device output.
            let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: sceneColorFormat,
                width: inputW, height: inputH, mipmapped: false)
            colorDesc.usage = [.renderTarget, .shaderRead]
            colorDesc.storageMode = .private
            colorDesc.textureType = .type2D
            guard let color = device.makeTexture(descriptor: colorDesc) else {
                print("[MetalFX] ensureSpatialUpscaleTargets: color RT alloc failed (\(inputW)×\(inputH))")
                return false
            }
            color.label = "Q3.upscale.color"
            upscaleColorTarget = color

            let resolvedDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: resolveColorFormat,
                width: outputW, height: outputH, mipmapped: false)
            resolvedDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            resolvedDesc.storageMode = .private
            resolvedDesc.textureType = .type2D
            guard let resolved = device.makeTexture(descriptor: resolvedDesc) else {
                print("[MetalFX] ensureSpatialUpscaleTargets: resolve RT alloc failed (\(outputW)×\(outputH))")
                return false
            }
            resolved.label = "Q3.upscale.resolve"
            upscaleResolvedColorTarget = resolved

            // Depth RT (.private, renderTarget) — same dims as color RT.
            let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .depth32Float,
                width: inputW, height: inputH, mipmapped: false)
            depthDesc.usage = [.renderTarget]
            depthDesc.storageMode = .private
            depthDesc.textureType = .type2D
            guard let depth = device.makeTexture(descriptor: depthDesc) else {
                print("[MetalFX] ensureSpatialUpscaleTargets: depth RT alloc failed (\(inputW)×\(inputH))")
                return false
            }
            depth.label = "Q3.upscale.depth"
            upscaleDepthTarget = depth

            spatialScalerKey = key
            let logMessage = "[Q3-UPSCALE] targets input=\(inputW)x\(inputH) output=\(outputW)x\(outputH) requestedBackend=\(spatialUpscaleBackend) sceneFormat=\(sceneColorFormat) resolveFormat=\(resolveColorFormat) postprocessOutputFormat=drawable(\(colorFormat)) quality=\(upscaleQuality.label)"
            print(logMessage)
            pbrLog(logMessage)
            return true
        }

        @MainActor
        private func fiLogUnavailable(_ reason: String) {
            if fiLoggedUnavailableReasons.insert(reason).inserted {
                print("[Q3-FI] unavailable reason=\(reason)")
            }
        }

        @MainActor
        func resetFrameInterpolationHistory(reason: String) {
            fiPreviousSceneSlot = nil
            fiPendingDisplayTexture = nil
            fiPendingDisplaySlot = nil
            fiLastRealFrameWallTime = nil
            fiLastRTMotionWasReset = true
            fiLastRTMotionResetReason = reason
        }

        @MainActor
        private func ensureFrameInterpolationTargets(device: MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat) -> Bool {
            let w = max(1, width)
            let h = max(1, height)
            let key = (w, h, pixelFormat)
            if fiTextureKey == key,
               fiSceneColorTargets.allSatisfy({ $0 != nil }),
               fiOutputTargets.allSatisfy({ $0 != nil }) {
                return true
            }
            let sceneDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: w, height: h, mipmapped: false)
            sceneDesc.usage = [.renderTarget, .shaderRead]
            sceneDesc.storageMode = .private
            sceneDesc.textureType = .type2D
            let outputDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: w, height: h, mipmapped: false)
            outputDesc.usage = [.shaderRead, .shaderWrite]
            outputDesc.storageMode = .private
            outputDesc.textureType = .type2D
            var sceneTargets: [MTLTexture?] = []
            sceneTargets.reserveCapacity(fiSceneRingCount)
            for i in 0..<fiSceneRingCount {
                guard let tex = device.makeTexture(descriptor: sceneDesc) else { fiLogUnavailable("target-alloc-scene"); return false }
                tex.label = "Q3.FI.scene.\(i)"
                sceneTargets.append(tex)
            }
            var outputTargets: [MTLTexture?] = []
            outputTargets.reserveCapacity(fiOutputRingCount)
            for i in 0..<fiOutputRingCount {
                guard let tex = device.makeTexture(descriptor: outputDesc) else { fiLogUnavailable("target-alloc-output"); return false }
                tex.label = "Q3.FI.output.\(i)"
                outputTargets.append(tex)
            }
            fiSceneColorTargets = sceneTargets
            fiOutputTargets = outputTargets
            fiTextureKey = key
            fiNextSceneSlot = 0
            fiNextOutputSlot = 0
            resetFrameInterpolationHistory(reason: "target-resize")
            return true
        }

        @MainActor
        private func nextFrameInterpolationSceneTarget(device: MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat) -> (texture: MTLTexture, slot: Int)? {
            guard ensureFrameInterpolationTargets(device: device, width: width, height: height, pixelFormat: pixelFormat) else { return nil }
            var slot = fiNextSceneSlot % fiSceneRingCount
            for _ in 0..<fiSceneRingCount {
                if slot != fiPreviousSceneSlot && slot != fiPendingDisplaySlot, let tex = fiSceneColorTargets[slot] {
                    fiNextSceneSlot = (slot + 1) % fiSceneRingCount
                    return (tex, slot)
                }
                slot = (slot + 1) % fiSceneRingCount
            }
            fiLogUnavailable("scene-ring-exhausted")
            return nil
        }

        @MainActor
        private func nextFrameInterpolationOutputTarget() -> MTLTexture? {
            guard !fiOutputTargets.isEmpty else { return nil }
            for _ in 0..<fiOutputRingCount {
                let slot = fiNextOutputSlot % fiOutputRingCount
                fiNextOutputSlot = (slot + 1) % fiOutputRingCount
                if let tex = fiOutputTargets[slot] { return tex }
            }
            return nil
        }

        @MainActor
        private func canUseFrameInterpolation(device: MTLDevice?, outputW: Int, outputH: Int, upscaleActive: Bool) -> Bool {
            guard frameInterpolation == .on else { return false }
            guard let device else { fiLogUnavailable("no-device"); return false }
            guard outputW > 0 && outputH > 0 else { fiLogUnavailable("bad-size"); return false }
            guard !upscaleActive else { fiLogUnavailable("upscale-active-stage23-native-only"); return false }
            guard Q3_RTMix() > 0 else { fiLogUnavailable("rt-inactive-stage23-rt-only"); return false }
            guard Q3MetalRenderer_IsWorldLoaded() != 0 else { fiLogUnavailable("world-not-loaded"); return false }
            #if canImport(MetalFX) && !os(visionOS)
            if #available(iOS 26.0, macOS 26.0, *) {
                guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { fiLogUnavailable("device-unsupported"); return false }
                return true
            } else {
                fiLogUnavailable("os-unavailable")
                return false
            }
            #else
            fiLogUnavailable("symbol-unavailable")
            return false
            #endif
        }

        /* ============ MTL4FX effect backend (iOS 27 / macOS 27) ============
         *
         * The MTL4FX* variants of the MetalFX effects are NOT drop-in
         * replacements for the MTLFX* ones. They inherit every configuration
         * property from the shared MTLFX*Base protocols, but the encode entry
         * point differs:
         *
         *   MTLFX*   - encodeToCommandBuffer:(id<MTLCommandBuffer>)
         *   MTL4FX*  - encodeToCommandBuffer:(id<MTL4CommandBuffer>)
         *
         * MTL4CommandBuffer is a separate protocol with no bridging to
         * MTLCommandBuffer: it is created from MTLDevice, has an explicit
         * beginCommandBuffer(allocator:)/endCommandBuffer() lifecycle, and is
         * submitted through an MTL4CommandQueue instead of the classic
         * MTLCommandQueue. This renderer is MTKView-driven and only ever holds
         * a classic MTLCommandBuffer, so an MTL4FX effect has to run in its own
         * MTL4 command buffer.
         *
         * Ordering against the frame happens entirely on the GPU through a pair
         * of MTLSharedEvents, which both command-buffer families accept:
         *
         *   classic CB  encodeSignalEvent(produceEvent, value: n)  // inputs ready
         *   MTL4 queue  waitForEvent(produceEvent, value: n)
         *   MTL4 queue  commit([effectCommandBuffer])
         *   MTL4 queue  signalEvent(consumeEvent, value: n)        // output ready
         *   classic CB  encodeWaitForEvent(consumeEvent, value: n) // before read
         *
         * That keeps the frame in one classic command buffer — no frame split,
         * no CPU stall — while giving the GPU strict
         * inputs -> effect -> consumers ordering.
         *
         * Adoption is strictly opt-in per effect: any nil or thrown failure
         * marks the MTL4 command path unusable for the rest of the session and
         * the caller keeps its existing MTLFX backend. Because the classic
         * frame command buffer never changes at r_rt_denoise_metalfx4 0 on
         * pre-iOS-27 OSes, none of this code runs there. */
        #if canImport(MetalFX) && !os(visionOS)
        private var metal4Compiler: MTL4Compiler?
        private var metal4CompilerDevice: MTLDevice?
        private var metal4CommandQueue: MTL4CommandQueue?
        private var metal4ProduceEvent: MTLSharedEvent?
        private var metal4ConsumeEvent: MTLSharedEvent?
        private var metal4EventValue: UInt64 = 0
        /// One allocator per in-flight frame. An allocator may be reused for
        /// encoding as soon as endCommandBuffer() returns, so a ring this size
        /// never hands the same allocator to two live command buffers.
        private var metal4CommandAllocators: [MTL4CommandAllocator?] = Array(repeating: nil, count: Coordinator.maxInflightFrames + 1)
        private var metal4AllocatorSlot = 0
        var metal4CommandPathFailed = false
        private var metal4LoggedFallbacks = Set<String>()
        private var metal4LoggedBackends = Set<String>()

        @MainActor
        func metal4LogFallback(_ effect: String, _ reason: String) {
            if metal4LoggedFallbacks.insert("\(effect)|\(reason)").inserted {
                print("[Q3-METALFX4] \(effect) fallback: \(reason)")
            }
        }

        @MainActor
        func metal4LogBackend(_ effect: String, _ backend: String, _ reason: String) {
            if metal4LoggedBackends.insert("\(effect)|\(backend)|\(reason)").inserted {
                print("[Q3-METALFX4] \(effect) backend=\(backend) reason=\(reason)")
            }
        }

        /// True when the running OS can host MTL4FX effects at all.
        @MainActor
        func metal4Available() -> Bool {
            if #available(iOS 27.0, macOS 27.0, *) { return true }
            return false
        }

        /// The single cached MTL4Compiler every MTL4FX effect is built with.
        /// nil means MTL4FX is unusable and the caller must keep its MTLFX
        /// backend. Recreated if the MTLDevice instance ever changes.
        @MainActor
        func ensureMetal4Compiler(device: MTLDevice, effect: String) -> MTL4Compiler? {
            if let compiler = metal4Compiler, metal4CompilerDevice === device { return compiler }
            metal4Compiler = nil
            metal4CompilerDevice = nil
            guard metal4Available() else {
                metal4LogFallback(effect, "os-unavailable")
                return nil
            }
            let desc = MTL4CompilerDescriptor()
            desc.label = "Q3.metalfx4"
            do {
                let compiler = try device.makeCompiler(descriptor: desc)
                metal4Compiler = compiler
                metal4CompilerDevice = device
                return compiler
            } catch {
                metal4LogFallback(effect, "mtl4-compiler-nil(\(error.localizedDescription))")
                return nil
            }
        }

        /// Build the MTL4 queue plus the produce/consume shared events. Sticky
        /// failure: once this cannot be built we stop retrying and every effect
        /// stays on MTLFX for the rest of the session.
        @MainActor
        func ensureMetal4CommandPath(device: MTLDevice, effect: String) -> Bool {
            if metal4CommandPathFailed { return false }
            if metal4CommandQueue != nil, metal4ProduceEvent != nil, metal4ConsumeEvent != nil { return true }
            guard metal4Available() else {
                metal4CommandPathFailed = true
                metal4LogFallback(effect, "os-unavailable")
                return false
            }
            let queueDesc = MTL4CommandQueueDescriptor()
            queueDesc.label = "Q3.MTL4FX"
            let queue: MTL4CommandQueue?
            do {
                queue = try device.makeMTL4CommandQueue(descriptor: queueDesc)
            } catch {
                queue = nil
                metal4LogFallback(effect, "mtl4-command-queue-threw(\(error.localizedDescription))")
            }
            guard let queue else {
                metal4CommandPathFailed = true
                metal4LogFallback(effect, "mtl4-command-queue-nil")
                return false
            }
            guard let produceEvent = device.makeSharedEvent(), let consumeEvent = device.makeSharedEvent() else {
                metal4CommandPathFailed = true
                metal4LogFallback(effect, "shared-event-nil")
                return false
            }
            produceEvent.label = "Q3.MTL4FX.produce"
            consumeEvent.label = "Q3.MTL4FX.consume"
            metal4CommandQueue = queue
            metal4ProduceEvent = produceEvent
            metal4ConsumeEvent = consumeEvent
            return true
        }

        @MainActor
        private func nextMetal4CommandAllocator(device: MTLDevice, effect: String) -> MTL4CommandAllocator? {
            let count = metal4CommandAllocators.count
            guard count > 0 else { return nil }
            let slot = metal4AllocatorSlot % count
            metal4AllocatorSlot = (slot + 1) % count
            // Reusing an allocator without reset grows its command heaps.
            // A fresh allocator per effect avoids resetting storage still
            // consumed by another in-flight Metal4 command buffer. The
            // bounded recent slots plus the frame completion retain it.
            let desc = MTL4CommandAllocatorDescriptor()
            desc.label = "Q3.MTL4FX.allocator.\(slot)"
            do {
                let allocator = try device.makeCommandAllocator(descriptor: desc)
                metal4CommandAllocators[slot] = allocator
                return allocator
            } catch {
                metal4CommandPathFailed = true
                metal4LogFallback(effect, "mtl4-command-allocator-threw(\(error.localizedDescription))")
                return nil
            }
        }

        /// Run one MTL4FX effect in its own MTL4 command buffer, ordered
        /// against `commandBuffer` by the produce/consume shared events.
        /// Returns false when the MTL4 command path is unavailable; the caller
        /// must then use its MTLFX backend.
        @MainActor
        func encodeMetal4Effect(effect: String,
                                        device: MTLDevice,
                                        commandBuffer: MTLCommandBuffer,
                                        resources: [MTLResource],
                                        encode: (MTL4CommandBuffer) -> Void) -> Bool {
            guard !metal4CommandPathFailed else { return false }
            guard ensureMetal4CommandPath(device: device, effect: effect),
                  let queue = metal4CommandQueue,
                  let produceEvent = metal4ProduceEvent,
                  let consumeEvent = metal4ConsumeEvent,
                  let allocator = nextMetal4CommandAllocator(device: device, effect: effect) else { return false }
            /* MTLDevice/makeCommandBuffer() is the Metal 4 entry point; the
             * classic MTLCommandQueue/makeCommandBuffer() is a different
             * method on a different type. */
            guard let effectCommandBuffer = device.makeCommandBuffer() else {
                metal4CommandPathFailed = true
                metal4LogFallback(effect, "mtl4-command-buffer-nil")
                return false
            }
            // Metal 4 requires explicit residency for the caller-owned
            // textures that MetalFX accesses on its separate command queue.
            let residencyDescriptor = MTLResidencySetDescriptor()
            residencyDescriptor.label = "Q3.MTL4FX.\(effect).resources"
            residencyDescriptor.initialCapacity = resources.count
            guard let residencySet = try? device.makeResidencySet(descriptor: residencyDescriptor) else {
                metal4LogFallback(effect, "residency-set-nil")
                return false
            }
            for resource in resources { residencySet.addAllocation(resource) }
            residencySet.commit()
            // The classic frame waits for this effect before completing.
            // Retain its allocations and set until both queues have finished.
            commandBuffer.addCompletedHandler { [resources, residencySet, allocator] _ in
                withExtendedLifetime((resources, residencySet, allocator)) {}
            }
            metal4EventValue &+= 1
            let value = metal4EventValue
            effectCommandBuffer.label = "Q3.MTL4FX.\(effect)"
            commandBuffer.encodeSignalEvent(produceEvent, value: value)
            queue.waitForEvent(produceEvent, value: value)
            effectCommandBuffer.beginCommandBuffer(allocator: allocator)
            effectCommandBuffer.useResidencySet(residencySet)
            encode(effectCommandBuffer)
            effectCommandBuffer.endCommandBuffer()
            if value % 120 == 0 && ProcessInfo.processInfo.environment["Q3_LOGIC_TRACE"] == "1" {
                print("[MTL4FX-MEMORY] effect=\(effect) event=\(value) allocatorBytes=\(allocator.allocatedSize()) deviceBytes=\(device.currentAllocatedSize)")
            }
            let sampleTiming = metal4TimingEnabled && value % 30 == 0
            #if DEBUG
            let reportErrors = ProcessInfo.processInfo.environment["Q3_DIAG_GPU_ERRORS"] == "1"
            #else
            let reportErrors = false
            #endif
            if sampleTiming || reportErrors {
                let options = MTL4CommitOptions()
                let rtFrame = rtMetricsFrame + 1
                options.addFeedbackHandler { feedback in
                    if let error = feedback.error as NSError? {
                        print("[MTL4-ERROR] effect=\(effect) event=\(value) domain=\(error.domain) code=\(error.code) description=\(error.localizedDescription) info=\(error.userInfo)")
                    } else if sampleTiming {
                        let start = feedback.gpuStartTime
                        let end = feedback.gpuEndTime
                        let valid = start > 0 && end > start
                        print(String(format: "[MTL4-PERF] effect=%@ event=%llu rtFrame=%llu gpu=%.3fms start=%.6f end=%.6f valid=%d thermal=%ld lowPower=%d",
                                     effect, value, rtFrame, valid ? (end - start) * 1000 : -1,
                                     start, end, valid ? 1 : 0, ProcessInfo.processInfo.thermalState.rawValue,
                                     ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
                    } else if value <= 12 {
                        print("[MTL4-COMPLETE] effect=\(effect) event=\(value)")
                    }
                }
                queue.commit([effectCommandBuffer], options: options)
            } else {
                queue.commit([effectCommandBuffer])
            }
            queue.signalEvent(consumeEvent, value: value)
            commandBuffer.encodeWaitForEvent(consumeEvent, value: value)
            return true
        }
        #endif

        #if canImport(MetalFX) && !os(visionOS)
        @MainActor
        /// Descriptor configuration shared by both frame-interpolator backends.
        /// MTLFX and MTL4FX interpolators are built from the same
        /// MTLFXFrameInterpolatorDescriptor; only the factory method differs.
        private func configureFrameInterpolatorDescriptor(_ desc: MTLFXFrameInterpolatorDescriptor,
                                                          inputW: Int,
                                                          inputH: Int,
                                                          outputW: Int,
                                                          outputH: Int,
                                                          colorFormat: MTLPixelFormat) {
            desc.colorTextureFormat = colorFormat
            desc.outputTextureFormat = colorFormat
            desc.depthTextureFormat = .r32Float
            desc.motionTextureFormat = .rg16Float
            desc.uiTextureFormat = colorFormat
            desc.inputWidth = max(1, inputW)
            desc.inputHeight = max(1, inputH)
            desc.outputWidth = max(1, outputW)
            desc.outputHeight = max(1, outputH)
        }

        @MainActor
        private func ensureFrameInterpolator(device: MTLDevice, inputW: Int, inputH: Int, outputW: Int, outputH: Int, colorFormat: MTLPixelFormat) -> MTLFXFrameInterpolator? {
            guard #available(iOS 26.0, macOS 26.0, *) else { fiLogUnavailable("os-unavailable"); return nil }
            guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { fiLogUnavailable("device-unsupported"); return nil }
            let key = (inputW, inputH, outputW, outputH, colorFormat)
            if let frameInterpolator, frameInterpolatorKey == key { return frameInterpolator }
            let desc = MTLFXFrameInterpolatorDescriptor()
            configureFrameInterpolatorDescriptor(desc, inputW: inputW, inputH: inputH, outputW: outputW, outputH: outputH, colorFormat: colorFormat)
            guard let interpolator = desc.makeFrameInterpolator(device: device) else { fiLogUnavailable("makeFrameInterpolator-nil"); return nil }
            frameInterpolator = interpolator
            frameInterpolatorKey = key
            metal4LogBackend("frame-interpolator", "metalfx", "mtl4fx-not-selected input=\(inputW)x\(inputH) output=\(outputW)x\(outputH)")
            if !fiLoggedReady {
                print("[Q3-FI] frame interpolator ready input=\(inputW)x\(inputH) output=\(outputW)x\(outputH) color=\(colorFormat) motion=rg16Float depth=r32Float")
                fiLoggedReady = true
            }
            return interpolator
        }

        /// MTL4FX frame interpolator, preferred on iOS 27 / macOS 27. Returns
        /// nil — after logging one `[Q3-METALFX4] frame-interpolator fallback:`
        /// line — whenever the MTL4 backend cannot host the effect, so the
        /// caller drops to the MTLFX interpolator above. The MTL4 command path
        /// is verified here rather than at encode time so a failure can still
        /// fall back cleanly.
        @MainActor
        private func ensureFrameInterpolator4(device: MTLDevice, inputW: Int, inputH: Int, outputW: Int, outputH: Int, colorFormat: MTLPixelFormat) -> MTL4FXFrameInterpolator? {
            guard metal4Available() else { return nil }
            if metal4CommandPathFailed {
                /* The MTL4 command path is unusable for the rest of this
                 * session. Release any cached MTL4FX object so the MTLFX
                 * interpolator takes over instead of being skipped forever. */
                frameInterpolator4 = nil
                frameInterpolator4Key = (0, 0, 0, 0, .invalid)
                return nil
            }
            let key = (inputW, inputH, outputW, outputH, colorFormat)
            if let frameInterpolator4, frameInterpolator4Key == key { return frameInterpolator4 }
            guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else {
                metal4LogFallback("frame-interpolator", "device-unsupported")
                return nil
            }
            guard ensureMetal4CommandPath(device: device, effect: "frame-interpolator"),
                  let compiler = ensureMetal4Compiler(device: device, effect: "frame-interpolator") else { return nil }
            let desc = MTLFXFrameInterpolatorDescriptor()
            configureFrameInterpolatorDescriptor(desc, inputW: inputW, inputH: inputH, outputW: outputW, outputH: outputH, colorFormat: colorFormat)
            guard let interpolator = desc.makeFrameInterpolator(device: device, compiler: compiler) else {
                metal4LogFallback("frame-interpolator", "makeFrameInterpolator-nil")
                return nil
            }
            frameInterpolator4 = interpolator
            frameInterpolator4Key = key
            metal4LogBackend("frame-interpolator", "mtl4fx", "device-supported input=\(inputW)x\(inputH) output=\(outputW)x\(outputH)")
            return interpolator
        }
        #endif

        @MainActor
        private func encodeFrameInterpolation(commandBuffer: MTLCommandBuffer, device: MTLDevice, currentSceneTexture: MTLTexture, sceneView: Q3MetalSceneView?, renderW: Int, renderH: Int, realFrameDelta: CFTimeInterval) -> MTLTexture? {
            guard let previousSlot = fiPreviousSceneSlot, previousSlot >= 0, previousSlot < fiSceneColorTargets.count, let previousSceneTexture = fiSceneColorTargets[previousSlot] else { return nil }
            guard !fiLastRTMotionWasReset else { return nil }
            guard let depthTexture = rtGDepthTexture, let motionTexture = rtMotionTexture, fiLastRTTraceWidth > 0, fiLastRTTraceHeight > 0 else { fiLogUnavailable("gbuffer-missing"); return nil }
            #if canImport(MetalFX) && !os(visionOS)
            /* Prefer MTL4FX on iOS 27 / macOS 27. ensureFrameInterpolator4
             * returns nil (after one [Q3-METALFX4] fallback line) whenever the
             * MTL4 backend cannot host the effect, and the MTLFX interpolator
             * takes over unchanged. Both variants expose every configuration
             * property through MTLFXFrameInterpolatorBase, so the input setup
             * below is shared; only the encode call differs. */
            let interpolator4 = ensureFrameInterpolator4(device: device, inputW: fiLastRTTraceWidth, inputH: fiLastRTTraceHeight, outputW: renderW, outputH: renderH, colorFormat: currentSceneTexture.pixelFormat)
            let interpolatorFX: MTLFXFrameInterpolator? = interpolator4 == nil
                ? ensureFrameInterpolator(device: device, inputW: fiLastRTTraceWidth, inputH: fiLastRTTraceHeight, outputW: renderW, outputH: renderH, colorFormat: currentSceneTexture.pixelFormat)
                : nil
            let interpolatorBase: MTLFXFrameInterpolatorBase?
            if let interpolator4 {
                interpolatorBase = interpolator4
            } else {
                interpolatorBase = interpolatorFX
            }
            guard let interpolator = interpolatorBase,
                  let outputTexture = nextFrameInterpolationOutputTarget() else { return nil }
            interpolator.colorTexture = currentSceneTexture
            interpolator.prevColorTexture = previousSceneTexture
            interpolator.depthTexture = depthTexture
            interpolator.motionTexture = motionTexture
            interpolator.outputTexture = outputTexture
            interpolator.uiTexture = nil
            interpolator.isUITextureComposited = false
            interpolator.jitterOffsetX = 0.0
            interpolator.jitterOffsetY = 0.0
            interpolator.deltaTime = Float(max(realFrameDelta, 1.0 / 240.0))
            interpolator.nearPlane = 4.0
            interpolator.farPlane = 8192.0
            interpolator.fieldOfView = sceneView.map { $0.fovY } ?? 90.0
            interpolator.aspectRatio = Float(max(renderW, 1)) / Float(max(renderH, 1))
            interpolator.shouldResetHistory = false
            interpolator.isDepthReversed = false
            /* Stage17 rtMotion is UV-space cur-prev with top-left UV origin.
             * MetalFX wants current-pixel -> previous-pixel in pixel units.
             * Conversion: prev-cur = -(cur-prev), then multiply by the
             * motion/depth resolution. No Y flip: both spaces are top-left. */
            interpolator.motionVectorScaleX = -Float(max(fiLastRTTraceWidth, 1))
            interpolator.motionVectorScaleY = -Float(max(fiLastRTTraceHeight, 1))
            if #available(iOS 27.0, macOS 27.0, *) {
                interpolator.contentWidth = max(fiLastRTTraceWidth, 1)
                interpolator.contentHeight = max(fiLastRTTraceHeight, 1)
                interpolator.depthContentOffsetX = 0
                interpolator.depthContentOffsetY = 0
                interpolator.motionContentOffsetX = 0
                interpolator.motionContentOffsetY = 0
                interpolator.outputOffsetX = 0
                interpolator.outputOffsetY = 0
            }
            if let interpolator4 {
                /* MTL4FX encodes into an MTL4CommandBuffer, so the effect runs
                 * on the MTL4 queue ordered against this frame's classic
                 * command buffer by the produce/consume shared events. */
                guard encodeMetal4Effect(effect: "frame-interpolator",
                                         device: device,
                                         commandBuffer: commandBuffer,
                                         resources: [currentSceneTexture, previousSceneTexture,
                                                     depthTexture, motionTexture, outputTexture],
                                         encode: { interpolator4.encode(commandBuffer: $0) }) else {
                    fiLogUnavailable("mtl4-encode-failed")
                    return nil
                }
            } else {
                interpolatorFX?.encode(commandBuffer: commandBuffer)
            }
            return outputTexture
            #else
            fiLogUnavailable("symbol-unavailable")
            return nil
            #endif
        }

        @MainActor
        private func copyFrameInterpolationScene(_ source: MTLTexture, to destination: MTLTexture, commandBuffer: MTLCommandBuffer) {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { return }
            blit.label = "Q3.FI.copySceneToDrawable"
            blit.copy(from: source,
                      sourceSlice: 0,
                      sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: min(source.width, destination.width), height: min(source.height, destination.height), depth: 1),
                      to: destination,
                      destinationSlice: 0,
                      destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }

        @MainActor
        private func noteFrameInterpolationPresented(renderedRealFrame: Bool) {
            guard frameInterpolation == .on else { return }
            fiPresentedFrames &+= 1
            if renderedRealFrame { fiRenderedFrames &+= 1 }
            let now = CACurrentMediaTime()
            guard now - fiLastStatsTime >= 2.0 else { return }
            let dt = max(now - fiLastStatsTime, 0.0001)
            let presentedDelta = fiPresentedFrames &- fiLastStatsPresented
            let renderedDelta = fiRenderedFrames &- fiLastStatsRendered
            let presentedFps = Double(presentedDelta) / dt
            let renderFps = Double(renderedDelta) / dt
            print(String(format: "[Q3-FI] stats presentedFps=%.1f renderFps=%.1f latency=one-real-frame pending=%d", presentedFps, renderFps, fiPendingDisplayTexture == nil ? 0 : 1))
            fiLastStatsTime = now
            fiLastStatsPresented = fiPresentedFrames
            fiLastStatsRendered = fiRenderedFrames
        }

        @MainActor
        private func presentPendingFrameInterpolationDisplay(in view: MTKView, outputW: Int, outputH: Int) -> Bool {
            guard frameInterpolation == .on, let pendingTexture = fiPendingDisplayTexture else { return false }
            guard pendingTexture.width == outputW, pendingTexture.height == outputH else { resetFrameInterpolationHistory(reason: "pending-size-mismatch"); return false }
            guard let drawable = view.currentDrawable, let device = view.device, let commandQueue, let commandBuffer = commandQueue.makeCommandBuffer() else { return true }
            guard let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee else { resetFrameInterpolationHistory(reason: "pending-no-snapshot"); return false }
            commandBuffer.label = "Q3.FI.presentPending"
            frameInflightSemaphore.wait()
            var frameSemaphoreNeedsSignal = true
            func signalFrameSemaphoreIfNeeded() {
                if frameSemaphoreNeedsSignal {
                    frameSemaphoreNeedsSignal = false
                    frameInflightSemaphore.signal()
                }
            }
            defer { signalFrameSemaphoreIfNeeded() }
            let frameSlot = nextFrameSlot
            nextFrameSlot = (nextFrameSlot + 1) % Self.maxInflightFrames
            copyFrameInterpolationScene(pendingTexture, to: drawable.texture, commandBuffer: commandBuffer)
            let uiDepth = ensureSceneDepthTexture(device: device, width: outputW, height: outputH)
            let uiPass = makeLoadedRenderPassDescriptor(colorTexture: drawable.texture, depthTexture: uiDepth)
            uiPass.depthAttachment.loadAction = .clear
            uiPass.depthAttachment.storeAction = .store
            uiPass.depthAttachment.clearDepth = 1.0
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: uiPass) else { resetFrameInterpolationHistory(reason: "pending-ui-encoder-failed"); return false }
            encoder.label = "Q3.FI.ui.pendingReal"
            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(outputW), height: Double(outputH), znear: 0.0, zfar: 1.0))
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: outputW, height: outputH))
            encodeHUDAndUIPasses(encoder: encoder,
                                 snapshot: snapshot,
                                 device: device,
                                 frameSlot: frameSlot,
                                 renderW: outputW,
                                 renderH: outputH,
                                 mainSceneViewForLatePasses: Q3MetalRenderer_GetSceneView()?.pointee,
                                 mainFlaresDrawnBeforeFog: false)
            encoder.endEncoding()
            encodePostprocess(commandBuffer: commandBuffer, sourceTexture: drawable.texture, outputTexture: drawable.texture)
            fiPendingDisplayTexture = nil
            fiPendingDisplaySlot = nil
            noteFrameInterpolationPresented(renderedRealFrame: false)
            let frameSemaphore = frameInflightSemaphore
            commandBuffer.addCompletedHandler { _ in frameSemaphore.signal() }
            frameSemaphoreNeedsSignal = false
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return true
        }

        private var uiPipelineState: MTLRenderPipelineState?
        private var uiOpaquePipelineState: MTLRenderPipelineState?
        /* Full-intensity additive (GL_ONE/GL_ONE) — blendMode=5. */
        private var uiAdditivePipelineState: MTLRenderPipelineState?
        private var uiAdditiveFullPipelineState: MTLRenderPipelineState? { uiAdditivePipelineState }
        /* Alpha-modulated additive (GL_SRC_ALPHA/GL_ONE) — blendMode=1. */
        private var uiAdditiveAlphaPipelineState: MTLRenderPipelineState?
        private var uiFilterPipelineState: MTLRenderPipelineState?
        private var worldPipelineState: MTLRenderPipelineState?
        private var worldFilterPipelineState: MTLRenderPipelineState?
        private var worldAlphaPipelineState: MTLRenderPipelineState?
        private var fogVolumePipelineState: MTLRenderPipelineState?
        /* Two-slot scene-depth cache. Under rtWorldPostBeforeEntitiesActive +
         * upscaleActive on fogged maps, the fog pass ensures depth at render
         * resolution while the entity-post block re-ensures it at output
         * resolution in the same frame. A single size-keyed slot therefore
         * reallocated ~7.7 MB <-> ~30.9 MB every frame. Two LRU slots keep
         * both resolutions resident; texture contents are still re-populated
         * per use exactly as before, so render behaviour is unchanged. */
        private struct SceneDepthCacheEntry {
            let width: Int
            let height: Int
            let texture: MTLTexture
            var lastUsed: UInt64
        }

        private var sceneDepthCache: [SceneDepthCacheEntry] = []
        private var sceneDepthCacheTick: UInt64 = 0
        private static let sceneDepthCacheSlotCount = 2
        /* Alpha-modulated additive (GL_SRC_ALPHA/GL_ONE) — blendMode=1. */
        private var worldAdditivePipelineState: MTLRenderPipelineState?
        /* Full-intensity additive (GL_ONE/GL_ONE) — blendMode=5. NEVER
         * shared with worldAdditivePipelineState per strict blend-split. */
        private var worldAdditiveFullPipelineState: MTLRenderPipelineState?
        private var skyPipelineState: MTLRenderPipelineState?
        /* Full-intensity additive sky stage (GL_ONE/GL_ONE) — blendMode=5. */
        private var skyAdditivePipelineState: MTLRenderPipelineState?
        private var skyAdditiveFullPipelineState: MTLRenderPipelineState? { skyAdditivePipelineState }
        /* Alpha-modulated additive sky stage (GL_SRC_ALPHA/GL_ONE) — blendMode=1. */
        private var skyAdditiveAlphaPipelineState: MTLRenderPipelineState?
        private var skyDepthStencilState: MTLDepthStencilState?
        private var entityPipelineState: MTLRenderPipelineState?
        private var entityFilterPipelineState: MTLRenderPipelineState?
        private var entityAlphaPipelineState: MTLRenderPipelineState?
        private var entitySubtractPipelineState: MTLRenderPipelineState?
        private var entityAdditivePipelineState: MTLRenderPipelineState?
        /* Full-intensity additive (GL_ONE/GL_ONE) — distinct from
         * entityAdditivePipelineState (GL_SRC_ALPHA/GL_ONE) per strict
         * blend-split rule. */
        private var entityAdditiveFullPipelineState: MTLRenderPipelineState?
        private var additiveEntityDepthStencilState: MTLDepthStencilState?
        /* Always-pass depth state for multi-scene HUD sub-scene rendering.
         * The world pass writes world-scale depth values across the entire
         * framebuffer, and HUD sub-scenes draw origin-space geometry into a
         * small viewport inside that — lessEqual would reject sub-scene
         * fragments under nearby walls. This state ignores the existing
         * depth buffer entirely so HUD portraits always render on top. */
        private var alwaysPassDepthStencilState: MTLDepthStencilState?
        private var uiSamplerState: MTLSamplerState?
        private var worldSamplerState: MTLSamplerState?
        private var depthStencilState: MTLDepthStencilState?
        private var additiveDepthStencilState: MTLDepthStencilState?
        private var fogEqualDepthStencilState: MTLDepthStencilState?
        private var additiveLessDepthStencilState: MTLDepthStencilState?
        private var depthHackDepthStencilState: MTLDepthStencilState?
        private var sunShadowDepthStencilState: MTLDepthStencilState?
        private var fallbackDepthStencilState: MTLDepthStencilState?

        /* Final-image postprocess tone curve — port of Q2 MetalPostprocess.
         * In-place compute kernel on the drawable: rgb = saturate(rgb *
         * intensity); rgb = pow(rgb, gamma). Encoded after the main render
         * encoder ends and before commandBuffer.present(). Gated by
         * Q3_PostprocessEnabled() — when off, the compute pipeline is
         * never compiled (lazy init in ensurePostprocessPipeline). */
        private var postprocessPipelineState: MTLComputePipelineState?
        private var exposureReducePipelineState: MTLComputePipelineState?
        private var exposureBuffer: MTLBuffer?
        private var postprocessEncodeCount: Int = 0
        private var postprocessLogPrintedOnce: Bool = false
        private var postUpscaleSharpenLogPrintedOnce: Bool = false
        private var exposureLogPrintedOnce: Bool = false
        private var entityPostOrderLoggedOnce: Bool = false
        private var entityPostExposureLogCount: Int = 0
        private var postprocessLastWallTime: CFTimeInterval?

        var worldAccelerationStructure: MTLAccelerationStructure?
        var rtPipelineState: MTLComputePipelineState?
        // Step 2a: argument encoder for the rtKernel RTTexTable (buffer index 8).
        // Cached at pipeline creation; used per-frame to encode albedo/lightmap
        // plus RT PBR sidecar textures into one argument buffer.
        var rtTexArgEncoder: MTLArgumentEncoder?
        var rtBlendPipelineState: MTLComputePipelineState?
        var rtAccumPipelineState: MTLComputePipelineState?
        /* Negative cache for RT pipeline construction. Only SUCCESS used to be
         * cached, so a failing build re-entered every frame, recompiling the
         * ~1850-line RT Metal library from source each time. On iPhone 18
         * (AGXMetalG19P) the PSO build fails with XPC_ERROR_CONNECTION_INTERRUPTED
         * and that retry loop cost 1041 ms/frame (1.0 fps vs 8.3 ms / 120 fps with
         * RT off). Once set, all three ensure*Pipeline calls short-circuit. */
        /* RT kernels dispatch at 16x16; keep the PSO thread cap in lockstep. */
        static let rtMaxThreadsPerThreadgroup = 256
        private let metal4TimingEnabled = ProcessInfo.processInfo.environment["Q3_METAL4_TIMING"] == "1"
        var rtMSLVersionLogged = false
        var rtProbesRun = false
        var rtPipelineBuildFailed = false
        var rtTexture: MTLTexture?
        var rtAccumTexture: MTLTexture?
        var rtHistoryTexture: MTLTexture?
        var rtDenoisedTexture: MTLTexture?
        var rtCompositeTexture: MTLTexture?
        var rtGNormalTexture: MTLTexture?
        var rtGDepthTexture: MTLTexture?
        var rtGAlbedoTexture: MTLTexture?
        var rtGRoughnessTexture: MTLTexture?
        var rtDenoiseMaskTexture: MTLTexture?
        var rtReactiveMaskTexture: MTLTexture?
        let rtReactiveFXEnabled = ProcessInfo.processInfo.environment["Q3_RT_REACTIVE_FX"] == "1"
        var rtMotionTexture: MTLTexture?
        var rtDenoiseFence: MTLFence?
        #if canImport(MetalFX) && !os(visionOS)
        var rtTemporalDenoisedScaler: MTLFXTemporalDenoisedScaler?
        var frameInterpolator: MTLFXFrameInterpolator?
        /* MTL4FX counterparts of the two effects above. They share every
         * configuration property with the MTLFX variants through the
         * MTLFX*Base protocols, but they encode into an MTL4CommandBuffer
         * rather than an MTLCommandBuffer (see the MTL4FX effect backend
         * block below), so each backend keeps its own cache slot and its own
         * encode path. */
        var rtTemporalDenoisedScaler4: MTL4FXTemporalDenoisedScaler?
        var frameInterpolator4: MTL4FXFrameInterpolator?
        #endif
        var rtTemporalDenoisedScalerKey: (Int, Int, Int, Int, MTLPixelFormat) = (0, 0, 0, 0, .invalid)
        var rtTemporalDenoisedScaler4Key: (Int, Int, Int, Int, MTLPixelFormat) = (0, 0, 0, 0, .invalid)
        var frameInterpolatorKey: (Int, Int, Int, Int, MTLPixelFormat) = (0, 0, 0, 0, .invalid)
        var frameInterpolator4Key: (Int, Int, Int, Int, MTLPixelFormat) = (0, 0, 0, 0, .invalid)
        var rtWhiteTexture: MTLTexture?
        var pbrMissingTexture: MTLTexture?
        private var sunShadowPipelineState: MTLRenderPipelineState?
        private var sunShadowTexture: MTLTexture?
        private var sunShadowTextureSize = MTLSize(width: 0, height: 0, depth: 1)
        private var sunShadowLoggedMaps = Set<String>()
        var rtTextureSize = MTLSize(width: 0, height: 0, depth: 1)
        var rtCompositeTextureSize = MTLSize(width: 0, height: 0, depth: 1)
        var rtTexturePixelFormat: MTLPixelFormat = .invalid
        var worldASBuilt = false
        var worldASGeneration: UInt32 = 0
        var rtWorldBulges: [Int: SIMD3<Float>] = [:]
        struct RTWaterWave {
            let divisor: Float
            let base: Float
            let amplitude: Float
            let phase: Float
            let frequency: Float
        }
        var rtWaterWaves: [Int: RTWaterWave] = [:]
        let rtWaterEnabled = ProcessInfo.processInfo.environment["Q3_RT_WATER"] != "0"
        var rtWorldGeometryTime: Float?
        var rtPreviousWorldVertexBuffer: MTLBuffer?
        var rtASVertexBuffer: MTLBuffer?
        var rtASPositionBuffer: MTLBuffer?
        var rtASIndexBuffer: MTLBuffer?
        var entityAccelerationStructure: MTLAccelerationStructure?
        var entityASSize = 0
        var entityASLogCounter: UInt64 = 0
        var entityASRefitLogCounter: UInt64 = 0
        var entityASSkipLogCounter: UInt64 = 0
        var entityASDynamicFrameSerial: UInt64 = 0
        var entityASTopologySignature: UInt64 = 0
        var entityASVertexSignature: UInt64 = 0
        var entityASBufferSlot: Int = 0
        var entityASDemandSuspended = false
        private var entityASDemandLowFrames = 0
        var entityASDemandSuspendCount: UInt64 = 0
        var entityASDemandResumeCount: UInt64 = 0
        var entityASDemandLastGatePass: UInt32 = 0
        private var entityASDemandLastCandidates: UInt32 = 0
        private var entityASDemandLastFrameId: UInt64 = 0
        private var entityASDemandFrameSerial: UInt64 = 0
        private var entityASDemandLogSerial: UInt64 = 0
        private let entityASDemandReadback = RTEntityASDemandReadback()
        var rtPrimitiveMaterialBuffer: MTLBuffer?
        var rtEntityPrimitiveMaterialBuffer: MTLBuffer?
        var rtEntityReflectionMaterialLogCounter: UInt64 = 0
        var rtPrimitiveMaterialBufferCache: [UInt64: MTLBuffer] = [:]
        // Animated frames change slot assignments as well as material records.
        // Cache the complete immutable world state, before entity slots are added.
        struct RTAnimatedMaterialState {
            // Large maps repeat the same material over many adjacent triangles.
            // Keep those states as exact byte runs, expanding into a fresh immutable
            // GPU buffer on a hit. Small maps retain the zero-copy buffer cache.
            let buffer: MTLBuffer?
            let recordBytes: Data
            let runLengths: [Int]
            let bufferLength: Int
            var cachedBytes: Int { buffer?.length ?? (recordBytes.count + runLengths.count * MemoryLayout<Int>.stride) }
            let albedoHandles: [UInt32]
            let lightmapHandles: [UInt32]
            let classicLayers: Set<UInt32>
            let classicRelief: Set<UInt32>
            let postLightmapLayers: Set<UInt32>
            let animMapHandles: Set<UInt32>
            let emissive: RTEmissiveLightCache
        }
        var rtAnimatedMaterialCache: [UInt64: RTAnimatedMaterialState] = [:]
        var rtAnimatedMaterialLRU: [UInt64] = []
        var rtAnimatedMaterialCacheBytes = 0
        var rtAnimatedMaterialCacheHits = 0
        let rtAnimatedMaterialCacheEnabled = ProcessInfo.processInfo.environment["Q3_RT_ANIM_MATERIAL_CACHE"] != "0"
        let rtCompactMaterialCacheEnabled = ProcessInfo.processInfo.environment["Q3_RT_COMPACT_MATERIAL_CACHE"] != "0"
        let rtAnimatedMaterialCacheDiagnostics = ProcessInfo.processInfo.environment["Q3_RT_ANIM_MATERIAL_CACHE_DIAG"] == "1"
        let rtMaxAlbedoSlots = 176
        let rtMaxLightmapSlots = 64
        /* RT texture argument buffer tables. `rtAlbedoHandles[i]` is the
         * material handle for every parallel sidecar table slot: albedo,
         * normal, height, emissive, roughness, and metallic. Do not reserve
         * albedo slots for sidecar-only maps; authored sidecars are sampled
         * from their dedicated `texTable.*[i]` arrays. */
        var rtClassicLayerHandles = Set<UInt32>()
        var rtClassicReliefHandles = Set<UInt32>()
        var rtPostLightmapLayerHandles = Set<UInt32>()
        var rtClassicAnimMapHandles = Set<UInt32>()
        var rtHasClassicAnimMapMaterials = false
        var rtLastAnimatedMaterialGeneration: UInt32 = 0
        var rtAlbedoHandles = [UInt32](repeating: 0, count: 176)
        var rtLightmapHandles = [UInt32](repeating: 0, count: 64)
        var rtLogPrintedOnce = false
        var rtOverlayLogPrintedOnce = false
        var rtDebugViewLogSignature = ""
        var rtEmissiveTableLogPrintedOnce = false
        var rtRoughMetalTableLogSignature = ""
        // P0.2: one-shot log gate for the r_rt_preserve_entities mode line.
        private var rtPreserveEntitiesLogged = false
        // P1: per-map RT light set (RTX Remix authored, baked to JSON).
        private var rtLightBuffer: MTLBuffer?
        private var rtLightBufferCapacity: Int = 0
        private var rtLightCount: Int = 0
        private var rtLightMapName: String = ""
        private var rtDlightDiagLast: String = ""
        private var rtShadowCounterBuffers: [MTLBuffer] = []
        private var rtShadowCounterCursor: Int = 0
        private var rtLastShadowCounterLog: String = ""
        private var rtLastEntityReflectionCounterLog: String = ""
        private var rtEntityReflectionCounterLogSerial: UInt64 = 0
        // CPU copy for raster-side dlight injection (currentBakedDlights).
        private var rtLightsCPU: [RTLightGPU] = []
        // Authored lights sorted for RT truncation: slot-0 sun first, then locals by intensity.
        private var rtLightsPrioritizedCPU: [RTLightGPU] = []

        private struct RTLightGPU {
            var posRadius: SIMD4<Float>
            var colorIntensity: SIMD4<Float>
            var dirType: SIMD4<Float>
        }

        // Stage24: compact triangle area lights harvested from authored
        // emissive RT materials. Bound to rtKernel at buffer(9).
        let rtMaxEmissiveLights = 64
        private var rtEmissiveLightBuffer: MTLBuffer?
        private var rtEmissiveLightBufferCapacity: Int = 0
        var rtEmissiveLightsCPU: [RTEmissiveLightGPU] = []
        var rtEmissiveLightCount: Int = 0
        var rtEmissiveLightCandidateCount: Int = 0
        var rtEmissiveLightDroppedCount: Int = 0
        private var rtEmissiveNEELogSignature: String = ""
        var rtEmissiveAuditLogSignature: String = ""

        struct RTEmissiveLightGPU {
            var p0Area: SIMD4<Float>       // xyz = p0, w = triangle area
            var edge1Weight: SIMD4<Float>  // xyz = p1-p0, w = luma*area
            var edge2Primitive: SIMD4<Float> // xyz = p2-p0, w = primitive id
            var colorIntensity: SIMD4<Float> // rgb = authored emissive radiance, w = luma
        }

        struct RTEmissiveLightCache {
            var lights: [RTEmissiveLightGPU]
            var candidateCount: Int
            var droppedCount: Int
            var mapName: String
        }

        var rtEmissiveLightCache: [UInt64: RTEmissiveLightCache] = [:]

        enum RTPerfSample: Int, CaseIterable {
            case rasterStart = 0
            case rasterEnd
            case entityASBuildStart
            case entityASBuildEnd
            case traceStart
            case traceEnd
            case denoiseStart
            case denoiseEnd
            case blendStart
            case blendEnd
            case entityStart
            case entityEnd
            case uiStart
            case uiEnd
            case postStart
            case postEnd
        }

        final class RTPerfFrame: @unchecked Sendable {
            let sampleBuffer: MTLCounterSampleBuffer
            let frameId: UInt64
            let fpsEstimate: Double
            var cpuEntityUploadMs: Double = 0
            var cpuEntityASEncodeMs: Double = 0
            var cpuEntityMaterialMs: Double = 0
            var entityASBuilt = false
            var entityASRefit = false
            var entityASSkipped = false
            var entityASDemandSuspended = false
            var entityASDemandGatePass: UInt32 = 0
            var entityASDemandSuspendCount: UInt64 = 0
            var entityASDemandResumeCount: UInt64 = 0

            init(sampleBuffer: MTLCounterSampleBuffer, frameId: UInt64, fpsEstimate: Double) {
                self.sampleBuffer = sampleBuffer
                self.frameId = frameId
                self.fpsEstimate = fpsEstimate
            }
        }

        private final class RTEntityASDemandReadback: @unchecked Sendable {
            private let lock = NSLock()
            private var hasValue = false
            private var gatePass: UInt32 = 0
            var candidates: UInt32 = 0
            var frameId: UInt64 = 0

            func store(gatePass: UInt32, candidates: UInt32, frameId: UInt64) {
                lock.lock()
                self.gatePass = gatePass
                self.candidates = candidates
                self.frameId = frameId
                self.hasValue = true
                lock.unlock()
            }

            func take() -> (gatePass: UInt32, candidates: UInt32, frameId: UInt64)? {
                lock.lock()
                defer { lock.unlock() }
                guard hasValue else { return nil }
                hasValue = false
                return (gatePass, candidates, frameId)
            }
        }

        private var rtPerfTimestampCounterSet: MTLCounterSet?
        private var rtPerfMarkerBuffer: MTLBuffer?
        private var rtPerfReadyLogPrinted = false
        private var rtPerfEnabledFrameSerial: UInt64 = 0
        private var rtPerfLastSampleSerial: UInt64 = 0
        private var rtPerfLastSampleWallTime: CFTimeInterval = CACurrentMediaTime()
        private let rtPerfLogIntervalFrames: UInt64 = 60

        @MainActor
        private func makeRTPerfFrame(device: MTLDevice) -> RTPerfFrame? {
            guard Q3_RTPerfHUD() != 0, Q3_RTMix() > 0 else { return nil }
            rtPerfEnabledFrameSerial &+= 1
            let serial = rtPerfEnabledFrameSerial
            let now = CACurrentMediaTime()
            if rtPerfLastSampleSerial == 0 {
                rtPerfLastSampleSerial = serial
                rtPerfLastSampleWallTime = now
            }
            guard serial % rtPerfLogIntervalFrames == 0 else { return nil }
            let framesSince = max(1, serial &- rtPerfLastSampleSerial)
            let fpsEstimate = Double(framesSince) / max(now - rtPerfLastSampleWallTime, 0.0001)
            rtPerfLastSampleSerial = serial
            rtPerfLastSampleWallTime = now

            guard #available(iOS 14.0, macOS 11.0, *) else { return nil }
            guard device.supportsCounterSampling(.atStageBoundary) else {
                if !rtPerfReadyLogPrinted {
                    rtPerfReadyLogPrinted = true
                    let msg = "[RT-PERF] instrumentation ready mode=cmdbuf-split unavailable=no-stage-boundary-counters"
                    print(msg)
                    pbrLog(msg)
                }
                return nil
            }
            if rtPerfTimestampCounterSet == nil {
                rtPerfTimestampCounterSet = device.counterSets?.first {
                    $0.name == MTLCommonCounterSet.timestamp.rawValue
                }
            }
            guard let counterSet = rtPerfTimestampCounterSet else {
                if !rtPerfReadyLogPrinted {
                    rtPerfReadyLogPrinted = true
                    let msg = "[RT-PERF] instrumentation ready mode=cmdbuf-split unavailable=no-timestamp-counter-set"
                    print(msg)
                    pbrLog(msg)
                }
                return nil
            }
            if rtPerfMarkerBuffer == nil {
                rtPerfMarkerBuffer = device.makeBuffer(length: 4, options: .storageModePrivate)
                rtPerfMarkerBuffer?.label = "Q3.RT.perf.marker"
            }
            let desc = MTLCounterSampleBufferDescriptor()
            desc.counterSet = counterSet
            desc.storageMode = .shared
            desc.sampleCount = RTPerfSample.allCases.count
            desc.label = "Q3.RT.perf.timestamps"
            guard let sampleBuffer = try? device.makeCounterSampleBuffer(descriptor: desc) else {
                if !rtPerfReadyLogPrinted {
                    rtPerfReadyLogPrinted = true
                    let msg = "[RT-PERF] instrumentation ready mode=cmdbuf-split unavailable=sample-buffer-create-failed"
                    print(msg)
                    pbrLog(msg)
                }
                return nil
            }
            if !rtPerfReadyLogPrinted {
                rtPerfReadyLogPrinted = true
                let msg = "[RT-PERF] instrumentation ready mode=counters"
                print(msg)
                pbrLog(msg)
            }
            return RTPerfFrame(sampleBuffer: sampleBuffer, frameId: serial, fpsEstimate: fpsEstimate)
        }

        private func attachRTPerfSamples(to descriptor: MTLRenderPassDescriptor,
                                         frame: RTPerfFrame?,
                                         start: RTPerfSample,
                                         end: RTPerfSample) {
            guard let frame else { return }
            guard #available(iOS 14.0, macOS 11.0, *) else { return }
            guard let attachment = descriptor.sampleBufferAttachments[0] else { return }
            attachment.sampleBuffer = frame.sampleBuffer
            attachment.startOfVertexSampleIndex = start.rawValue
            attachment.endOfVertexSampleIndex = MTLCounterDontSample
            attachment.startOfFragmentSampleIndex = MTLCounterDontSample
            attachment.endOfFragmentSampleIndex = end.rawValue
        }

        @MainActor
        func makeRTPerfComputeEncoder(commandBuffer: MTLCommandBuffer,
                                              frame: RTPerfFrame?,
                                              start: RTPerfSample,
                                              end: RTPerfSample,
                                              label: String) -> MTLComputeCommandEncoder? {
            guard let frame else {
                let enc = commandBuffer.makeComputeCommandEncoder()
                enc?.label = label
                return enc
            }
            guard #available(iOS 14.0, macOS 11.0, *) else {
                let enc = commandBuffer.makeComputeCommandEncoder()
                enc?.label = label
                return enc
            }
            let pass = MTLComputePassDescriptor()
            guard let attachment = pass.sampleBufferAttachments[0] else { return nil }
            attachment.sampleBuffer = frame.sampleBuffer
            attachment.startOfEncoderSampleIndex = start.rawValue
            attachment.endOfEncoderSampleIndex = end.rawValue
            let enc = commandBuffer.makeComputeCommandEncoder(descriptor: pass)
            enc?.label = label
            return enc
        }

        @MainActor
        func encodeRTPerfPoint(commandBuffer: MTLCommandBuffer,
                                       frame: RTPerfFrame?,
                                       sample: RTPerfSample) {
            guard let frame else { return }
            guard #available(iOS 14.0, macOS 11.0, *) else { return }
            guard let markerBuffer = rtPerfMarkerBuffer else { return }
            let pass = MTLBlitPassDescriptor()
            guard let attachment = pass.sampleBufferAttachments[0] else { return }
            attachment.sampleBuffer = frame.sampleBuffer
            attachment.startOfEncoderSampleIndex = MTLCounterDontSample
            attachment.endOfEncoderSampleIndex = sample.rawValue
            guard let enc = commandBuffer.makeBlitCommandEncoder(descriptor: pass) else { return }
            enc.label = "Q3.RT.perf.\(sample)"
            enc.fill(buffer: markerBuffer, range: 0..<4, value: 0)
            enc.endEncoding()
        }

        private func attachRTPerfCompletion(commandBuffer: MTLCommandBuffer,
                                            frame: RTPerfFrame?) {
            guard let frame else { return }
            let sampleCount = RTPerfSample.allCases.count
            commandBuffer.addCompletedHandler { cb in
                guard let data = try? frame.sampleBuffer.resolveCounterRange(0..<sampleCount) else {
                    print("[RT-PERF] resolve failed frame=\(frame.frameId)")
                    return
                }
                let stamps: [UInt64] = data.withUnsafeBytes { raw in
                    let ptr = raw.bindMemory(to: MTLCounterResultTimestamp.self)
                    return (0..<min(sampleCount, ptr.count)).map { ptr[$0].timestamp }
                }
                guard stamps.count == sampleCount else {
                    print("[RT-PERF] resolve short frame=\(frame.frameId) count=\(stamps.count)")
                    return
                }
                func deltaMs(_ start: RTPerfSample, _ end: RTPerfSample) -> Double {
                    let s = stamps[start.rawValue]
                    let e = stamps[end.rawValue]
                    if s == MTLCounterErrorValue || e == MTLCounterErrorValue || e <= s { return 0.0 }
                    return Double(e - s) / 1_000_000.0
                }
                let gpuTotal = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
                var total = deltaMs(.rasterStart, .postEnd)
                if total <= 0.0 || (gpuTotal > 0.0 && total > gpuTotal * 1.5) {
                    total = gpuTotal
                }
                func sane(_ value: Double, maxFraction: Double = 1.05) -> Double {
                    guard value > 0.0 else { return 0.0 }
                    guard total > 0.0 else { return value }
                    return value <= total * maxFraction ? value : 0.0
                }
                let trace = sane(deltaMs(.traceStart, .traceEnd), maxFraction: 1.10)
                let entityASBuild = sane(deltaMs(.entityASBuildStart, .entityASBuildEnd), maxFraction: 0.60)
                var denoise = sane(deltaMs(.denoiseStart, .denoiseEnd), maxFraction: 0.60)
                let blend = sane(deltaMs(.blendStart, .blendEnd), maxFraction: 0.35)
                var raster = sane(deltaMs(.rasterStart, .rasterEnd), maxFraction: 0.90)
                let entity = sane(deltaMs(.entityStart, .entityEnd), maxFraction: 0.45)
                let ui = sane(deltaMs(.uiStart, .uiEnd), maxFraction: 0.45)
                let post = sane(deltaMs(.postStart, .postEnd), maxFraction: 0.35)
                if total > 0.0 {
                    let withoutRaster = trace + entityASBuild + denoise + blend + entity + ui + post
                    if raster > 0.0, withoutRaster + raster > total * 1.10 {
                        raster = max(0.0, total - withoutRaster)
                    }
                    if denoise > 0.0, trace + entityASBuild + denoise + blend + raster + entity + ui + post > total * 1.10 {
                        denoise = 0.0
                    }
                }
                // Keep unclamped samples available for cross-queue diagnosis. A
                // displayed zero in the HUD can be a rejected sample, not zero work.
                if ProcessInfo.processInfo.environment["Q3_PERF_RAW_TIMESTAMPS"] == "1" {
                    print(String(format: "[RT-PERF-RAW] frame=%llu raster=%.3fms trace=%.3fms denoise=%.3fms blend=%.3fms gpuCommand=%.3fms thermal=%ld lowPower=%d",
                                 frame.frameId, deltaMs(.rasterStart, .rasterEnd),
                                 deltaMs(.traceStart, .traceEnd), deltaMs(.denoiseStart, .denoiseEnd),
                                 deltaMs(.blendStart, .blendEnd), gpuTotal,
                                 ProcessInfo.processInfo.thermalState.rawValue,
                                 ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
                }
                let fps = frame.fpsEstimate > 0.0 ? frame.fpsEstimate : (total > 0.0 ? 1000.0 / total : 0.0)
                print(String(format: "[RT-PERF] trace=%.1fms entityAS=%.1fms denoise=%.1fms blend=%.1fms raster=%.1fms entity=%.1fms post=%.1fms ui=%.1fms total=%.1fms fps=%.0f cpuUpload=%.2fms cpuASEncode=%.2fms cpuMaterials=%.2fms entityASBuilt=%d entityASRefit=%d entityASSkipped=%d entityASSuspended=%d entityASGatePass=%u entityASSuspends=%llu entityASResumes=%llu frame=%llu",
                             trace, entityASBuild, denoise, blend, raster, entity, post, ui, total, fps,
                             frame.cpuEntityUploadMs, frame.cpuEntityASEncodeMs, frame.cpuEntityMaterialMs,
                             frame.entityASBuilt ? 1 : 0, frame.entityASRefit ? 1 : 0,
                             frame.entityASSkipped ? 1 : 0,
                             frame.entityASDemandSuspended ? 1 : 0,
                             frame.entityASDemandGatePass,
                             frame.entityASDemandSuspendCount,
                             frame.entityASDemandResumeCount,
                             frame.frameId))
            }
        }

        /// Loads baseq3/pbr/lights/<map>.json (baked by
        /// scripts/rt_lights_from_usda.py from the RTX Remix per-map light
        /// authoring) into a GPU buffer. Distant lights are sorted to slot 0
        /// so the kernel can always-sample the sun. Cached per map; an empty
        /// 1-entry buffer is returned for maps with no light file so the
        /// kernel's buffer(6) slot is always valid.
        func ensureRTLightBuffer(device: MTLDevice) -> (buffer: MTLBuffer?, count: Int) {
            let raw = Q3MetalRenderer_GetWorldMapName().flatMap { String(cString: $0) } ?? ""
            let base = (raw as NSString).lastPathComponent
            let map = (base as NSString).deletingPathExtension
            if map != rtLightMapName || rtLightBuffer == nil {
                rtLightMapName = map
                rtLightCount = 0
                var authored: [RTLightGPU] = []
                if !map.isEmpty,
                   let res = Bundle.main.resourcePath,
                   let data = FileManager.default.contents(atPath: res + "/baseq3/pbr/lights/\(map).json"),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let arr = obj["lights"] as? [[String: Any]] {
                    for l in arr {
                        func f3(_ k: String) -> SIMD3<Float> {
                            guard let v = l[k] as? [Any], v.count == 3 else { return SIMD3(0, 0, 0) }
                            return SIMD3(Float((v[0] as? NSNumber)?.doubleValue ?? 0),
                                         Float((v[1] as? NSNumber)?.doubleValue ?? 0),
                                         Float((v[2] as? NSNumber)?.doubleValue ?? 0))
                        }
                        let type = Float((l["type"] as? NSNumber)?.doubleValue ?? 1)
                        let intensity = Float((l["intensity"] as? NSNumber)?.doubleValue ?? 0)
                        let radius = Float((l["radius"] as? NSNumber)?.doubleValue ?? 0)
                        guard intensity > 0 else { continue }
                        let p = f3("pos"), c = f3("color"), d = f3("dir")
                        authored.append(RTLightGPU(
                            posRadius: SIMD4(p.x, p.y, p.z, radius),
                            colorIntensity: SIMD4(c.x, c.y, c.z, intensity),
                            dirType: SIMD4(d.x, d.y, d.z, type)))
                    }
                    // Sun first (kernel contract).
                    authored.sort { $0.dirType.w < $1.dirType.w }
                }
                rtLightsCPU = authored
                var prioritized = authored
                if !authored.isEmpty {
                    let hasSun = authored[0].dirType.w < 0.5
                    let start = hasSun ? 1 : 0
                    let locals = authored.dropFirst(start).sorted {
                        $0.colorIntensity.w > $1.colorIntensity.w
                    }
                    prioritized = hasSun ? [authored[0]] + locals : locals
                }
                rtLightsPrioritizedCPU = prioritized
                rtLightBuffer = nil
                rtLightBufferCapacity = 0
                let sun = authored.first?.dirType.w == 0 ? 1 : 0
                pbrLog("[RT] light set map='\(map)' lights=\(authored.count) sun=\(sun)")
                print("[RT] light set map='\(map)' lights=\(authored.count) sun=\(sun)")
            }

            let authoredSource: [RTLightGPU] = Q3_RTLights() != 0
                ? (rtLightsPrioritizedCPU.isEmpty ? rtLightsCPU : rtLightsPrioritizedCPU) : []
            let authoredCount = rtLightsCPU.count
            let maxTransient = 32
            let maxTotal = 128
            let engineRaw = Int(Q3MetalRenderer_GetFrameSnapshot()?.pointee.lightCount ?? 0)
            let transientBudget = min(engineRaw, maxTransient, maxTotal)
            let authoredBudget = max(0, maxTotal - transientBudget)
            var lights: [RTLightGPU]
            if authoredSource.count <= authoredBudget {
                lights = authoredSource
            } else {
                lights = Array(authoredSource.prefix(authoredBudget))
            }
            let authoredUsed = lights.count
            var transientCopied = 0
            var dropped = 0
            if engineRaw > 0, let src = Q3MetalRenderer_GetLights() {
                transientCopied = min(engineRaw, maxTransient, max(0, maxTotal - lights.count))
                dropped = max(0, engineRaw - transientCopied)
                let dyn = UnsafeBufferPointer(start: src, count: transientCopied)
                for l in dyn {
                    // Q3 passes intensity as both radius and brightness
                    // scale. Preserve radius and map brightness into RT's
                    // local-light intensity domain.
                    let radius = max(Float(l.radius), 1.0)
                    let intensity: Float = 1.0
                    // Types 2/3 belong to authored disk/rectangle lights.
                    lights.append(RTLightGPU(
                        posRadius: SIMD4(Float(l.origin.0), Float(l.origin.1), Float(l.origin.2), radius),
                        colorIntensity: SIMD4(Float(l.color.0), Float(l.color.1), Float(l.color.2), intensity),
                        dirType: SIMD4(0, 0, -1, 4)))
                }
            }
            rtLightCount = lights.count
            let count = max(lights.count, 1)
            let length = count * MemoryLayout<RTLightGPU>.stride
            // Per-frame light positions/colors must not overwrite a buffer
            // still sampled by an older in-flight frame.
            rtLightBuffer = device.makeBuffer(length: length, options: .storageModeShared)
            rtLightBufferCapacity = count
            rtLightBuffer?.label = "Q3.RT.lights.\(map)"
            if let buf = rtLightBuffer {
                let ptr = buf.contents().bindMemory(to: RTLightGPU.self, capacity: count)
                ptr[0] = RTLightGPU(posRadius: .zero, colorIntensity: .zero,
                                    dirType: SIMD4(0, 0, -1, 1))
                for (i, l) in lights.enumerated() { ptr[i] = l }
            }
            let diag = "\(authoredUsed):\(engineRaw):\(transientCopied):\(dropped)"
            if diag != rtDlightDiagLast {
                rtDlightDiagLast = diag
                let frame = Q3MetalRenderer_GetFrameSnapshot()?.pointee.frameNumber ?? 0
                let msg = "[Q3-DLIGHT] frame=\(frame) lightCount=\(lights.count) authored=\(authoredCount) engine=\(engineRaw) baked=\(authoredUsed) transient=\(transientCopied) dropped=\(dropped)"
                print(msg)
                pbrLog(msg)
            }
            return (rtLightBuffer, rtLightCount)
        }

        func currentRTMapName() -> String {
            let raw = Q3MetalRenderer_GetWorldMapName().flatMap { String(cString: $0) } ?? ""
            let base = (raw as NSString).lastPathComponent
            return (base as NSString).deletingPathExtension
        }

        @MainActor
        func applyRTEmissiveLightCache(_ cache: RTEmissiveLightCache,
                                               device: MTLDevice) {
            rtEmissiveLightsCPU = cache.lights
            rtEmissiveLightCount = cache.lights.count
            rtEmissiveLightCandidateCount = cache.candidateCount
            rtEmissiveLightDroppedCount = cache.droppedCount
            _ = ensureRTEmissiveLightBuffer(device: device, mapName: cache.mapName)
        }

        /// Uploads the Stage24 emissive-triangle area-light list. The kernel
        /// always receives a valid buffer(9); count 0 means the NEE block is off.
        @MainActor
        func ensureRTEmissiveLightBuffer(device: MTLDevice,
                                                 mapName: String? = nil) -> (buffer: MTLBuffer?, count: Int) {
            let count = max(rtEmissiveLightCount, 1)
            let length = count * MemoryLayout<RTEmissiveLightGPU>.stride
            if rtEmissiveLightBuffer == nil || rtEmissiveLightBufferCapacity < count {
                rtEmissiveLightBuffer = device.makeBuffer(length: max(1, length),
                                                          options: .storageModeShared)
                rtEmissiveLightBufferCapacity = count
                rtEmissiveLightBuffer?.label = "Q3.RT.emissiveNEE"
            }
            if let buf = rtEmissiveLightBuffer {
                let ptr = buf.contents().bindMemory(to: RTEmissiveLightGPU.self,
                                                     capacity: count)
                ptr[0] = RTEmissiveLightGPU(p0Area: .zero,
                                            edge1Weight: .zero,
                                            edge2Primitive: .zero,
                                            colorIntensity: .zero)
                for (i, l) in rtEmissiveLightsCPU.enumerated() where i < count {
                    ptr[i] = l
                }
            }
            let map = mapName ?? currentRTMapName()
            let sig = "\(map):\(rtEmissiveLightCount):\(rtEmissiveLightCandidateCount):\(rtEmissiveLightDroppedCount)"
            if sig != rtEmissiveNEELogSignature {
                rtEmissiveNEELogSignature = sig
                let dropped = rtEmissiveLightDroppedCount
                let suffix = dropped > 0 ? " dropped=\(dropped)" : ""
                let msg = "[RT] emissive-NEE lights=\(rtEmissiveLightCount)/candidates=\(rtEmissiveLightCandidateCount) map=\(map)\(suffix)"
                print(msg)
                pbrLog(msg)
            }
            return (rtEmissiveLightBuffer, rtEmissiveLightCount)
        }

        @MainActor
        func entityASDemandEnabled() -> Bool {
            Q3_RTEntityReflections() != 0 &&
            Q3_RTEntities() == 0 &&
            Q3_RTEntityShadows() == 0 &&
            Q3_RTEntityReflASSuspendThreshold() > 0 &&
            Q3_RTEntityReflASSuspendFrames() > 0
        }

        @MainActor
        private func refreshEntityASDemandEligibility() {
            if !entityASDemandEnabled() {
                entityASDemandSuspended = false
                entityASDemandLowFrames = 0
                entityASDemandLastGatePass = 0
                entityASDemandLastCandidates = 0
            }
        }

        @MainActor
        private func drainEntityASDemandReadback() {
            if let sample = entityASDemandReadback.take() {
                observeEntityASDemandCounters(gatePass: sample.gatePass,
                                              candidates: sample.candidates,
                                              frameId: sample.frameId)
            }
        }

        @MainActor
        func entityASDemandMaintenanceSuspended() -> Bool {
            drainEntityASDemandReadback()
            refreshEntityASDemandEligibility()
            return entityASDemandSuspended
        }

        @MainActor
        func annotateEntityASDemandPerf(_ frame: RTPerfFrame?) {
            guard let frame else { return }
            frame.entityASDemandSuspended = entityASDemandSuspended
            frame.entityASDemandGatePass = entityASDemandLastGatePass
            frame.entityASDemandSuspendCount = entityASDemandSuspendCount
            frame.entityASDemandResumeCount = entityASDemandResumeCount
        }

        @MainActor
        private func observeEntityASDemandCounters(gatePass: UInt32,
                                                   candidates: UInt32,
                                                   frameId: UInt64) {
            entityASDemandLastGatePass = gatePass
            entityASDemandLastCandidates = candidates
            entityASDemandLastFrameId = frameId
            guard entityASDemandEnabled() else {
                refreshEntityASDemandEligibility()
                return
            }

            let suspendThreshold = max(1, Q3_RTEntityReflASSuspendThreshold())
            let resumeThreshold = max(suspendThreshold + 1, Q3_RTEntityReflASResumeThreshold())
            let suspendFrames = max(1, Q3_RTEntityReflASSuspendFrames())
            let gatePassInt = Int(gatePass)

            if entityASDemandSuspended {
                if gatePassInt >= resumeThreshold {
                    entityASDemandSuspended = false
                    entityASDemandLowFrames = 0
                    entityASDemandResumeCount &+= 1
                    let msg = "[RT-AS-DEMAND] resume gatePass=\(gatePass) candidates=\(candidates) threshold=\(resumeThreshold) suspends=\(entityASDemandSuspendCount) resumes=\(entityASDemandResumeCount) frame=\(frameId)"
                    print(msg)
                    pbrLog(msg)
                }
            } else {
                if gatePassInt < suspendThreshold {
                    entityASDemandLowFrames += 1
                    if entityASDemandLowFrames >= suspendFrames {
                        entityASDemandSuspended = true
                        entityASDemandLowFrames = 0
                        entityASDemandSuspendCount &+= 1
                        rtEntityPrimitiveMaterialBuffer = nil
                        let msg = "[RT-AS-DEMAND] suspend gatePass=\(gatePass) candidates=\(candidates) threshold=\(suspendThreshold) frames=\(suspendFrames) suspends=\(entityASDemandSuspendCount) resumes=\(entityASDemandResumeCount) frame=\(frameId)"
                        print(msg)
                        pbrLog(msg)
                    }
                } else {
                    entityASDemandLowFrames = 0
                }
            }

            entityASDemandLogSerial &+= 1
            if Q3_RTPerfHUD() > 0 && (entityASDemandLogSerial == 1 || entityASDemandLogSerial % 120 == 0) {
                let msg = "[RT-AS-DEMAND] state suspended=\(entityASDemandSuspended ? 1 : 0) gatePass=\(gatePass) candidates=\(candidates) lowFrames=\(entityASDemandLowFrames) enter=\(suspendThreshold) exit=\(resumeThreshold) suspends=\(entityASDemandSuspendCount) resumes=\(entityASDemandResumeCount) frame=\(frameId)"
                print(msg)
                pbrLog(msg)
            }
        }

        @MainActor
        func attachEntityASDemandCounterCompletion(commandBuffer: MTLCommandBuffer,
                                                           counterBuffer: MTLBuffer,
                                                           frame: RTPerfFrame?) {
            guard entityASDemandEnabled() else { return }
            entityASDemandFrameSerial &+= 1
            let frameId = frame?.frameId ?? entityASDemandFrameSerial
            let readback = entityASDemandReadback
            commandBuffer.addCompletedHandler { [counterBuffer, readback] _ in
                let ptr = counterBuffer.contents().bindMemory(to: UInt32.self, capacity: 18)
                let candidates = ptr[5]
                let gatePass = ptr[6]
                readback.store(gatePass: gatePass, candidates: candidates, frameId: frameId)
            }
        }

        // Optional same-binary A/B override; normal play follows perf HUD level 2.
        private let rtSunShadowCountersOverride: Bool? =
            ProcessInfo.processInfo.environment["Q3_RT_SUN_COUNTERS"].map { $0 == "1" }

        var rtSunShadowCountersEnabled: Bool {
            rtSunShadowCountersOverride ?? (Q3_RTPerfHUD() > 1)
        }

        func nextRTShadowCounterBuffer(device: MTLDevice) -> MTLBuffer? {
            let counterCount = 18
            let length = counterCount * MemoryLayout<UInt32>.stride
            while rtShadowCounterBuffers.count < 3 {
                guard let buf = device.makeBuffer(length: length, options: .storageModeShared) else {
                    return nil
                }
                buf.label = "Q3.RT.perFrameCounters.\(rtShadowCounterBuffers.count)"
                memset(buf.contents(), 0, length)
                rtShadowCounterBuffers.append(buf)
            }
            let buf = rtShadowCounterBuffers[rtShadowCounterCursor]
            let ptr = buf.contents().bindMemory(to: UInt32.self, capacity: counterCount)
            let candidates = ptr[0]
            let occluded = ptr[1]
            let unoccluded = ptr[2]
            let sunPixels = ptr[3]
            if rtSunShadowCountersEnabled && (candidates != 0 || occluded != 0 || unoccluded != 0 || sunPixels != 0) {
                let sig = "\(rtLightMapName):\(sunPixels):\(candidates):\(occluded):\(unoccluded)"
                if sig != rtLastShadowCounterLog {
                    rtLastShadowCounterLog = sig
                    let msg = "[RT] sun shadow rays map='\(rtLightMapName)' sunPixels=\(sunPixels) candidates=\(candidates) occluded=\(occluded) unoccluded=\(unoccluded)"
                    print(msg)
                    pbrLog(msg)
                }
            }
            if Q3_RTPerfHUD() > 1 {
                let reflRays = ptr[4]
                let entityCandidateRays = ptr[5]
                let entityGatePassRays = ptr[6]
                let entityGateSkipRays = ptr[7]
                let entityASQueries = ptr[8]
                let entityASRawHits = ptr[9]
                let entityASOpaqueHits = ptr[10]
                let entityASAdditiveHits = ptr[11]
                let roughBin0 = ptr[12]
                let roughBin1 = ptr[13]
                let roughBin2 = ptr[14]
                let roughBin3 = ptr[15]
                let roughBinMetal = ptr[16]
                let worldReflectionHits = ptr[17]
                if reflRays != 0 || entityCandidateRays != 0 || entityASQueries != 0 {
                    rtEntityReflectionCounterLogSerial &+= 1
                    if rtEntityReflectionCounterLogSerial == 1 || rtEntityReflectionCounterLogSerial % 60 == 0 {
                        let gateRoughMax = Q3_RTEntityReflRoughnessMax()
                        let msg = String(format: "[RT-PERF] entityRefl rays=%u entityCandidates=%u gatePass=%u gateSkip=%u entityASQueries=%u entityASHits=%u opaqueHits=%u additiveHits=%u worldHits=%u roughBins=<.10:%u,<.20:%u,<.30:%u,<.45:%u,metal:%u roughMax=%.2f",
                                         reflRays,
                                         entityCandidateRays,
                                         entityGatePassRays,
                                         entityGateSkipRays,
                                         entityASQueries,
                                         entityASRawHits,
                                         entityASOpaqueHits,
                                         entityASAdditiveHits,
                                         worldReflectionHits,
                                         roughBin0,
                                         roughBin1,
                                         roughBin2,
                                         roughBin3,
                                         roughBinMetal,
                                         gateRoughMax)
                        if msg != rtLastEntityReflectionCounterLog {
                            rtLastEntityReflectionCounterLog = msg
                            print(msg)
                            pbrLog(msg)
                        }
                    }
                }
            }
            rtShadowCounterCursor = (rtShadowCounterCursor + 1) % rtShadowCounterBuffers.count
            return buf
        }

        private func populateEntitySun(_ uniforms: inout EntityUniforms) {
            guard rtLightCount > 0,
                  let sun = rtLightsCPU.first,
                  sun.dirType.w == 0 else { return }
            uniforms.sunDir = SIMD3<Float>(sun.dirType.x, sun.dirType.y, sun.dirType.z)
            uniforms.sunIntensity = sun.colorIntensity.w
            uniforms.sunColor = SIMD4<Float>(sun.colorIntensity.x,
                                             sun.colorIntensity.y,
                                             sun.colorIntensity.z,
                                             1.0)
        }
        var rtLastMaterialRefreshTime: Float = 0
        var rtLastMaterialSignature: UInt64 = 0
        var rtPortalMaterialExclusionActive = false
        struct RTMaterialSignatureCacheKey: Equatable {
            var worldGeneration: UInt32
            var drawCount: UInt32
            var pbrEmitMaxBits: UInt64
            var rtEmitBits: UInt64
            var rtEmitMaxEVBits: UInt64
            var pbrBakedLightmaps: UInt32
            var mirrorExclusion: Bool
            var pbrMaterialsEnabled: Bool
            var parallaxScaleBits: UInt64
            var displacementFactorBits: UInt64
            var normalMapsEnabled: Bool
            var animatedMaterialGeneration: UInt32
        }
        var rtMaterialSignatureCacheKey: RTMaterialSignatureCacheKey?
        var rtMaterialSignatureCacheValue: UInt64 = 0
        var rtLastEnvCubeLabel: String?
        var rtHistoryValid = false
        var rtJitterFrame: UInt32 = 0
        var rtMetricsFrame: UInt64 = 0
        var rtLastMetricsLogTime: CFTimeInterval = 0
        var rtDenoiseBackendLogPrinted = false
        var rtDenoiseFallbackLogPrinted = false
        var rtDenoiseCatalystDisabledLogPrinted = false
        var rtLastCameraPos: SIMD3<Float>?
        var rtLastCameraForward: SIMD3<Float>?
        var rtPrevViewProjection: simd_float4x4?
        var rtPrevViewProjectionWorldGeneration: UInt32?
        var rtGBufferReadyLogPrinted = false
        var rtGBufferPrevCurrentLogPrinted = false
        var loggedPBROnlyWorldMisses: Set<UInt32> = []
        var loggedWorldOwnerMaterialRoutes: Set<UInt64> = []
        var loggedPBROnlyEntityMisses: Set<UInt32> = []
        /// RING-DIAG: dedup per (handle, pass) so the center2trn overlay diag
        /// fires once per surface stage, not every frame. Keyed by
        /// `(UInt64(handle) << 8) | UInt64(pass)`.
        private var loggedRingDiagKeys: Set<UInt64> = []
        /// Per-handle cache for `Q3MetalRenderer_GetPBRMaterial(...).albedo != nil`.
        /// Avoids re-doing the O(N) `q3_pbr_lookup_by_name` walk inside
        /// `Q3MetalRenderer_GetPBRMaterial` for composite entity per-stage
        /// handles where the material is unset at the metalTexture_t level —
        /// the entity FX-stage sidecar promotion gate at the draw site needs
        /// this signal per-draw, and the uncached path was ~25 µs/draw which
        /// blew encodeMs from 1.7 ms → 13 ms (8 fps) on q3dm1.
        /// `true`  = handle's material has a non-nil albedo string,
        /// `false` = lookup miss or albedo NULL — cached so we don't re-walk.
        private var entityHasAuthoredAlbedoCache: [UInt32: Bool] = [:]

        private struct PostprocessUniforms {
            var intensity: Float
            var gamma: Float
            var tonemap: Float
            var autoExposure: Float
            var exposureMin: Float
            var exposureMax: Float
            var exposureKey: Float
            var exposureHighlightLimit: Float
            var deltaTime: Float
            var taaSharpen: Float
        }

        struct RTBlendUniforms {
            var mixAmount: Float
            var bloomIntensity: Float
            var bloomThreshold: Float
            var bloomRadius: Float
        }

        @MainActor
        private func ensurePostprocessPipeline(device: MTLDevice) -> MTLComputePipelineState? {
            if let postprocessPipelineState { return postprocessPipelineState }
            let src = """
            #include <metal_stdlib>
            using namespace metal;

            struct PPUniforms {
                float intensity;
                float gamma;
                float tonemap;
                float autoExposure;
                float exposureMin;
                float exposureMax;
                float exposureKey;
                float exposureHighlightLimit;
                float deltaTime;
                float taaSharpen;
            };

            inline float q3_active_exposure(constant PPUniforms &u,
                                            device const float *exposureBuffer) {
                if (u.autoExposure > 0.5 && exposureBuffer != nullptr) {
                    return clamp(exposureBuffer[0], u.exposureMin, u.exposureMax);
                }
                return u.intensity;
            }

            kernel void q3_exposure_reduce(texture2d<float, access::sample> source [[texture(0)]],
                                           device float *exposureBuffer [[buffer(0)]],
                                           constant PPUniforms &u [[buffer(1)]],
                                           uint tid [[thread_index_in_threadgroup]]) {
                constexpr sampler s(filter::linear, address::clamp_to_edge);
                threadgroup float partial[256];
                threadgroup float partialMax[256];
                threadgroup atomic_uint highlightHist[16];
                const uint grid = 64u;
                const uint total = grid * grid;
                const float2 regionOrigin = float2(0.175, 0.175);
                const float2 regionScale = float2(0.65, 0.65);
                const bool highlightGuard = u.exposureHighlightLimit > 0.0;
                const float highlightBinMax = 2.0;
                const float highlightBinWidth = highlightBinMax / 16.0;
                if (highlightGuard && tid < 16u) {
                    atomic_store_explicit(&highlightHist[tid], 0u, memory_order_relaxed);
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);
                float sum = 0.0;
                float localMax = 0.0;
                for (uint i = tid; i < total; i += 256u) {
                    uint sx = i & 63u;
                    uint sy = i >> 6u;
                    float2 uv = (float2(sx, sy) + 0.5) / float(grid);
                    float2 centralUV = regionOrigin + uv * regionScale;
                    float3 rgb = max(source.sample(s, centralUV).rgb, float3(0.0));
                    float lum = dot(rgb, float3(0.2126, 0.7152, 0.0722));
                    sum += log(max(lum, 1.0e-4));
                    if (highlightGuard) {
                        float3 fullRgb = max(source.sample(s, uv).rgb, float3(0.0));
                        float fullLum = dot(fullRgb, float3(0.2126, 0.7152, 0.0722));
                        localMax = max(localMax, fullLum);
                        uint bin = uint(clamp(floor((fullLum / highlightBinMax) * 16.0), 0.0, 15.0));
                        atomic_fetch_add_explicit(&highlightHist[bin], 1u, memory_order_relaxed);
                    }
                }
                partial[tid] = sum;
                partialMax[tid] = localMax;
                threadgroup_barrier(mem_flags::mem_threadgroup);
                for (uint stride = 128u; stride > 0u; stride >>= 1u) {
                    if (tid < stride) {
                        partial[tid] += partial[tid + stride];
                        partialMax[tid] = max(partialMax[tid], partialMax[tid + stride]);
                    }
                    threadgroup_barrier(mem_flags::mem_threadgroup);
                }
                if (tid == 0u) {
                    float avgLum = exp(partial[0] / float(total));
                    float lo = min(u.exposureMin, u.exposureMax);
                    float hi = max(u.exposureMin, u.exposureMax);
                    float target = clamp(u.exposureKey / max(avgLum, 1.0e-4), lo, hi);
                    if (highlightGuard) {
                        const uint threshold = (total * 95u + 99u) / 100u;
                        uint cumulative = 0u;
                        uint percentileBin = 15u;
                        for (uint b = 0u; b < 16u; ++b) {
                            cumulative += atomic_load_explicit(&highlightHist[b], memory_order_relaxed);
                            if (cumulative >= threshold) {
                                percentileBin = b;
                                break;
                            }
                        }
                        float highlightLum = max((float(percentileBin) + 0.5) * highlightBinWidth,
                                                 partialMax[0]);
                        float highlightExposure = u.exposureHighlightLimit / max(highlightLum, 1.0e-4);
                        target = clamp(min(target, highlightExposure), lo, hi);
                    }
                    float prev = exposureBuffer[0];
                    bool cold = (!isfinite(prev)) || prev <= 0.0;
                    if (cold) {
                        prev = clamp(u.intensity, lo, hi);
                    }
                    float tau = 0.70;
                    float alpha = cold ? 1.0 : clamp(1.0 - exp(-max(u.deltaTime, 0.0) / tau), 0.0, 1.0);
                    exposureBuffer[0] = mix(prev, target, alpha);
                }
            }

            kernel void q3_postprocess(texture2d<float, access::read> source [[texture(0)]],
                                       texture2d<float, access::write> target [[texture(1)]],
                                       constant PPUniforms &u [[buffer(0)]],
                                       device const float *exposureBuffer [[buffer(1)]],
                                       uint2 tid [[thread_position_in_grid]]) {
                uint w = target.get_width();
                uint h = target.get_height();
                if (tid.x >= w || tid.y >= h) return;
                float4 c = source.read(tid);
                /* Stage82: sharpen the already-upscaled image on the output
                 * pixel grid. The previous implementation lived inside
                 * q3_spatial_upscale and stepped by one SOURCE texel, so a
                 * medium-quality tap spanned two drawable pixels and was
                 * immediately mixed with the scaler's linear reconstruction.
                 * Keeping this here makes the order explicit:
                 * upscale -> output-resolution sharpen -> tone map. */
                float sharpen = saturate(u.taaSharpen);
                if (sharpen > 0.001) {
                    uint2 maxTid = uint2(max(w, 1u) - 1u, max(h, 1u) - 1u);
                    uint2 pL = uint2(tid.x > 0u ? tid.x - 1u : 0u, tid.y);
                    uint2 pR = uint2(min(tid.x + 1u, maxTid.x), tid.y);
                    uint2 pU = uint2(tid.x, tid.y > 0u ? tid.y - 1u : 0u);
                    uint2 pD = uint2(tid.x, min(tid.y + 1u, maxTid.y));
                    float3 c0 = c.rgb;
                    float3 cL = source.read(pL).rgb;
                    float3 cR = source.read(pR).rgb;
                    float3 cU = source.read(pU).rgb;
                    float3 cD = source.read(pD).rgb;
                    float3 boxMin = min(c0, min(min(cL, cR), min(cU, cD)));
                    float3 boxMax = max(c0, max(max(cL, cR), max(cU, cD)));
                    float3 blur = (cL + cR + cU + cD) * 0.25;
                    c.rgb = clamp(c0 + (c0 - blur) * sharpen, boxMin, boxMax);
                }
                // Pre-exposure first so the ACES curve has HDR-ish values to
                // roll off. With the old hard `saturate(c.rgb * intensity)`,
                // any intensity > 1 clipped lit walls to flat white; the ACES
                // filmic curve instead lifts mid-tones and rolls highlights
                // smoothly back into [0,1], so exposure can be raised toward
                // the RTX reference brightness without blowout. (T3 exposure
                // parity — the postprocess input is the composited drawable,
                // which is still LDR-ish, so this reshapes tone rather than
                // recovering truly-clipped emissive; the HDR backbuffer is the
                // separate T2 follow-up for true highlight recovery.)
                float exposure = q3_active_exposure(u, exposureBuffer);
                float3 rgb = max(c.rgb * exposure, float3(0.0));
                if (u.tonemap > 0.5) {
                    // ACES filmic fit (Narkowicz) — same curve as the RT blendRT path.
                    rgb = (rgb * (2.51 * rgb + 0.03)) /
                          (rgb * (2.43 * rgb + 0.59) + 0.14);
                }
                rgb = pow(saturate(rgb), float3(u.gamma));
                target.write(float4(rgb, c.a), tid);
            }

            kernel void q3_spatial_upscale(texture2d<float, access::sample> source [[texture(0)]],
                                           texture2d<float, access::write> output [[texture(1)]],
                                           constant PPUniforms &u [[buffer(0)]],
                                           device const float *exposureBuffer [[buffer(1)]],
                                           uint2 tid [[thread_position_in_grid]]) {
                uint w = output.get_width();
                uint h = output.get_height();
                if (tid.x >= w || tid.y >= h) return;
                constexpr sampler s(filter::linear, address::clamp_to_edge);
                float2 uv = (float2(tid) + 0.5) / float2(max(w, 1u), max(h, 1u));
                float4 c = source.sample(s, uv);
                /* Keep the upscale linear. encodeSpatialUpscale updates the
                 * shared exposure meter, then q3_postprocess applies exposure,
                 * ACES and gamma exactly once at drawable resolution. Merely
                 * setting u.tonemap=0 here is not sufficient: the old else
                 * branch multiplied exposure a second time and saturated the
                 * intermediate before the final post pass. */
                output.write(c, tid);
            }
            """
            do {
                let lib = try device.makeLibrary(source: src, options: nil)
                guard let fn = lib.makeFunction(name: "q3_postprocess") else {
                    print("[MTL_POSTPROC] makeFunction failed")
                    return nil
                }
                let pso = try makeComputePipelineState(device: device, function: fn)
                postprocessPipelineState = pso
                if let upFn = lib.makeFunction(name: "q3_spatial_upscale") {
                    spatialUpscalePipelineState = try? makeComputePipelineState(device: device, function: upFn)
                }
                if let exposureFn = lib.makeFunction(name: "q3_exposure_reduce") {
                    exposureReducePipelineState = try? makeComputePipelineState(device: device, function: exposureFn)
                }
                if !postprocessLogPrintedOnce {
                    print("[MTL_POSTPROC] q3_postprocess pipeline ready")
                    postprocessLogPrintedOnce = true
                }
                flushPSOBinaryArchive()
                return pso
            } catch {
                print("[MTL_POSTPROC] compile failed: \(error)")
                return nil
            }
        }

        @MainActor
        private func makePostprocessUniforms() -> PostprocessUniforms {
            let now = CACurrentMediaTime()
            let rawDelta = postprocessLastWallTime.map { now - $0 } ?? (1.0 / 60.0)
            postprocessLastWallTime = now
            let delta = Float(min(max(rawDelta, 1.0 / 240.0), 0.25))
            let fixedIntensity = Q3_PostprocessIntensity()
            let exposureMin = Q3_ExposureMin()
            let exposureMax = max(exposureMin, Q3_ExposureMax())
            return PostprocessUniforms(intensity: fixedIntensity,
                                       gamma: Q3_PostprocessGamma(),
                                       tonemap: Float(Q3_PostprocessTonemap()),
                                       autoExposure: Float(Q3_PostprocessAutoExposure()),
                                       exposureMin: exposureMin,
                                       exposureMax: exposureMax,
                                       exposureKey: 0.18,
                                       exposureHighlightLimit: Q3_ExposureHighlightLimit(),
                                       deltaTime: delta,
                                       taaSharpen: 0.0)
        }

        @MainActor
        private func ensureExposureBuffer(device: MTLDevice, initialExposure: Float) -> MTLBuffer? {
            if let exposureBuffer { return exposureBuffer }
            guard let buffer = device.makeBuffer(length: MemoryLayout<Float>.stride,
                                                 options: .storageModeShared) else {
                return nil
            }
            buffer.label = "Q3.exposure.adapted"
            buffer.contents().bindMemory(to: Float.self, capacity: 1).pointee = initialExposure
            exposureBuffer = buffer
            return buffer
        }

        @MainActor
        private func encodeExposureReduction(commandBuffer: MTLCommandBuffer,
                                             sourceTexture: MTLTexture,
                                             uniforms: inout PostprocessUniforms,
                                             exposureBuffer: MTLBuffer) {
            guard uniforms.autoExposure > 0.5,
                  let pso = exposureReducePipelineState,
                  let enc = commandBuffer.makeComputeCommandEncoder() else {
                return
            }
            enc.label = "Q3.exposure.reduce"
            enc.setComputePipelineState(pso)
            enc.setTexture(sourceTexture, index: 0)
            enc.setBuffer(exposureBuffer, offset: 0, index: 0)
            enc.setBytes(&uniforms, length: MemoryLayout<PostprocessUniforms>.size, index: 1)
            enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            enc.endEncoding()
            if !exposureLogPrintedOnce {
                exposureLogPrintedOnce = true
                let msg = String(format: "[Q3-EXPOSURE] auto ready mode=reduce key=%.3f clamp=[%.2f,%.2f] highlightLimit=%.3f sample=64x64 central=65%% highlight=fullframe-p95+max tau=0.70 perf=single-threadgroup expected<0.5ms",
                                 uniforms.exposureKey, uniforms.exposureMin, uniforms.exposureMax, uniforms.exposureHighlightLimit)
                print(msg)
                pbrLog(msg)
            }
        }

        @MainActor
        private func encodePostprocess(commandBuffer: MTLCommandBuffer,
                                       sourceTexture: MTLTexture,
                                       outputTexture: MTLTexture,
                                       measureExposure: Bool = true,
                                       applyPostUpscaleSharpen: Bool = false,
                                       colorAlreadyProcessed: Bool = false) {
            if sourceTexture === outputTexture && Q3_PostprocessEnabled() == 0 { return }
            guard let device = commandBuffer.device as MTLDevice?,
                  let pso = ensurePostprocessPipeline(device: device) else {
                return
            }
            var u = makePostprocessUniforms()
            if colorAlreadyProcessed {
                // MetalFX Spatial consumes the already tone-mapped image.
                // This final format conversion must not apply exposure twice.
                u.intensity = 1
                u.gamma = 1
                u.tonemap = 0
                u.autoExposure = 0
                u.taaSharpen = 0
            }
            if applyPostUpscaleSharpen,
               Q3_RTMix() > 0.001,
               Q3_RTTAA() > 0.5 {
                u.taaSharpen = Q3_RTTAASharpen()
                if !postUpscaleSharpenLogPrintedOnce {
                    postUpscaleSharpenLogPrintedOnce = true
                    print("[Q3-SHARPEN] placement=post-upscale output=\(outputTexture.width)x\(outputTexture.height) strength=\(u.taaSharpen)")
                }
            }
            let exposureBuffer = ensureExposureBuffer(device: device, initialExposure: u.intensity)
            if measureExposure, let exposureBuffer {
                encodeExposureReduction(commandBuffer: commandBuffer,
                                        sourceTexture: sourceTexture,
                                        uniforms: &u,
                                        exposureBuffer: exposureBuffer)
            }
            guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
            enc.label = "Q3.postprocess"
            enc.setComputePipelineState(pso)
            enc.setTexture(sourceTexture, index: 0)
            enc.setTexture(outputTexture, index: 1)
            if let exposureBuffer {
                enc.setBuffer(exposureBuffer, offset: 0, index: 1)
            } else {
                var fallbackExposure = u.intensity
                enc.setBytes(&fallbackExposure, length: MemoryLayout<Float>.stride, index: 1)
            }
            enc.setBytes(&u, length: MemoryLayout<PostprocessUniforms>.size, index: 0)
            let w = outputTexture.width
            let h = outputTexture.height
            let threadsPerThreadgroup = MTLSize(width: 8, height: 8, depth: 1)
            let threadgroups = MTLSize(width: (w + 7) / 8,
                                       height: (h + 7) / 8,
                                       depth: 1)
            enc.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerThreadgroup)
            enc.endEncoding()
            let exposureLogFrame = postprocessEncodeCount + 1
            if u.autoExposure > 0.5,
               let exposureBuffer,
               (exposureLogFrame == 1 || exposureLogFrame % 120 == 0) {
                let minExposure = u.exposureMin
                let maxExposure = u.exposureMax
                commandBuffer.addCompletedHandler { _ in
                    let value = exposureBuffer.contents().bindMemory(to: Float.self, capacity: 1).pointee
                    print(String(format: "[Q3-EXPOSURE] frame=%d adapted=%.3f clamp=[%.2f,%.2f]",
                                 exposureLogFrame, value, minExposure, maxExposure))
                }
            }
            postprocessEncodeCount += 1
            if postprocessEncodeCount == 1 || postprocessEncodeCount % 120 == 0 {
                print("[MTL_POSTPROC] encode #\(postprocessEncodeCount) intensity=\(u.intensity) auto=\(u.autoExposure) gamma=\(u.gamma) tonemap=\(u.tonemap) size=\(w)x\(h)")
            }
        }

        @MainActor
        private func logEntityPostOrderIfNeeded(commandBuffer: MTLCommandBuffer,
                                                targetTexture: MTLTexture,
                                                renderW: Int,
                                                renderH: Int) {
            if !entityPostOrderLoggedOnce {
                entityPostOrderLoggedOnce = true
                let msg = "[Q3-ENTITY-POST] order=world-post-then-entities target=\(targetTexture.width)x\(targetTexture.height) viewport=\(renderW)x\(renderH) meter=world-pre-entity entityExposureApplied=0"
                pbrLog(msg)
            }
            guard entityPostExposureLogCount < 3,
                  let exposureBuffer else { return }
            entityPostExposureLogCount += 1
            let sampleIndex = entityPostExposureLogCount
            commandBuffer.addCompletedHandler { _ in
                let value = exposureBuffer.contents().bindMemory(to: Float.self, capacity: 1).pointee
                print(String(format: "[Q3-ENTITY-POST] exposureSample=%d factor=%.3f entityExposureApplied=0",
                             sampleIndex, value))
            }
        }

        @MainActor
        private func ensureSpatialUpscalePipeline(device: MTLDevice) -> MTLComputePipelineState? {
            if let spatialUpscalePipelineState { return spatialUpscalePipelineState }
            _ = ensurePostprocessPipeline(device: device)
            return spatialUpscalePipelineState
        }

        @MainActor
        private func encodeUpscaleAndPostprocess(commandBuffer: MTLCommandBuffer,
                                                 source: MTLTexture,
                                                 resolved: MTLTexture,
                                                 output: MTLTexture) {
            #if canImport(MetalFX)
            if spatialUpscaleBackend == "metalfx" {
                let device = commandBuffer.device
                let key = [source.width, source.height, resolved.width, resolved.height,
                           Int(resolved.pixelFormat.rawValue)]
                if metalFXSpatialKey != key {
                    metalFXSpatialKey = key
                    spatialScaler = nil
                    spatialToneMappedTexture = nil
                    if MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                        let desc = MTLFXSpatialScalerDescriptor()
                        desc.inputWidth = source.width
                        desc.inputHeight = source.height
                        desc.outputWidth = resolved.width
                        desc.outputHeight = resolved.height
                        // Existing postprocess writes display-referred values.
                        // UNORM stores those values verbatim; do not add an
                        // sRGB encode/decode to the existing color pipeline.
                        desc.colorTextureFormat = .bgra8Unorm
                        desc.outputTextureFormat = resolved.pixelFormat
                        desc.colorProcessingMode = .perceptual
                        if let scaler = desc.makeSpatialScaler(device: device),
                           resolved.usage.isSuperset(of: scaler.outputTextureUsage) {
                            let textureDesc = MTLTextureDescriptor.texture2DDescriptor(
                                pixelFormat: desc.colorTextureFormat, width: source.width,
                                height: source.height, mipmapped: false)
                            textureDesc.usage = scaler.colorTextureUsage.union([.shaderRead, .shaderWrite])
                            textureDesc.storageMode = .private
                            if let prepared = device.makeTexture(descriptor: textureDesc) {
                                prepared.label = "Q3.upscale.tonemapped"
                                spatialToneMappedTexture = prepared
                                spatialScaler = scaler
                            }
                        }
                    }
                    print("[Q3-SPATIAL] backend=\(spatialScaler == nil ? "bilinear-fallback" : "metalfx") input=\(source.width)x\(source.height) output=\(resolved.width)x\(resolved.height) mode=perceptual postprocess=before-upscale")
                }
                if let scaler = spatialScaler, let prepared = spatialToneMappedTexture {
                    encodePostprocess(commandBuffer: commandBuffer, sourceTexture: source,
                                      outputTexture: prepared)
                    scaler.colorTexture = prepared
                    scaler.inputContentWidth = source.width
                    scaler.inputContentHeight = source.height
                    scaler.outputTexture = resolved
                    scaler.encode(commandBuffer: commandBuffer)
                    encodePostprocess(commandBuffer: commandBuffer, sourceTexture: resolved,
                                      outputTexture: output, measureExposure: false,
                                      colorAlreadyProcessed: true)
                    return
                }
            }
            #endif
            encodeSpatialUpscale(commandBuffer: commandBuffer, source: source, output: resolved)
            encodePostprocess(commandBuffer: commandBuffer, sourceTexture: resolved,
                              outputTexture: output, measureExposure: false,
                              applyPostUpscaleSharpen: true)
        }

        @MainActor
        private func encodeSpatialUpscale(commandBuffer: MTLCommandBuffer,
                                          source: MTLTexture,
                                          output: MTLTexture) {
            guard let device = commandBuffer.device as MTLDevice?,
                  let pso = ensureSpatialUpscalePipeline(device: device) else { return }
            var u = makePostprocessUniforms()
            let exposureBuffer = ensureExposureBuffer(device: device, initialExposure: u.intensity)
            if let exposureBuffer {
                encodeExposureReduction(commandBuffer: commandBuffer,
                                        sourceTexture: source,
                                        uniforms: &u,
                                        exposureBuffer: exposureBuffer)
            }
            guard let enc = commandBuffer.makeComputeCommandEncoder() else { return }
            enc.label = "Q3.spatialUpscale"
            enc.setComputePipelineState(pso)
            enc.setTexture(source, index: 0)
            enc.setTexture(output, index: 1)
            if let exposureBuffer {
                enc.setBuffer(exposureBuffer, offset: 0, index: 1)
            } else {
                var fallbackExposure = u.intensity
                enc.setBytes(&fallbackExposure, length: MemoryLayout<Float>.stride, index: 1)
            }
            enc.setBytes(&u, length: MemoryLayout<PostprocessUniforms>.size, index: 0)
            let tg = MTLSize(width: 8, height: 8, depth: 1)
            let groups = MTLSize(width: (output.width + 7) / 8,
                                 height: (output.height + 7) / 8,
                                 depth: 1)
            enc.dispatchThreadgroups(groups, threadsPerThreadgroup: tg)
            enc.endEncoding()
        }



        private func ensuredDepthStencilState(_ preferred: MTLDepthStencilState?, device: MTLDevice?) -> MTLDepthStencilState? {
            if let preferred { return preferred }
            if let fallbackDepthStencilState { return fallbackDepthStencilState }
            guard let device else { return nil }
            let desc = MTLDepthStencilDescriptor()
            // STEP 8: .lessEqual (not .always) so downstream stages that
            // land on this fallback path still honor depth ordering. The
            // previous .always forced every stage drawn through the
            // fallback to overwrite existing depth, producing flicker on
            // stacked geometry.
            desc.depthCompareFunction = .lessEqual
            desc.isDepthWriteEnabled = false
            fallbackDepthStencilState = device.makeDepthStencilState(descriptor: desc)
            return fallbackDepthStencilState
        }

        private func ensureSceneDepthTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
            let w = max(width, 1)
            let h = max(height, 1)
            sceneDepthCacheTick &+= 1
            let tick = sceneDepthCacheTick
            if let slot = sceneDepthCache.firstIndex(where: { $0.width == w && $0.height == h }) {
                sceneDepthCache[slot].lastUsed = tick
                return sceneDepthCache[slot].texture
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                width: w,
                                                                height: h,
                                                                mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = "Q3.scene.depth.shaderRead"
            while sceneDepthCache.count >= Self.sceneDepthCacheSlotCount,
                  let lru = sceneDepthCache.indices.min(by: { sceneDepthCache[$0].lastUsed < sceneDepthCache[$1].lastUsed }) {
                sceneDepthCache.remove(at: lru)
            }
            sceneDepthCache.append(SceneDepthCacheEntry(width: w,
                                                        height: h,
                                                        texture: tex,
                                                        lastUsed: tick))
            return tex
        }

        private func ensurePortalRenderTargets(device: MTLDevice,
                                               pixelFormat: MTLPixelFormat,
                                               width: Int,
                                               height: Int) -> (color: MTLTexture, depth: MTLTexture)? {
            let w = max(1, width)
            let h = max(1, height)
            if let portalColorTexture,
               let portalDepthTexture,
               portalTextureSize.width == w,
               portalTextureSize.height == h {
                return (portalColorTexture, portalDepthTexture)
            }

            let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                                     width: w,
                                                                     height: h,
                                                                     mipmapped: false)
            colorDesc.usage = [.renderTarget, .shaderRead]
            colorDesc.storageMode = .private
            guard let color = device.makeTexture(descriptor: colorDesc) else { return nil }
            color.label = "Q3.portal.color"

            let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                     width: w,
                                                                     height: h,
                                                                     mipmapped: false)
            depthDesc.usage = [.renderTarget]
            depthDesc.storageMode = .private
            guard let depth = device.makeTexture(descriptor: depthDesc) else { return nil }
            depth.label = "Q3.portal.depth"

            portalColorTexture = color
            portalDepthTexture = depth
            portalTextureSize = MTLSize(width: w, height: h, depth: 1)
            return (color, depth)
        }

        private func currentPortalSurface() -> PortalSurface? {
            guard Q3_PortalRender() != 0 else { return nil }
            var surface = [Float](repeating: 0, count: 12)
            var camera = [Float](repeating: 0, count: 12)
            var firstIndex: UInt32 = 0
            let kind = Q3MetalRenderer_GetPortalView(&surface, &camera, &firstIndex)
            guard kind != 0 else { return nil }
            func vector(_ values: [Float], _ offset: Int) -> SIMD3<Float> {
                SIMD3(values[offset], values[offset + 1], values[offset + 2])
            }
            return PortalSurface(origin: vector(surface, 0), axis0: vector(surface, 3),
                                 axis1: vector(surface, 6), axis2: vector(surface, 9),
                                 destinationOrigin: vector(camera, 0),
                                 destinationAxes: [vector(camera, 3), vector(camera, 6), vector(camera, 9)],
                                 firstIndex: firstIndex, isMirror: kind == 1)
        }

        private func portalCamera(sceneView: Q3MetalSceneView,
                                  portal: PortalSurface) -> PortalCamera? {
            guard simd_length_squared(portal.axis0) > 1e-6 else { return nil }
            // Stock R_MirrorPoint/Vector maps from surface space into the
            // destination camera basis. Mirrors are the reflected special case.
            func transform(_ v: SIMD3<Float>) -> SIMD3<Float> {
                portal.destinationAxes[0] * simd_dot(v, portal.axis0) +
                portal.destinationAxes[1] * simd_dot(v, portal.axis1) +
                portal.destinationAxes[2] * simd_dot(v, portal.axis2)
            }
            let origin = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
            let forward = SIMD3<Float>(sceneView.viewAxis.0, sceneView.viewAxis.1, sceneView.viewAxis.2)
            let left = SIMD3<Float>(sceneView.viewAxis.3, sceneView.viewAxis.4, sceneView.viewAxis.5)
            let up = SIMD3<Float>(sceneView.viewAxis.6, sceneView.viewAxis.7, sceneView.viewAxis.8)
            let normal = -portal.destinationAxes[0]
            return PortalCamera(fovX: sceneView.fovX, fovY: sceneView.fovY,
                                origin: portal.destinationOrigin + transform(origin - portal.origin),
                                axis0: transform(forward), axis1: transform(left), axis2: transform(up),
                                clipPlane: SIMD4(normal.x, normal.y, normal.z,
                                                 simd_dot(normal, portal.destinationOrigin)),
                                isMirror: portal.isMirror)
        }

        private func hasVisiblePortalDraw(snapshot: Q3MetalFrameSnapshot) -> Bool {
            guard snapshot.worldCommandCount > 0,
                  let worldDrawsPointer = Q3MetalRenderer_GetWorldDrawCommands() else {
                return false
            }
            let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
            let draws = UnsafeBufferPointer(start: worldDrawsPointer,
                                            count: Int(snapshot.worldCommandCount))
            return draws.contains { draw in
                draw.indexCount > 0 && (draw.flags & portalBit) != 0
            }
        }

        private func populateWorldSun(_ uniforms: inout WorldUniforms, device: MTLDevice?) {
            guard let device else { return }
            _ = ensureRTLightBuffer(device: device)
            if rtLightCount > 0,
               let sun = rtLightsCPU.first,
               sun.dirType.w == 0 {
                uniforms.sunDir = SIMD3<Float>(sun.dirType.x, sun.dirType.y, sun.dirType.z)
                uniforms.sunIntensity = sun.colorIntensity.w
                uniforms.sunColor = SIMD4<Float>(sun.colorIntensity.x,
                                                  sun.colorIntensity.y,
                                                  sun.colorIntensity.z,
                                                  1.0)
            }
        }

        private func makeWorldUniforms(camera: PortalCamera,
                                       device: MTLDevice?) -> WorldUniforms {
            var uniforms = WorldUniforms(
                viewProjection: makeWorldViewProjection(origin: camera.origin,
                                                        axis0: camera.axis0,
                                                        axis1: camera.axis1,
                                                        axis2: camera.axis2,
                                                        fovX: camera.fovX,
                                                        fovY: camera.fovY,
                                                        clipPlane: camera.clipPlane),
                cameraPos: camera.origin,
                cameraRight: -camera.axis1,
                cameraUp: camera.axis2)
            populateWorldSun(&uniforms, device: device)
            return uniforms
        }

        private func makeWorldUniforms(sceneView: Q3MetalSceneView,
                                       viewProjection: simd_float4x4,
                                       device: MTLDevice?) -> WorldUniforms {
            let cameraPos = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
            let camRight = SIMD3<Float>(
                -sceneView.viewAxis.3,
                -sceneView.viewAxis.4,
                -sceneView.viewAxis.5)
            let camUp = SIMD3<Float>(
                sceneView.viewAxis.6,
                sceneView.viewAxis.7,
                sceneView.viewAxis.8)
            var uniforms = WorldUniforms(viewProjection: viewProjection,
                                         cameraPos: cameraPos,
                                         cameraRight: camRight,
                                         cameraUp: camUp)
            populateWorldSun(&uniforms, device: device)
            return uniforms
        }

        private func makeWorldDrawUniforms(draw: Q3MetalWorldDrawCmd,
                                           stage: Q3MetalWorldStage,
                                           timeSeconds: Float,
                                           combinedLightmapBit: UInt32,
                                           forcePortalSample: Bool,
                                           renderSize: SIMD2<Float>) -> WorldDrawUniforms {
            let chain = worldTcModChain(for: stage, drawFlags: draw.flags)
            let blendMode = Self.worldBlendClass(for: stage)
            let (tv0, tv1) = Self.tcGenVectors(stage)
            var uniforms = WorldDrawUniforms(
                tcGen: stage.useLightmap != 0 ? Float(4) : Float(stage.tcGen),
                tcModCount: chain.count,
                rgbGen: Float(stage.rgbGen),
                alphaGen: Float(stage.alphaGen),
                blendMode: Float(blendMode),
                timeSeconds: timeSeconds,
                rgbWaveFunc: stage.rgbWaveFunc,
                alphaWaveFunc: stage.alphaWaveFunc,
                tcModType: chain.types,
                tcModParams0: chain.p0,
                tcModParams1: chain.p1,
                tcModParams2: chain.p2,
                tcModParams3: chain.p3,
                rgbWaveParams: SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp, stage.rgbWavePhase, stage.rgbWaveFreq),
                alphaWaveParams: SIMD4(stage.alphaWaveBase, stage.alphaWaveAmp, stage.alphaWavePhase, stage.alphaWaveFreq),
                rgbConstColor: SIMD4(stage.rgbConstColor.0,
                                     stage.rgbConstColor.1,
                                     stage.rgbConstColor.2,
                                     stage.alphaConst),
                entityColor: SIMD4(1, 1, 1, 1),
                fogColorDistance: SIMD4<Float>(0, 0, 0, 0),
                fogParams: SIMD4<Float>(0, 0, 0, 0),
                fogSurface: SIMD4<Float>(0, 0, 0, 0),
                tcGenVec0: tv0,
                tcGenVec1: tv1,
                deformWaveFunc: stage.deformWaveFunc,
                deformWaveDiv: stage.deformWaveDiv != 0 ? stage.deformWaveDiv : 1.0,
                deformWaveBase: stage.deformWaveBase,
                deformWaveAmp: stage.deformWaveAmp,
                deformWavePhase: stage.deformWavePhase,
                deformWaveFreq: stage.deformWaveFreq,
                deformMoveFunc: stage.deformMoveFunc,
                deformMoveVector: SIMD3(stage.deformMoveVector.0,
                                        stage.deformMoveVector.1,
                                        stage.deformMoveVector.2),
                deformMoveBase: stage.deformMoveBase,
                deformMoveAmp: stage.deformMoveAmp,
                deformMovePhase: stage.deformMovePhase,
                deformMoveFreq: stage.deformMoveFreq,
                deformBulgeWidth: stage.deformBulgeWidth,
                deformBulgeHeight: stage.deformBulgeHeight,
                deformBulgeSpeed: stage.deformBulgeSpeed,
                autospriteMode: stage.autospriteMode,
                debugMode: forcePortalSample ? 0 : Float(Q3_WorldDebugMode()),
                forceWhiteVertColor: forcePortalSample ? 1.0 : 0.0,
                alphaTestThreshold: forcePortalSample ? 0.0 : Self.alphaTestThreshold(for: stage.alphaFunc),
                fogOnly: 0,
                stageUsesLightmap: stage.useLightmap != 0 ? 1.0 : 0.0,
                drawHasLightmapStage: Self.worldDrawHasLightmapStage(draw) ? 1.0 : 0.0,
                pbrRoughness: stage.pbrRoughness,
                pbrMetallic: stage.pbrMetallic,
                _pad0: (draw.flags & combinedLightmapBit) != 0 ? 1.0 : 0.0
            )
            if forcePortalSample {
                uniforms.parallaxParams = SIMD4<Float>(0, renderSize.x, renderSize.y, 0)
            }
            return uniforms
        }

        @MainActor
        private func encodePortalWorldPass(commandBuffer: MTLCommandBuffer,
                                           device: MTLDevice,
                                           snapshot: Q3MetalFrameSnapshot,
                                           camera: PortalCamera,
                                           colorTexture: MTLTexture,
                                           depthTexture: MTLTexture,
                                           worldVertexBuffer: MTLBuffer,
                                           worldIndexBuffer: MTLBuffer,
                                           frameSlot: Int,
                                           sunShadowTexture: MTLTexture?,
                                           sunShadowMatrix: simd_float4x4) -> Bool {
            guard let worldPipelineState,
                  let worldDrawsPointer = Q3MetalRenderer_GetWorldAllDrawCommands() else {
                return false
            }
            let drawCount = Int(Q3MetalRenderer_GetWorldAllDrawCommandCount())
            guard drawCount > 0 else { return false }

            let passDescriptor = MTLRenderPassDescriptor()
            passDescriptor.colorAttachments[0].texture = colorTexture
            passDescriptor.colorAttachments[0].loadAction = .clear
            passDescriptor.colorAttachments[0].storeAction = .store
            passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: Double(snapshot.clearColor.0),
                                                                           green: Double(snapshot.clearColor.1),
                                                                           blue: Double(snapshot.clearColor.2),
                                                                           alpha: Double(snapshot.clearColor.3))
            passDescriptor.depthAttachment.texture = depthTexture
            passDescriptor.depthAttachment.loadAction = .clear
            passDescriptor.depthAttachment.storeAction = .store
            passDescriptor.depthAttachment.clearDepth = 1.0

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
                return false
            }
            encoder.label = "Q3.portal.world"
            encoder.setViewport(MTLViewport(originX: 0,
                                            originY: 0,
                                            width: Double(colorTexture.width),
                                            height: Double(colorTexture.height),
                                            znear: 0.0,
                                            zfar: 1.0))
            encoder.setScissorRect(MTLScissorRect(x: 0,
                                                   y: 0,
                                                   width: colorTexture.width,
                                                   height: colorTexture.height))

            var worldUniforms = makeWorldUniforms(camera: camera, device: device)
            if let shadowTexture = sunShadowTexture, worldUniforms.sunColor.w > 0.5 {
                worldUniforms.sunShadowMatrix = sunShadowMatrix
                worldUniforms.sunShadowParams = SIMD4<Float>(0.0025,
                                                             0.32,
                                                             1.0 / Float(max(shadowTexture.width, 1)),
                                                             1.0)
            }
            encoder.setRenderPipelineState(worldPipelineState)
            encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: device))
            encoder.setFrontFacing(.clockwise)
            encoder.setCullMode(.back)
            encoder.setVertexBuffer(worldVertexBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
            encoder.setFragmentSamplerState(worldSamplerState, index: 0)
            var lastWorldSamplerWasClamp: Bool? = false
            encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
            encoder.setFragmentTexture(sunShadowTexture, index: 8)
            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 9)
            Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: device, index: 2, extra: currentBakedDlights())

            let skyFlagBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_SKY)
            let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
            let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
            let envCaptureSkipMask = fogOnlyBit | UInt32(1 << 6)
            let combinedLightmapBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_COMBINED_LIGHTMAP)
            let timeSeconds = snapshot.shaderTime
            let worldDraws = UnsafeBufferPointer(start: worldDrawsPointer, count: drawCount)
            var entriesByPass = Array(repeating: [WorldPassEntry](), count: 5)
            for drawIndex in 0..<worldDraws.count {
                let draw = worldDraws[drawIndex]
                guard draw.indexCount > 0 else { continue }
                if (draw.flags & (skyFlagBit | fogOnlyBit | portalBit)) != 0 { continue }
                let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                guard stageCount > 0 else { continue }
                for stageIndex in 0..<stageCount {
                    let stage = Self.worldStage(draw, stageIndex)
                    let pass = Self.worldRenderPass(for: stage)
                    if pass < entriesByPass.count {
                        entriesByPass[pass].append(WorldPassEntry(drawIndex: drawIndex, stageIndex: stageIndex))
                    }
                }
            }

            var encoded = 0
            let pbrOff = SIMD4<Float>(0, 0, 0, 0)
            let passOrder = [0, 2, 3, 4, 1]
            for pass in passOrder {
                for entry in entriesByPass[pass] {
                    let draw = worldDraws[entry.drawIndex]
                    let stage = Self.worldStage(draw, entry.stageIndex)
                    guard let baseTexture = texture(for: stage.textureHandle, device: device),
                          let lightmapTexture = texture(for: draw.lightmapTextureHandle, device: device) else {
                        continue
                    }

                    let blendedDepthState = (stage.useLightmap == 0 && stage.depthWrite != 0)
                        ? depthStencilState
                        : additiveDepthStencilState
                    if pass == 4, let worldAdditiveFullPipelineState {
                        encoder.setRenderPipelineState(worldAdditiveFullPipelineState)
                        encoder.setDepthStencilState(ensuredDepthStencilState(additiveDepthStencilState, device: device))
                    } else if pass == 3, let worldAdditivePipelineState {
                        encoder.setRenderPipelineState(worldAdditivePipelineState)
                        encoder.setDepthStencilState(ensuredDepthStencilState(additiveDepthStencilState, device: device))
                    } else if pass == 2, let worldAlphaPipelineState {
                        encoder.setRenderPipelineState(worldAlphaPipelineState)
                        encoder.setDepthStencilState(ensuredDepthStencilState(blendedDepthState, device: device))
                    } else if pass == 1, let worldFilterPipelineState {
                        encoder.setRenderPipelineState(worldFilterPipelineState)
                        encoder.setDepthStencilState(ensuredDepthStencilState(blendedDepthState, device: device))
                    } else {
                        encoder.setRenderPipelineState(worldPipelineState)
                        encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: device))
                    }
                    encoder.setCullMode(camera.isMirror ? Self.mirroredCullMode(for: stage.cullMode) : Self.metalCullMode(for: stage.cullMode))
                    setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                               lastWasClamp: &lastWorldSamplerWasClamp)
                    encoder.setFragmentTexture(baseTexture, index: 0)
                    encoder.setFragmentTexture(lightmapTexture, index: 1)
                    encoder.setFragmentTexture(pbrFlatNormalDefault(), index: 2)
                    encoder.setFragmentTexture(ensurePBREnvCube(), index: 3)
                    encoder.setFragmentTexture(pbrRoughnessDefault(), index: 4)
                    encoder.setFragmentTexture(pbrMetallicDefault(), index: 5)
                    encoder.setFragmentTexture(pbrEmissiveDefault(), index: 6)
                    encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)

                    var drawUniforms = makeWorldDrawUniforms(draw: draw,
                                                              stage: stage,
                                                              timeSeconds: timeSeconds,
                                                              combinedLightmapBit: combinedLightmapBit,
                                                              forcePortalSample: false,
                                                              renderSize: SIMD2<Float>(0, 0))
                    bindClassicMaskedAdditive(draw, stage: stage, device: device,
                                              encoder: encoder, uniforms: &drawUniforms)
                    encoder.setFragmentBytes(&drawUniforms,
                                             length: MemoryLayout<WorldDrawUniforms>.stride,
                                             index: 0)
                    encoder.setVertexBytes(&drawUniforms,
                                           length: MemoryLayout<WorldDrawUniforms>.stride,
                                           index: 2)
                    var pbrWorldParams = pbrOff
                    encoder.setFragmentBytes(&pbrWorldParams, length: 16, index: 3)
                    encoder.drawIndexedPrimitives(type: .triangle,
                                                  indexCount: Int(draw.indexCount),
                                                  indexType: .uint32,
                                                  indexBuffer: worldIndexBuffer,
                                                  indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
                    encoded += 1
                }
            }
            if snapshot.entityCommandCount > 0 {
                var portalEntityFirst = 0
                var portalEntityCount = Int(snapshot.entityCommandCount)
                if snapshot.sceneCount > 0, let scenesPtr = Q3MetalRenderer_GetSceneSnapshots() {
                    let mainScene = UnsafeBufferPointer(start: scenesPtr, count: 1)[0]
                    portalEntityFirst = Int(mainScene.entityCommandFirst)
                    portalEntityCount = Int(mainScene.entityCommandCount)
                }
                let entityViewProjection = makeWorldViewProjection(origin: camera.origin,
                                                                   axis0: camera.axis0,
                                                                   axis1: camera.axis1,
                                                                   axis2: camera.axis2,
                                                                   fovX: camera.fovX,
                                                                   fovY: camera.fovY,
                                                                   clipPlane: camera.clipPlane)
                encodeEntityDrawRange(encoder: encoder,
                                      device: device,
                                      snapshot: snapshot,
                                      frameSlot: frameSlot,
                                      entityDrawFirst: portalEntityFirst,
                                      entityDrawCount: portalEntityCount,
                                      viewProjection: entityViewProjection,
                                      cameraPos: camera.origin,
                                      cameraForward: camera.axis0,
                                      renderW: colorTexture.width,
                                      renderH: colorTexture.height,
                                      skipThirdPerson: false,
                                      allowDepthHack: false)
            }

            encoder.endEncoding()
            return encoded > 0
        }

        private func encodePortalSurfaceOverlay(encoder: MTLRenderCommandEncoder,
                                                device: MTLDevice,
                                                snapshot: Q3MetalFrameSnapshot,
                                                sceneView: Q3MetalSceneView,
                                                portalTexture: MTLTexture,
                                                portalSurface: PortalSurface,
                                                worldVertexBuffer: MTLBuffer,
                                                worldIndexBuffer: MTLBuffer,
                                                renderW: Int,
                                                renderH: Int,
                                                sunShadowTexture: MTLTexture?,
                                                sunShadowMatrix: simd_float4x4) -> Int {
            guard let worldPipelineState,
                  snapshot.worldCommandCount > 0,
                  let worldDrawsPointer = Q3MetalRenderer_GetWorldDrawCommands() else {
                return 0
            }

            let viewProjection = makeWorldViewProjection(sceneView)
            var worldUniforms = makeWorldUniforms(sceneView: sceneView,
                                                  viewProjection: viewProjection,
                                                  device: device)
            if let shadowTexture = sunShadowTexture, worldUniforms.sunColor.w > 0.5 {
                worldUniforms.sunShadowMatrix = sunShadowMatrix
                worldUniforms.sunShadowParams = SIMD4<Float>(0.0025,
                                                             0.32,
                                                             1.0 / Float(max(shadowTexture.width, 1)),
                                                             1.0)
            }
            encoder.setRenderPipelineState(worldPipelineState)
            encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: device))
            encoder.setFrontFacing(.clockwise)
            encoder.setVertexBuffer(worldVertexBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
            encoder.setFragmentSamplerState(worldSamplerState, index: 0)
            var lastWorldSamplerWasClamp: Bool? = false
            encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
            encoder.setFragmentTexture(portalTexture, index: 9)
            encoder.setFragmentTexture(sunShadowTexture, index: 8)
            Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: device, index: 2, extra: currentBakedDlights())

            let worldDraws = UnsafeBufferPointer(start: worldDrawsPointer, count: Int(snapshot.worldCommandCount))
            let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
            let combinedLightmapBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_COMBINED_LIGHTMAP)
            let timeSeconds = snapshot.shaderTime
            var encoded = 0
            var cameraImageDrawn = false
            for draw in worldDraws {
                guard draw.indexCount > 0,
                      (draw.flags & portalBit) != 0, draw.firstIndex == portalSurface.firstIndex else {
                    continue
                }
                let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                guard stageCount > 0 else { continue }
                let preferredStageIndex = (0..<stageCount).first { idx in
                    let s = Self.worldStage(draw, idx)
                    return s.useLightmap == 0
                } ?? 0
                let stage = Self.worldStage(draw, preferredStageIndex)
                guard let baseTexture = texture(for: stage.textureHandle, device: device),
                      let lightmapTexture = texture(for: draw.lightmapTextureHandle, device: device) else {
                    continue
                }
                if !cameraImageDrawn {
                    encoder.setRenderPipelineState(worldPipelineState)
                    encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: device))
                    encoder.setCullMode(Self.metalCullMode(for: stage.cullMode))
                    setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                               lastWasClamp: &lastWorldSamplerWasClamp)
                    encoder.setFragmentTexture(baseTexture, index: 0)
                    encoder.setFragmentTexture(lightmapTexture, index: 1)
                    encoder.setFragmentTexture(pbrFlatNormalDefault(), index: 2)
                    encoder.setFragmentTexture(ensurePBREnvCube(), index: 3)
                    encoder.setFragmentTexture(pbrRoughnessDefault(), index: 4)
                    encoder.setFragmentTexture(pbrMetallicDefault(), index: 5)
                    encoder.setFragmentTexture(pbrEmissiveDefault(), index: 6)
                    encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)
                    encoder.setFragmentTexture(portalTexture, index: 9)
                    var pbrWorldParams = SIMD4<Float>(0, 0, 0, 0)
                    encoder.setFragmentBytes(&pbrWorldParams, length: 16, index: 3)
                    var drawUniforms = makeWorldDrawUniforms(draw: draw,
                                                              stage: stage,
                                                              timeSeconds: timeSeconds,
                                                              combinedLightmapBit: combinedLightmapBit,
                                                              forcePortalSample: true,
                                                              renderSize: SIMD2<Float>(Float(max(renderW, 1)),
                                                                                       Float(max(renderH, 1))))
                    encoder.setFragmentBytes(&drawUniforms,
                                             length: MemoryLayout<WorldDrawUniforms>.stride,
                                             index: 0)
                    encoder.setVertexBytes(&drawUniforms,
                                           length: MemoryLayout<WorldDrawUniforms>.stride,
                                           index: 2)
                    encoder.drawIndexedPrimitives(type: .triangle,
                                                  indexCount: Int(draw.indexCount),
                                                  indexType: .uint32,
                                                  indexBuffer: worldIndexBuffer,
                                                  indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
                    encoded += 1
                    cameraImageDrawn = true
                }
                if !portalSurface.isMirror {
                    for stageIndex in 0..<stageCount {
                        let effectStage = Self.worldStage(draw, stageIndex)
                        guard let effectTexture = texture(for: effectStage.textureHandle, device: device) else { continue }
                        let pass = Self.worldRenderPass(for: effectStage)
                        let pipeline: MTLRenderPipelineState?
                        switch pass {
                        case 1: pipeline = worldFilterPipelineState
                        case 2: pipeline = worldAlphaPipelineState
                        case 3: pipeline = worldAdditivePipelineState
                        case 4: pipeline = worldAdditiveFullPipelineState
                        default: pipeline = worldPipelineState
                        }
                        guard let pipeline else { continue }
                        encoder.setRenderPipelineState(pipeline)
                        encoder.setDepthStencilState(ensuredDepthStencilState(effectStage.depthWrite != 0 ? depthStencilState : additiveDepthStencilState, device: device))
                        encoder.setCullMode(Self.metalCullMode(for: effectStage.cullMode))
                        setWorldSamplerStateCached(clamp: effectStage.wrapClampMode != 0, encoder: encoder, lastWasClamp: &lastWorldSamplerWasClamp)
                        encoder.setFragmentTexture(effectTexture, index: 0)
                        var effectUniforms = makeWorldDrawUniforms(draw: draw, stage: effectStage,
                            timeSeconds: timeSeconds, combinedLightmapBit: combinedLightmapBit,
                            forcePortalSample: false, renderSize: .zero)
                        encoder.setFragmentBytes(&effectUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 0)
                        encoder.setVertexBytes(&effectUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 2)
                        encoder.drawIndexedPrimitives(type: .triangle, indexCount: Int(draw.indexCount),
                            indexType: .uint32, indexBuffer: worldIndexBuffer,
                            indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
                        encoded += 1
                    }
                }
            }
            return encoded
        }

        private func hasRenderableFogVolume() -> Bool {
            /* Authored surface/boundary fog is replayed after RT compositing.
             * Adding ray-box integration applies the same fog a second time.
             * Keep that alternate model explicit for GPU diagnostics only. */
            guard Q3_RTMix() > 0,
                  ProcessInfo.processInfo.environment["Q3_METAL_ENABLE_RAYBOX_FOG"] == "1",
                  ProcessInfo.processInfo.environment["Q3_METAL_DISABLE_RAYBOX_FOG"] != "1" else { return false }
            guard fogVolumePipelineState != nil,
                  let fogs = Q3MetalRenderer_GetWorldFogs() else { return false }
            let fogCount = Int(Q3MetalRenderer_GetWorldFogCount())
            guard fogCount > 0 else { return false }
            for fogIndex in 0..<fogCount {
                let fog = fogs.advanced(by: fogIndex).pointee
                if fog.distance > 0, fog.hasBounds != 0 {
                    let rawMin = SIMD3<Float>(fog.boundsMin.0, fog.boundsMin.1, fog.boundsMin.2)
                    let rawMax = SIMD3<Float>(fog.boundsMax.0, fog.boundsMax.1, fog.boundsMax.2)
                    let span = simd_max(rawMin, rawMax) - simd_min(rawMin, rawMax)
                    if span.x > 1, span.y > 1, span.z > 1 { return true }
                }
            }
            return false
        }

        private func makeLoadedRenderPassDescriptor(colorTexture: MTLTexture,
                                                    depthTexture: MTLTexture?) -> MTLRenderPassDescriptor {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorTexture
            pass.colorAttachments[0].loadAction = .load
            pass.colorAttachments[0].storeAction = .store
            if let depthTexture {
                pass.depthAttachment.texture = depthTexture
                pass.depthAttachment.loadAction = .load
                pass.depthAttachment.storeAction = .store
            }
            return pass
        }

        private func encodeFogVolumeRayBox(commandBuffer: MTLCommandBuffer,
                                           colorTexture: MTLTexture,
                                           depthTexture: MTLTexture,
                                           device: MTLDevice,
                                           sceneView: Q3MetalSceneView) {
            guard let fogVolumePipelineState,
                  let fogs = Q3MetalRenderer_GetWorldFogs() else { return }
            let fogCount = Int(Q3MetalRenderer_GetWorldFogCount())
            guard fogCount > 0 else { return }

            let viewProjection = makeWorldViewProjection(sceneView)
            let cameraPos = SIMD3<Float>(sceneView.viewOrigin.0,
                                         sceneView.viewOrigin.1,
                                         sceneView.viewOrigin.2)

            if !fogVolumeLogged {
                var parts: [String] = []
                for fogIndex in 0..<fogCount {
                    let fog = fogs.advanced(by: fogIndex).pointee
                    parts.append("#\(fogIndex) dist=\(fog.distance) hasBounds=\(fog.hasBounds) min=(\(fog.boundsMin.0),\(fog.boundsMin.1),\(fog.boundsMin.2)) max=(\(fog.boundsMax.0),\(fog.boundsMax.1),\(fog.boundsMax.2)) hasSurface=\(fog.hasSurface) surface=(\(fog.surface.0),\(fog.surface.1),\(fog.surface.2),\(fog.surface.3))")
                }
                print("[Metal] fog volume depth-limited ray-box pass count=\(fogCount) \(parts.joined(separator: " | "))")
                fogVolumeLogged = true
            }

            let fogPass = makeLoadedRenderPassDescriptor(colorTexture: colorTexture, depthTexture: nil)
            guard let fogEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: fogPass) else { return }
            fogEncoder.label = "Q3.fog.depthLimitedRayBox"
            fogEncoder.setViewport(MTLViewport(originX: 0,
                                               originY: 0,
                                               width: Double(colorTexture.width),
                                               height: Double(colorTexture.height),
                                               znear: 0.0,
                                               zfar: 1.0))
            fogEncoder.setRenderPipelineState(fogVolumePipelineState)
            fogEncoder.setCullMode(.none)
            fogEncoder.setFrontFacing(.clockwise)
            fogEncoder.setFragmentTexture(depthTexture, index: 0)

            for fogIndex in 0..<fogCount {
                let fog = fogs.advanced(by: fogIndex).pointee
                guard fog.distance > 0, fog.hasBounds != 0 else { continue }

                let rawMin = SIMD3<Float>(fog.boundsMin.0, fog.boundsMin.1, fog.boundsMin.2)
                let rawMax = SIMD3<Float>(fog.boundsMax.0, fog.boundsMax.1, fog.boundsMax.2)
                let bmin = simd_min(rawMin, rawMax)
                let bmax = simd_max(rawMin, rawMax)
                let span = bmax - bmin
                guard span.x > 1, span.y > 1, span.z > 1 else { continue }

                let surface = SIMD4<Float>(fog.surface.0, fog.surface.1, fog.surface.2, fog.surface.3)
                /* The ray-box is a true in-fog volume integration pass.
                 * It must only run while the eye is actually inside the fog
                 * brush.  When run from outside, the AABB projects across
                 * adjacent rooms and looks like the fog "takes over" the map
                 * as the demo camera moves.  Stock Q3's outside view is
                 * already covered by the per-surface fog/cap passes above;
                 * keep an explicit override only for GPU-capture A/B. */
                if ProcessInfo.processInfo.environment["Q3_METAL_FOG_RAYBOX_ALLOW_OUTSIDE"] != "1" {
                    /* Use brush bounds, not fog-surface plane sign, to decide
                     * whether the eye is in the volume. q3dm4's fog cap is
                     * visible even when the surface equation sign is opposite
                     * our test, which left the line/cap but skipped the actual
                     * under-fog ray-box. Bounds still prevent the old adjacent-
                     * room slab artifact. */
                    let boundsMargin: Float = 0.5
                    guard cameraPos.x >= bmin.x - boundsMargin,
                          cameraPos.x <= bmax.x + boundsMargin,
                          cameraPos.y >= bmin.y - boundsMargin,
                          cameraPos.y <= bmax.y + boundsMargin,
                          cameraPos.z >= bmin.z - boundsMargin,
                          cameraPos.z <= bmax.z + boundsMargin else {
                        continue
                    }
                }
                let fogDistance = max(fog.distance, 1.0)
                let rayDensity = min(max(2.0 / fogDistance, 0.00035), 0.0014)
                var uniforms = FogVolumeUniforms(
                    viewProjection: viewProjection,
                    inverseViewProjection: simd_inverse(viewProjection),
                    cameraPos: cameraPos,
                    fogColorDistance: SIMD4<Float>(fog.color.0, fog.color.1, fog.color.2, fog.distance),
                    boundsMin: SIMD4<Float>(bmin.x, bmin.y, bmin.z, 0),
                    boundsMax: SIMD4<Float>(bmax.x, bmax.y, bmax.z, 0),
                    fogSurface: surface,
                    fogParams: SIMD4<Float>(rayDensity, 0, 0, 0))
                fogEncoder.setVertexBytes(&uniforms, length: MemoryLayout<FogVolumeUniforms>.stride, index: 1)
                fogEncoder.setFragmentBytes(&uniforms, length: MemoryLayout<FogVolumeUniforms>.stride, index: 1)
                fogEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            fogEncoder.endEncoding()
        }
        private var textureCache: [UInt32: (generation: UInt32, texture: MTLTexture)] = [:]
        private var loggedAlphaEffectTextures: Set<UInt32> = []
        // 2026-06-10: one-shot per-handle viewmodel PBR resolution diagnostic.
        // Logs at the primary entity bind site for first-person weapons
        // (wantsDepthHack=true). Lets us confirm which slot each viewmodel
        // gets (real material vs default fallback) and which gates fired.
        private var loggedViewmodelPBRHandles: Set<UInt32> = []
        // 2026-06-10: one-shot log when the viewmodel base-color floor first
        // fires on a RF_DEPTHHACK draw with `r_pbr_viewmodel_floor > 0`.
        private var loggedViewmodelFloorOnce: Bool = false
        private lazy var alphaTextureLogURL: URL? = {
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("q3_alpha_tex.log")
        }()

        private func logAlphaTextureDiagnostic(_ message: String) {
            NSLog("%@", message)
            guard let url = alphaTextureLogURL else { return }
            let data = Data((message + "\n").utf8)
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }

        private static func normalizedQ3TextureName(_ name: String) -> String {
            let raw = name.lowercased()
            if raw.hasPrefix("*entity-stage:"), let lastColon = raw.lastIndex(of: ":") {
                return String(raw[raw.index(after: lastColon)...])
            }
            return raw
        }

        private static func weaponModelPathParts(_ n: String) -> (weapon: String, stem: String)? {
            guard n.hasPrefix("models/weapons2/") else { return nil }
            let parts = n.split(separator: "/")
            guard parts.count == 4 else { return nil }
            let weapon = String(parts[2])
            let leaf = String(parts[3])
            let stem: String
            if let dot = leaf.lastIndex(of: ".") {
                stem = String(leaf[..<dot])
            } else {
                stem = leaf
            }
            return (weapon, stem)
        }

        // Matches `models/weapons2/<weapon>/<weapon>.<ext>` and
        // `models/weapons2/<weapon>/<weapon>2.<ext>` (lightning gun's `lightning2.tga`).
        // Used by `isWeaponModelSolidComponentSkin` for the original base-body exemption.
        private static func isWeaponViewmodelBaseSkin(_ n: String) -> Bool {
            guard let parts = weaponModelPathParts(n) else { return false }
            return parts.stem == parts.weapon || parts.stem == "\(parts.weapon)2"
        }

        private static func isWeaponModelExplicitFXStem(_ stem: String) -> Bool {
            if stem.hasPrefix("f_") { return true }
            let markers = [
                ".glow", "_glo", "glow", "flare", "flash", "muzzle",
                "laser", "beam", "bolt", "spark", "smoke", "puff",
                "explos", "tracer"
            ]
            return markers.contains { stem.contains($0) }
        }

        // Generic Stage50 classifier boundary: weapon model directories mix
        // solid viewmodel parts and true FX sprites. Treat non-explicit-FX
        // leaves as solid components so broad global tokens (`rail`, `plasma`,
        // `glass`, `lightning`) do not bypass PBR or synthesize sprite alpha.
        static func isWeaponModelSolidComponentSkin(_ n: String) -> Bool {
            guard let parts = weaponModelPathParts(n) else { return false }
            if isWeaponViewmodelBaseSkin(n) { return true }
            if isWeaponModelExplicitFXStem(parts.stem) { return false }
            return true
        }

        private static func textureAlphaSynthesisMode(_ name: String) -> UInt32 {
            let n = normalizedQ3TextureName(name)
            // Same weapon solid-component boundary as
            // `shouldPreferClassicTextureForAlphaFX`: a directory token like
            // `models/weapons2/lightning/...` must not synthesize sprite alpha
            // for opaque glass/body parts. Explicit FX leaves still match below.
            if isWeaponModelSolidComponentSkin(n) { return 0 }
            // White-background captures: alpha is the inverse of luminance.
            // These were the visible white square / white blob artifacts.
            // Health/ammo pickup shell stages and sphere/orb overlays commonly
            // arrive from Remix as opaque white-card captures; using luminance
            // would preserve the card, inverse-luminance cuts it out.
            if n.contains("smoke") || n.contains("puff") ||
               n.contains("explosion") || n.contains("boom") ||
               n.contains("balloon") || n.contains("blood") ||
               n.contains("sphere") || n.contains("orb") ||
               n.contains("quad") || n.contains("regen") ||
               n.contains("haste") || n.contains("invis") ||
               n.contains("health") || n.contains("mega") ||
               n.contains("ammo/") || n.contains("ammo_") ||
               n.contains("rockammo") || n.contains("machammo") ||
               n.contains("shotammo") || n.contains("railammo") ||
               n.contains("tinfx") || n.contains("envmapgold") ||
               n.contains("envmapyel") || n.contains("envmaprail") ||
               n.contains("energy_red") || n.contains("energy_blue") ||
               n.contains("energy_grn") || n.contains("energygreen") ||
               n.contains("newred") || n.contains("newyellow") ||
               n.contains("newgreen") || n.contains("armor/energy") ||
               n.contains("teleporter/transparency") {
                return 2
            }
            // Black-background additive/effect captures: alpha follows luminance.
            if n.hasPrefix("sprites/") || n.hasPrefix("gfx/misc/") ||
               n.hasPrefix("gfx/damage/") || n.hasPrefix("models/weaphits/") ||
               n.hasPrefix("textures/sfx/") || n.hasPrefix("textures/effects/") ||
               n.hasPrefix("models/mapobjects/teleporter/") ||
               n.hasPrefix("models/mapobjects/lamps/") ||
               n.hasPrefix("models/mapobjects/slamp/") ||
               n.hasPrefix("models/ammo/rocket/rockfl") {
                return 1
            }
            if n == "teleporteffect" || n == "gfx/misc/tracer" ||
               n.contains("laser") || n.contains("beam") ||
               n.contains("flare") || n.contains("glow") ||
               n.contains("bolt") || n.contains("lightning") ||
               n == "railcore" || n == "rail_core" ||
               n.contains("railcore") || n.contains("rail_core") ||
               n.contains("railcorethin") {
                return 1
            }
            if n.contains("/f_") || n.contains("f_machinegun") ||
               n.contains("f_rocketl") || n.contains("f_shotgun") ||
               n.contains("f_plasma") {
                return 1
            }
            return 0
        }

        private static func textureNameNeedsLuminanceAlpha(_ name: String) -> Bool {
            return textureAlphaSynthesisMode(name) != 0
        }

        /* PBR Phase 1: per-Q3-handle HD albedo cache. When the C-side
         * texture register hook stamps a metalTexture_t.pbrMaterial,
         * the Swift entity/world bind paths consult this cache. On
         * miss, we synchronously load the DDS via MTKTextureLoader
         * (sync is fine for the small ~50-file curated subset; async
         * upload is a Phase 2 optimization). DDS textures on Apple
         * Silicon use the native BC1/BC3/BC5/BC7 hardware decoders. */
        private var pbrAlbedoCache: [UInt32: MTLTexture] = [:]
        private var pbrNormalCache: [UInt32: MTLTexture] = [:]
        /// Phase 4 — Cook-Torrance specular needs roughness (sharpness of
        /// the highlight, 0=mirror to 1=matte) and metallic (0=plastic
        /// dielectric to 1=metal that tints highlights by base color).
        /// Both maps load lazily on first bind of a material that has
        /// them populated in materials_by_name.
        private var pbrRoughnessCache: [UInt32: MTLTexture] = [:]
        private var pbrMetallicCache: [UInt32: MTLTexture] = [:]
        // Tracks successful authored DDS loads only. Constant/default fallbacks
        // also live in the caches above, but RT rough/metal map sampling must
        // distinguish real sidecar maps from fallback scalars.
        private var pbrRoughnessAuthoredLoaded: Set<UInt32> = []
        private var pbrMetallicAuthoredLoaded: Set<UInt32> = []
        /// Phase 6+ extension — 1×1 R8Unorm constant fallback textures.
        /// When a material has albedo or normal but no explicit roughness
        /// or metallic DDS, these shim into the texture(3)/(4) bindings so
        /// the MSL `hasFullPBR` check evaluates true and the weapon enters
        /// the Cook-Torrance + IBL block with default values (0.55 rough,
        /// 0.50 metal). Brings shotgun / lightning / railgun / grenade /
        /// BFG up to the same shading path as the rocket without needing
        /// per-weapon DDS authoring. Built once on first request; shared
        /// pointer across all handles falling back. Values match the
        /// in-MSL default constants used pre-Phase 6 (see q3_entity_fragment
        /// `roughness = 0.55; metallic = 0.50;`).
        private var pbrRoughnessDefaultTex: MTLTexture?
        private var pbrRoughnessDefaultAttempted = false
        private var pbrMetallicDefaultTex: MTLTexture?
        private var pbrMetallicDefaultAttempted = false
        /// Phase 6 — IBL environment cubemap. Procedural sky-gradient cube
        /// (bright blue top → warm horizon → dark ground), 64²×6, mipmapped.
        /// Built once on first call to `ensurePBREnvCube()` and reused for
        /// every entity draw. `pbrEnvSampler` is a dedicated clampToEdge
        /// sampler at fragment sampler slot 1 (sampler slot 0 stays the
        /// per-draw routing between repeat/clamp for the 2D textures).
        private var pbrEnvCube: MTLTexture?
        private var pbrEnvCubeAttempted = false
        private var pbrEnvSampler: MTLSamplerState?
        /// Phase 6 v3 — the stem (e.g., "env/space1") the current pbrEnvCube
        /// was built from. Compared against the live r_pbr_ibl_skybox cvar at
        /// the top of each ensurePBREnvCube() call; mismatch invalidates the
        /// cached cube + flags the lazy builder to try again. Lets the
        /// in-engine sky-shader auto-publisher (C-side GetSkyFaceTextureForSurface)
        /// drive per-map IBL swaps seamlessly without restart. Sentinel
        /// "<procedural>" marks the procedural-fallback path so subsequent
        /// frames don't re-attempt the FS loader once it has been determined
        /// to miss for the current stem.
        private var pbrEnvCubeStem: String?
        private var pbrEnvCubeAuthoredMapSkybox: Bool = false
        // 2026-06-10: tracks the `r_pbr_envcube_grey` value used to build
        // the currently-cached procedural cube. When the cvar changes via
        // the in-game console, `ensurePBREnvCube()` notices the mismatch
        // and invalidates the cube so the next call rebuilds with the new
        // colour. Negative sentinel = "no procedural cube built yet".
        private var pbrEnvCubeGreyBuilt: Float = -1.0
        /// Stems whose 6-face FS read has already missed once. Without
        /// this cache the invalidate-on-stem-change at line 4978 fires
        /// every frame for any stem auto-published by the sky parser
        /// whose face TGAs aren't on disk (e.g. `full_rt`, `full`), and
        /// `tryBuildMapSkyboxCube` re-runs 6 `FS_ReadFile` calls per
        /// frame just to fall back to procedural. Observed at 7753
        /// retries/frame on q3dm7 with the published `full_rt` stem.
        /// Once a stem is in this set, subsequent invalidations short-
        /// circuit and the cached procedural cube is reused.
        private var pbrEnvCubeFailedStems: Set<String> = []
        /// (B) Session-level early-bail flag. Set to true on the first
        /// `tryBuildMapSkyboxCube()` call that can't find face 0 on disk
        /// when the env directory itself is also empty (no env/<anything>_ft.tga
        /// or _ft.jpg present). Future calls return nil immediately without
        /// probing the FS at all — useful when the bundle ships zero skybox
        /// faces (current state as of 2026-06-09) and every map needs IBL
        /// from the procedural cube. Per-stem retries are still possible via
        /// `pbrEnvCubeFailedStems`, but this flag catches the more common
        /// "bundle has no skybox at all" case in one path.
        private var pbrEnvBundleHasNoSkyboxAssets: Bool = false
        private var pbrEnvBundleCheckDone: Bool = false
        private static let livePBREnvCubeSize = 128
        private static let livePBREnvCubeCompleteMask: UInt8 = 0x3f
        private static let livePBREnvCubeRefreshInterval: UInt64 = 120
        private var pbrLiveEnvCube: MTLTexture?
        private var pbrLiveEnvDepthTexture: MTLTexture?
        private var pbrLiveEnvCubeGeneration: UInt32 = 0
        private var pbrLiveEnvFacesValidMask: UInt8 = 0
        private var pbrLiveEnvNextFace: Int = 0
        private var pbrLiveEnvFrameCounter: UInt64 = 0
        private var pbrLiveEnvLoggedActive = false
        private var pbrLiveEnvLastProbeRadius: Float = 0
        private var pbrLiveEnvLastProbeDrawCount: Int = 0
        private var pbrLiveEnvLastBatchCount: Int = 0
        private var pbrLiveEnvLastBatchIndexCount: Int = 0
        private var pbrLiveEnvBatchIndexBuffers: [MTLBuffer?] = Array(repeating: nil, count: 3)
        private var pbrLiveEnvBatchIndexBufferCapacities: [Int] = Array(repeating: 0, count: 3)
        private var pbrTriedAndMissed: Set<UInt32> = []
        private var pbrNormalTried: Set<UInt32> = []
        private var pbrRoughnessTried: Set<UInt32> = []
        private var pbrMetallicTried: Set<UInt32> = []
        // Capture-format DDS hashes that are known to be unsupported by our
        // reader and should not emit repeated "DDS load FAILED" noise.
        // Keep this list tiny and explicit to avoid masking real regressions.
        private let captureDDSFailureSkipHashes: Set<String> = [
            "02C12E76E6B809A7",
            "A3E896158424164C",
            // BC7 animation strip is 1024×25600 (DXGI 98), beyond iOS
            // max 2D texture height; fallback to the classic source texture.
            "AE001B448262E37A"
        ]

        private func shouldSkipCaptureDDSFailure(path: String) -> Bool {
            let stem = String(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent).uppercased()
            return captureDDSFailureSkipHashes.contains { raw in
                let hash = raw.uppercased()
                return stem == hash || stem.hasPrefix(hash)
            }
        }
        /// Phase 3 — single global normal map applied to ALL world surfaces
        /// when r_pbrMaterials is on. Loads once on first world-fragment
        /// call; nil while still loading or if the DDS is missing. The
        /// q3_world_fragment MSL guards with is_null_texture(), so a nil
        /// binding produces vanilla rendering.
        private var pbrWorldNormalTexture: MTLTexture?
        private var pbrWorldNormalAttempted = false
        private lazy var pbrTextureLoader: MTKTextureLoader? = {
            guard let dev = self.commandQueue?.device else { return nil }
            return MTKTextureLoader(device: dev)
        }()

        private enum PBRSidecarKind: String {
            case albedo
            case normal
            case roughness
            case metallic
            case emissive
            case height
            case atlas
            case worldNormal = "world-normal"
        }

        private struct PBRDDSMip {
            let offset: Int
            let size: Int
            let width: Int
            let height: Int
            let bytesPerRow: Int
        }

        private struct PBRDDSInfo {
            let width: Int
            let height: Int
            let mipCount: Int
            let dxgiFormat: UInt32
            let pixelFormat: MTLPixelFormat
            let blockBytes: Int
            let mips: [PBRDDSMip]

            var maxDimension: Int { max(width, height) }

            func bytes(from startMip: Int) -> UInt64 {
                guard startMip < mips.count else { return 0 }
                return UInt64(mips[startMip...].reduce(0) { $0 + $1.size })
            }
        }

        private let pbrMemoryMiB: UInt64 = 1024 * 1024
        private var pbrTextureMemoryUsedBytes: UInt64 = 0
        private var pbrTextureMemoryPeakBytes: UInt64 = 0
        private var pbrTextureMipDropCount: UInt32 = 0
        private var pbrTextureDroppedCount: UInt32 = 0
        private var pbrTextureMipSavedBytes: UInt64 = 0
        private var pbrTextureMemoryAnnounced = false

        private func pbrTextureBudgetMB() -> Int {
            max(0, Int(Q3_PBRTextureBudgetMB()))
        }

        private func pbrTextureBudgetBytes() -> UInt64? {
            let mb = pbrTextureBudgetMB()
            return mb > 0 ? UInt64(mb) * pbrMemoryMiB : nil
        }

        private func pbrMemMB(_ bytes: UInt64) -> String {
            String(format: "%.1f", Double(bytes) / Double(pbrMemoryMiB))
        }

        private func announcePBRTextureBudgetIfNeeded(handle: UInt32) {
            guard !pbrTextureMemoryAnnounced else { return }
            pbrTextureMemoryAnnounced = true
            let budgetText = pbrTextureBudgetMB() == 0 ? "0MB(unlimited)" : "\(pbrTextureBudgetMB())MB"
            pbrLog("[Q3-PBR-MEM] budget=\(budgetText) used=\(pbrMemMB(pbrTextureMemoryUsedBytes))MB after handle=\(handle) peak=0.0MB mipDropped=0 saved=0.0MB")
        }

        private func recordPBRTextureLoad(_ texture: MTLTexture,
                                          handle: UInt32,
                                          kind: PBRSidecarKind,
                                          path: String,
                                          sourceWidth: Int? = nil,
                                          sourceHeight: Int? = nil,
                                          startMip: Int = 0,
                                          fullBytes: UInt64? = nil) {
            announcePBRTextureBudgetIfNeeded(handle: handle)
            let allocated = UInt64(texture.allocatedSize)
            let accounted = allocated > 0 ? allocated : (fullBytes ?? 0)
            pbrTextureMemoryUsedBytes += accounted
            pbrTextureMemoryPeakBytes = max(pbrTextureMemoryPeakBytes, pbrTextureMemoryUsedBytes)
            if startMip > 0, let fullBytes {
                pbrTextureMipDropCount += 1
                let saved = fullBytes > accounted ? (fullBytes - accounted) : 0
                pbrTextureMipSavedBytes += saved
                let srcW = sourceWidth ?? texture.width
                let srcH = sourceHeight ?? texture.height
                pbrLog("[Q3-PBR-MEM] mip-drop handle=\(handle) kind=\(kind.rawValue) skip=\(startMip) size=\(srcW)x\(srcH)->\(texture.width)x\(texture.height) saved=\(pbrMemMB(saved))MB path=\(path)")
            }
            let budgetText = pbrTextureBudgetMB() == 0 ? "0MB(unlimited)" : "\(pbrTextureBudgetMB())MB"
            pbrLog("[Q3-PBR-MEM] budget=\(budgetText) used=\(pbrMemMB(pbrTextureMemoryUsedBytes))MB after handle=\(handle) kind=\(kind.rawValue) alloc=\(pbrMemMB(accounted))MB peak=\(pbrMemMB(pbrTextureMemoryPeakBytes))MB mipDropped=\(pbrTextureMipDropCount) saved=\(pbrMemMB(pbrTextureMipSavedBytes))MB")
        }

        private func recordPBRTextureDrop(handle: UInt32,
                                          kind: PBRSidecarKind,
                                          path: String,
                                          reason: String) {
            announcePBRTextureBudgetIfNeeded(handle: handle)
            pbrTextureDroppedCount += 1
            let budgetText = pbrTextureBudgetMB() == 0 ? "0MB(unlimited)" : "\(pbrTextureBudgetMB())MB"
            pbrLog("[Q3-PBR-MEM] dropped handle=\(handle) kind=\(kind.rawValue) budget=\(budgetText) used=\(pbrMemMB(pbrTextureMemoryUsedBytes))MB drops=\(pbrTextureDroppedCount) reason=\(reason) path=\(path)")
        }

        private func resetPBRTextureMemoryAccounting(reason: String) {
            if pbrTextureMemoryAnnounced {
                let budgetText = pbrTextureBudgetMB() == 0 ? "0MB(unlimited)" : "\(pbrTextureBudgetMB())MB"
                pbrLog("[Q3-PBR-MEM] reset reason=\(reason) budget=\(budgetText) peak=\(pbrMemMB(pbrTextureMemoryPeakBytes))MB used=\(pbrMemMB(pbrTextureMemoryUsedBytes))MB mipDropped=\(pbrTextureMipDropCount) saved=\(pbrMemMB(pbrTextureMipSavedBytes))MB drops=\(pbrTextureDroppedCount)")
            }
            pbrTextureMemoryUsedBytes = 0
            pbrTextureMemoryPeakBytes = 0
            pbrTextureMipDropCount = 0
            pbrTextureDroppedCount = 0
            pbrTextureMipSavedBytes = 0
            pbrTextureMemoryAnnounced = false
        }

        private static func pbrDDSU32(_ data: Data, _ offset: Int) -> UInt32 {
            guard offset + 3 < data.count else { return 0 }
            return UInt32(data[offset]) |
                   (UInt32(data[offset + 1]) << 8) |
                   (UInt32(data[offset + 2]) << 16) |
                   (UInt32(data[offset + 3]) << 24)
        }

        private func pbrDDSInfo(path: String, srgb: Bool) -> PBRDDSInfo? {
            guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
            defer { try? fh.close() }
            let header = fh.readData(ofLength: 148)
            guard header.count >= 148,
                  header[0] == 0x44, header[1] == 0x44, header[2] == 0x53, header[3] == 0x20,
                  header[84] == 0x44, header[85] == 0x58, header[86] == 0x31, header[87] == 0x30 else {
                return nil
            }
            let height = Int(Self.pbrDDSU32(header, 12))
            let width = Int(Self.pbrDDSU32(header, 16))
            let mipCount = max(1, Int(Self.pbrDDSU32(header, 28)))
            let dxgiFormat = Self.pbrDDSU32(header, 128)
            guard width > 0, height > 0 else { return nil }

            let pixelFormat: MTLPixelFormat
            let blockBytes: Int
            switch dxgiFormat {
            case 80: // DXGI_FORMAT_BC4_UNORM
                pixelFormat = .bc4_rUnorm
                blockBytes = 8
            case 83: // DXGI_FORMAT_BC5_UNORM
                pixelFormat = .bc5_rgUnorm
                blockBytes = 16
            case 98: // DXGI_FORMAT_BC7_UNORM
                pixelFormat = srgb ? .bc7_rgbaUnorm_srgb : .bc7_rgbaUnorm
                blockBytes = 16
            case 99: // DXGI_FORMAT_BC7_UNORM_SRGB
                pixelFormat = .bc7_rgbaUnorm_srgb
                blockBytes = 16
            default:
                return nil
            }

            var mips: [PBRDDSMip] = []
            mips.reserveCapacity(mipCount)
            var cursor = 148
            var mipW = width
            var mipH = height
            for _ in 0..<mipCount {
                let blocksWide = max(1, (mipW + 3) / 4)
                let blocksHigh = max(1, (mipH + 3) / 4)
                let bytesPerRow = blocksWide * blockBytes
                let size = bytesPerRow * blocksHigh
                mips.append(PBRDDSMip(offset: cursor,
                                      size: size,
                                      width: mipW,
                                      height: mipH,
                                      bytesPerRow: bytesPerRow))
                cursor += size
                mipW = max(1, mipW / 2)
                mipH = max(1, mipH / 2)
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let fileSize = attrs[.size] as? NSNumber,
               cursor > fileSize.intValue {
                return nil
            }
            return PBRDDSInfo(width: width,
                              height: height,
                              mipCount: mipCount,
                              dxgiFormat: dxgiFormat,
                              pixelFormat: pixelFormat,
                              blockBytes: blockBytes,
                              mips: mips)
        }

        private func pbrMipStartForBudget(info: PBRDDSInfo,
                                          budgetBytes: UInt64,
                                          fullBytes: UInt64) -> Int {
            // Use a small guard band before the user-facing budget because
            // compressed texture allocatedSize can be a few percent higher
            // than the DDS byte estimate used before upload.
            let triggerBytes = (budgetBytes * 95) / 100
            guard pbrTextureMemoryUsedBytes + fullBytes > triggerBytes else { return 0 }
            // Phone budget policy: once the projected PBR sidecar allocation
            // crosses the cvar budget, keep every large material present but
            // load from a lower DDS mip chain. Do NOT keep walking mips until
            // the single texture "fits" the remaining bytes: if the budget is
            // already slightly exceeded, that degenerates later materials to
            // 1×1 and is visually worse than falling back/dropping. The bounded
            // policy matches the brief: skip mip0 for ~1024+ textures, skip
            // mip0+1 for 4K-ish textures. Smaller maps only drop to a 512-ish
            // chain after the budget is already exhausted.
            var startMip = 0
            if info.maxDimension >= 3072 || min(info.width, info.height) >= 2048 {
                startMip = 2
            } else if info.maxDimension >= 1024 {
                startMip = 1
            } else if info.maxDimension > 512 && pbrTextureMemoryUsedBytes >= triggerBytes {
                startMip = 1
            }
            return min(startMip, max(0, info.mipCount - 1))
        }

        private func loadPBRDDSFromMip(path: String,
                                       label: String,
                                       info: PBRDDSInfo,
                                       startMip: Int) -> MTLTexture? {
            guard let device = self.commandQueue?.device else { return nil }
            guard startMip >= 0, startMip < info.mips.count else { return nil }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            let first = info.mips[startMip]
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: info.pixelFormat,
                                                                width: first.width,
                                                                height: first.height,
                                                                mipmapped: (info.mipCount - startMip) > 1)
            desc.mipmapLevelCount = info.mipCount - startMip
            desc.usage = [.shaderRead]
            // Manual uploads use a shared compressed texture so replace(region:)
            // can write the selected DDS mip chain directly. The texture remains
            // BC-compressed; allocatedSize is still the accounting source of truth.
            desc.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: desc) else { return nil }
            texture.label = label
            for srcLevel in startMip..<info.mipCount {
                let mip = info.mips[srcLevel]
                guard mip.offset + mip.size <= data.count else { return nil }
                data.withUnsafeBytes { raw in
                    let base = raw.baseAddress!.advanced(by: mip.offset)
                    texture.replace(region: MTLRegionMake2D(0, 0, mip.width, mip.height),
                                    mipmapLevel: srcLevel - startMip,
                                    withBytes: base,
                                    bytesPerRow: mip.bytesPerRow)
                }
            }
            return texture
        }

        private func loadBudgetedPBRTexture(loader: MTKTextureLoader,
                                            url: URL,
                                            options: [MTKTextureLoader.Option: Any],
                                            handle: UInt32,
                                            kind: PBRSidecarKind,
                                            label: String,
                                            srgb: Bool) throws -> MTLTexture {
            let path = url.path
            let info = pbrDDSInfo(path: path, srgb: srgb)
            let fullBytes = info?.bytes(from: 0)
            let budgetBytes = pbrTextureBudgetBytes()
            if let info, let fullBytes, let budgetBytes {
                let startMip = pbrMipStartForBudget(info: info,
                                                    budgetBytes: budgetBytes,
                                                    fullBytes: fullBytes)
                if startMip > 0 {
                    if let texture = loadPBRDDSFromMip(path: path,
                                                       label: label,
                                                       info: info,
                                                       startMip: startMip) {
                        recordPBRTextureLoad(texture,
                                             handle: handle,
                                             kind: kind,
                                             path: path,
                                             sourceWidth: info.width,
                                             sourceHeight: info.height,
                                             startMip: startMip,
                                             fullBytes: fullBytes)
                        return texture
                    }
                    recordPBRTextureDrop(handle: handle,
                                         kind: kind,
                                         path: path,
                                         reason: "mip-drop-load-failed")
                    throw NSError(domain: "Q3PBRTextureBudget",
                                  code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "PBR DDS mip-drop load failed"])
                }
            }

            let fileBytes = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value
            let budgetEstimateBytes = fullBytes ?? fileBytes
            if let budgetBytes, let estimatedBytes = budgetEstimateBytes, pbrTextureMemoryUsedBytes + estimatedBytes > budgetBytes {
                let smallDDSBudgetBypassBytes: UInt64 = 256 * 1024
                if path.lowercased().hasSuffix(".dds") && estimatedBytes <= smallDDSBudgetBypassBytes {
                    let budgetText = "\(pbrTextureBudgetMB())MB"
                    pbrLog("[Q3-PBR-MEM] small-dds-budget-bypass handle=\(handle) kind=\(kind.rawValue) budget=\(budgetText) used=\(pbrMemMB(pbrTextureMemoryUsedBytes))MB size=\(pbrMemMB(estimatedBytes))MB path=\(path)")
                } else {
                    recordPBRTextureDrop(handle: handle,
                                         kind: kind,
                                         path: path,
                                         reason: "over-budget-unmippable")
                    throw NSError(domain: "Q3PBRTextureBudget",
                                  code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "PBR texture budget exceeded and DDS was not mippable"])
                }
            }

            let texture = try loader.newTexture(URL: url, options: options)
            texture.label = label
            recordPBRTextureLoad(texture,
                                 handle: handle,
                                 kind: kind,
                                 path: path,
                                 sourceWidth: info?.width,
                                 sourceHeight: info?.height,
                                 startMip: 0,
                                 fullBytes: fullBytes)
            return texture
        }

        /// Returns the PBR albedo texture for a Q3 handle, or nil when
        /// no PBR material was bound or the DDS load fails. First call
        /// per handle does the load; subsequent calls hit the cache.
        /* Route PBR-Swift logs through the C telemetry pipeline so they
         * land in Documents/q3_diag.log next to the C-side [Q3-PBR] lines. */
        /// One-shot startup marker: on the very first pbrLog emit of a
        /// session, prepend a build-identifying line so a single grep can
        /// tell which bundle is actually running without UUID forensics.
        /// The marker carries the bundle path (which contains the iOS app
        /// install UUID), the binary's mtime, and an embedded compile-time
        /// indicator that this binary has the tolerant DDS loader.
        nonisolated(unsafe) private static var pbrLogStartupMarkerFired = false
        func pbrLog(_ message: String) {
            if !Self.pbrLogStartupMarkerFired {
                Self.pbrLogStartupMarkerFired = true
                let bundlePath = Bundle.main.bundlePath
                let binaryPath = Bundle.main.executablePath ?? "<nil>"
                var binaryMtime = "<unknown>"
                if let attrs = try? FileManager.default.attributesOfItem(atPath: binaryPath),
                   let date = attrs[.modificationDate] as? Date {
                    let fmt = DateFormatter()
                    fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
                    binaryMtime = fmt.string(from: date)
                }
                let marker = "[Q3-PBR-SWIFT] tolerant-DDS-loader present bundle=\(bundlePath) binaryMtime=\(binaryMtime)"
                "metal_pbr_swift".withCString { typePtr in
                    marker.withCString { msgPtr in
                        Q3MetalRenderer_SwiftPBRLog(typePtr, msgPtr)
                    }
                }
            }
            "metal_pbr_swift".withCString { typePtr in
                message.withCString { msgPtr in
                    Q3MetalRenderer_SwiftPBRLog(typePtr, msgPtr)
                }
            }
        }

        struct PBRMaterialInfo {
            let albedo: String?
            let normal: String?
            let roughness: String?
            let metallic: String?
            let emissive: String?
            let height: String?
            let emissiveIntensity: Float
            let emissiveColor: SIMD3<Float>
            let hasEmissiveColor: Bool
            let roughnessConstant: Float
            let metallicConstant: Float
            let spriteCols: Int32
            let spriteRows: Int32
            let spriteFps: Float

            var hasAuxSlots: Bool {
                normal != nil || roughness != nil || metallic != nil ||
                emissive != nil || height != nil ||
                roughnessConstant >= 0.0 || metallicConstant >= 0.0
            }
        }

        private var pbrMaterialInfoCache: [UInt32: PBRMaterialInfo] = [:]
        private var pbrMaterialInfoMisses: Set<UInt32> = []
        // Snapshot the master switch once after engine commands execute. Cache
        // contents remain reusable, but disabled lookups never return or cache PBR.
        var pbrMaterialsEnabled = false
        private var pbrMaterialExistsCache: [UInt32: Bool] = [:]
        private var loggedBakedTcModHandles: Set<UInt32> = []

        private static func hasNonEmptyPBRPath(_ ptr: UnsafePointer<CChar>?) -> Bool {
            guard let ptr else { return false }
            return ptr.pointee != 0
        }

        func pbrMaterialInfo(for handle: UInt32) -> PBRMaterialInfo? {
            guard pbrMaterialsEnabled else { return nil }
            if let cached = pbrMaterialInfoCache[handle] { return cached }
            if pbrMaterialInfoMisses.contains(handle) { return nil }
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else {
                pbrMaterialInfoMisses.insert(handle)
                return nil
            }
            let mat = matPtr.pointee
            let info = PBRMaterialInfo(
                albedo: mat.albedo.map { String(cString: $0) },
                normal: mat.normal.map { String(cString: $0) },
                roughness: mat.roughness.map { String(cString: $0) },
                metallic: mat.metallic.map { String(cString: $0) },
                emissive: mat.emissive.map { String(cString: $0) },
                height: mat.height.map { String(cString: $0) },
                emissiveIntensity: mat.emissive_intensity,
                emissiveColor: SIMD3<Float>(mat.emissive_color_r, mat.emissive_color_g, mat.emissive_color_b),
                hasEmissiveColor: mat.has_emissive_color != 0,
                roughnessConstant: mat.roughness_constant,
                metallicConstant: mat.metallic_constant,
                spriteCols: mat.sprite_cols,
                spriteRows: mat.sprite_rows,
                spriteFps: mat.sprite_fps
            )
            pbrMaterialInfoCache[handle] = info
            return info
        }

        private func pbrMaterialExists(_ handle: UInt32) -> Bool {
            guard pbrMaterialsEnabled else { return false }
            if let cached = pbrMaterialExistsCache[handle] { return cached }
            let exists = pbrMaterialInfo(for: handle) != nil
            pbrMaterialExistsCache[handle] = exists
            return exists
        }

        func worldTcModChain(for stage: Q3MetalWorldStage, drawFlags: UInt32 = 0) -> TcModChainPack {
            if (drawFlags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS)) != 0 {
                return Self.fillTcMods(stage)
            }
            guard Q3_PBRBakedLightmaps() != 0,
                  stage.useLightmap == 0,
                  pbrMaterialExists(stage.textureHandle) else {
                return Self.fillTcMods(stage)
            }
            if loggedBakedTcModHandles.insert(stage.textureHandle).inserted {
                let name = textureNameForLog(stage.textureHandle)
                pbrLog("[Q3-BAKED] tcMod suppressed count=\(loggedBakedTcModHandles.count) handle=\(stage.textureHandle) name='\(name)' originalTcMods=\(stage.tcModCount)")
            }
            return Self.emptyTcMods()
        }

        // Atlas sidecars share the replacement albedo's coordinate system.
        // If that albedo failed, every channel must use the classic fallback;
        // sampling a six-frame sidecar with full-image UVs is also incorrect.
        func pbrAtlasRequiresClassicFallback(_ handle: UInt32) -> Bool {
            guard pbrMaterialsEnabled, let mat = pbrMaterialInfo(for: handle),
                  mat.spriteCols > 1 || mat.spriteRows > 1 else { return false }
            return pbrAlbedoTexture(for: handle) == nil
        }

        func pbrMaterialHasAuxSlots(_ handle: UInt32) -> Bool {
            guard !pbrAtlasRequiresClassicFallback(handle) else { return false }
            return pbrMaterialInfo(for: handle)?.hasAuxSlots ?? false
        }

        /// Tolerant DDS reader for RTX-Remix capture-format DDS files.
        /// MTKTextureLoader rejects `capture_textures_dds/*.dds` with
        /// "Image decoding failed" because the capture pipeline writes
        /// a bogus `dwPitchOrLinearSize` field while DDSD_PITCH is set.
        /// The pixel data itself is correct. This reader parses the
        /// header minimally, allocates an MTLTexture of the declared
        /// width × height × mipCount, and copies each mip in. Supports
        /// DXGI_FORMAT_R8G8B8A8_UNORM (the format the envmap atlases
        /// ship in) — that's the only format the indirect-name path
        /// currently surfaces. Returns nil for anything else; the
        /// caller falls back to its existing behaviour.
        private func loadCaptureFormatDDS(path: String, label: String) -> MTLTexture? {
            guard let device = self.commandQueue?.device else { return nil }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                if !shouldSkipCaptureDDSFailure(path: path) {
                    pbrLog("[Q3-PBR-SWIFT] capture-dds read FAILED path=\(path)")
                }
                return nil
            }
            guard data.count >= 148 else {
                if !shouldSkipCaptureDDSFailure(path: path) {
                    pbrLog("[Q3-PBR-SWIFT] capture-dds too small (\(data.count) bytes) path=\(path)")
                }
                return nil
            }
            // Magic "DDS "
            let magic = data.subdata(in: 0..<4)
            guard magic == Data([0x44, 0x44, 0x53, 0x20]) else {
                if !shouldSkipCaptureDDSFailure(path: path) {
                    pbrLog("[Q3-PBR-SWIFT] capture-dds bad magic path=\(path)")
                }
                return nil
            }
            // Helper to read UInt32 little-endian at byte offset.
            func u32(_ off: Int) -> UInt32 {
                data.withUnsafeBytes { raw in
                    raw.load(fromByteOffset: off, as: UInt32.self).littleEndian
                }
            }
            // DDS_HEADER fields
            let height   = u32(12)
            let width    = u32(16)
            let headerPitch = u32(20)              // dwPitchOrLinearSize — may be bogus
            let mipCount = max(1, u32(28))
            // FOURCC at offset 84-87
            let fourcc   = data.subdata(in: 84..<88)
            let isDX10   = fourcc == Data([0x44, 0x58, 0x31, 0x30])
            guard isDX10 else {
                if !shouldSkipCaptureDDSFailure(path: path) {
                    pbrLog("[Q3-PBR-SWIFT] capture-dds non-DX10 path=\(path)")
                }
                return nil
            }
            // DDS_HEADER_DXT10 at offset 128
            let dxgiFormat = u32(128)
            let pixelFormat: MTLPixelFormat
            let bytesPerPixel: Int
            switch dxgiFormat {
            case 28: // DXGI_FORMAT_R8G8B8A8_UNORM
                pixelFormat = .rgba8Unorm
                bytesPerPixel = 4
            case 87: // DXGI_FORMAT_B8G8R8A8_UNORM
                pixelFormat = .bgra8Unorm
                bytesPerPixel = 4
            default:
                if !shouldSkipCaptureDDSFailure(path: path) {
                    pbrLog("[Q3-PBR-SWIFT] capture-dds unsupported dxgi=\(dxgiFormat) path=\(path)")
                }
                return nil
            }
            let computedRowBytes = Int(width) * bytesPerPixel
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: Int(width), height: Int(height),
                mipmapped: mipCount > 1)
            desc.mipmapLevelCount = Int(mipCount)
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else {
                pbrLog("[Q3-PBR-SWIFT] capture-dds MTLTexture alloc FAILED path=\(path)")
                return nil
            }
            tex.label = label
            // Header is 4 (magic) + 124 (DDS_HEADER) + 20 (DX10 ext) = 148
            var cursor = 148
            var mipW = Int(width)
            var mipH = Int(height)
            for level in 0..<Int(mipCount) {
                let bytesPerRow = mipW * bytesPerPixel
                let size = bytesPerRow * mipH
                guard cursor + size <= data.count else {
                    pbrLog("[Q3-PBR-SWIFT] capture-dds short read at mip=\(level) need=\(size) avail=\(data.count - cursor) path=\(path)")
                    return nil
                }
                data.withUnsafeBytes { raw in
                    let base = raw.baseAddress!.advanced(by: cursor)
                    tex.replace(region: MTLRegionMake2D(0, 0, mipW, mipH),
                                mipmapLevel: level,
                                withBytes: base,
                                bytesPerRow: bytesPerRow)
                }
                cursor += size
                mipW = max(1, mipW / 2)
                mipH = max(1, mipH / 2)
            }
            pbrLog("[Q3-PBR-SWIFT] capture-dds tolerant-load OK \(width)x\(height) mips=\(mipCount) dxgi=\(dxgiFormat) headerPitch=\(headerPitch) computedRowBytes=\(computedRowBytes) path=\(path)")
            return tex
        }

        /// Name-keyed atlas albedo loader for the indirect-name entity path.
        /// `pbrAlbedoTexture(for: handle)` is handle-keyed and would re-load the
        /// envmap DDS once per pickup-handle. Many pickups share the same
        /// underlying envmap atlas (yellow health, plasma ammo, machine gun
        /// ammo, etc. all resolve to `textures/effects/envmapyel`), so a
        /// name-keyed cache loads each atlas DDS once and reuses it.
        private var entityAtlasAlbedoCache: [String: MTLTexture] = [:]
        /// Marks textures loaded via the tolerant capture-format reader.
        /// Capture-format DDS files (RTX-Remix `capture_textures_dds/<HASH>.dds`)
        /// are single-frame snapshots of one envmap moment, NOT 4×4 sprite
        /// atlases — even when the parent hash's `remixConstants` carries
        /// sprite_sheet_cols/rows/fps. Treating a single-frame capture as a
        /// 4×4 atlas slices a coherent envmap into 16 disjoint 16×16 tiles
        /// and cycles them, which reads as "scrambled chrome" in-game. The
        /// caller (`packEntityAtlas`) checks this flag and forces
        /// `spriteAtlasParams = (0,0,0,0)` when set, so the MSL atlas remap
        /// stays inactive and the texture samples like a normal envmap.
        /// Real ingested atlases (`assets/ingested/*_albedo_animation.a.rtex.dds`)
        /// load via MTKTextureLoader and stay at isCaptureFormat=false.
        private var entityAtlasIsCaptureCache: [String: Bool] = [:]
        private var entityAtlasAlbedoMissed: Set<String> = []

        func pbrSpriteAtlasParams(for handle: UInt32, atlasTime: Float,
                                          logEnabled: Bool = true) -> SIMD4<Float> {
            guard pbrMaterialsEnabled else { return SIMD4<Float>(repeating: 0) }
            if let mat = pbrMaterialInfo(for: handle) {
                if mat.spriteCols > 0 {
                    guard pbrAlbedoTexture(for: handle) != nil else { return SIMD4<Float>(repeating: 0) }
                    let rows = mat.spriteRows > 0 ? mat.spriteRows : 1
                    let fps = mat.spriteFps > 0 ? mat.spriteFps : 1
                    let resolvedAtlasTime = Q3MetalRenderer_DiagnosticShaderTime(atlasTime)
                    let params = SIMD4<Float>(
                        Float(mat.spriteCols),
                        Float(rows),
                        fps,
                        resolvedAtlasTime)
                    if logEnabled, let cName = Q3MetalRenderer_GetTextureName(handle) {
                        let name = String(cString: cName)
                        if !Self.loggedWorldAtlasNames.contains(name) {
                            Self.loggedWorldAtlasNames.insert(name)
                            pbrLog("[Q3-PBR-SWIFT] world-atlas params handle=\(handle) name='\(name)' cols=\(mat.spriteCols) rows=\(rows) fps=\(fps) atlasTime=\(String(format: "%.3f", resolvedAtlasTime))")
                        }
                    }
                    return params
                }
            }

            return SIMD4<Float>(0, 0, 0, 0)
        }

        private func entityAtlasAlbedoTexture(name: String) -> (texture: MTLTexture?, isCaptureFormat: Bool) {
            if let cached = entityAtlasAlbedoCache[name] {
                return (cached, entityAtlasIsCaptureCache[name] ?? false)
            }
            if entityAtlasAlbedoMissed.contains(name) { return (nil, false) }
            guard let matPtr = name.withCString({ Q3MetalRenderer_GetPBRMaterialByName($0) }) else {
                entityAtlasAlbedoMissed.insert(name); return (nil, false)
            }
            let mat = matPtr.pointee
            guard let albedoCStr = mat.albedo else {
                pbrLog("[Q3-PBR-SWIFT] entity-atlas no-albedo name='\(name)' (material found but albedo slot is NULL)")
                entityAtlasAlbedoMissed.insert(name); return (nil, false)
            }
            let path = String(cString: albedoCStr)
            guard let loader = pbrTextureLoader else {
                entityAtlasAlbedoMissed.insert(name); return (nil, false)
            }
            // File-existence diagnostic — confirms the atlas DDS is in the
            // app bundle (vs. an asset-pipeline gap that the JSON points at
            // a non-shipped file). Cheap once per name.
            let exists = FileManager.default.fileExists(atPath: path)
            var fileSize: Int = -1
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let s = attrs[.size] as? Int {
                fileSize = s
            }
            pbrLog("[Q3-PBR-SWIFT] trying-entity-atlas name='\(name)' path=\(path) exists=\(exists) size=\(fileSize)")
            guard exists else {
                pbrLog("[Q3-PBR-SWIFT] entity-atlas FILE NOT IN BUNDLE name='\(name)' path=\(path)")
                entityAtlasAlbedoMissed.insert(name); return (nil, false)
            }
            let url = URL(fileURLWithPath: path)
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: true),
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: url,
                                                     options: opts,
                                                     handle: 0,
                                                     kind: .atlas,
                                                     label: "Q3.pbr.entity_atlas.\(name)",
                                                     srgb: true)
                entityAtlasAlbedoCache[name] = tex
                entityAtlasIsCaptureCache[name] = false
                pbrLog("[Q3-PBR-SWIFT] loaded entity-atlas (ingested) name='\(name)' size=\(tex.width)x\(tex.height) path=\(path)")
                return (tex, false)
            } catch {
                // MTKTextureLoader rejected the file — most commonly the
                // RTX-Remix capture-format DDS with bogus pitch metadata.
                // Try the tolerant in-process reader before giving up.
                pbrLog("[Q3-PBR-SWIFT] MTKLoader rejected name='\(name)' err=\(error.localizedDescription) — trying capture-format reader")
                if let tex = loadCaptureFormatDDS(path: path, label: "Q3.pbr.entity_atlas.\(name)") {
                    recordPBRTextureLoad(tex, handle: 0, kind: .atlas, path: path)
                    entityAtlasAlbedoCache[name] = tex
                    entityAtlasIsCaptureCache[name] = true
                    pbrLog("[Q3-PBR-SWIFT] loaded entity-atlas (capture-format) name='\(name)' size=\(tex.width)x\(tex.height) path=\(path)")
                    return (tex, true)
                }
                pbrLog("[Q3-PBR-SWIFT] entity-atlas DDS load FAILED name='\(name)' err=\(error.localizedDescription) path=\(path)")
                entityAtlasAlbedoMissed.insert(name)
                return (nil, false)
            }
        }

        func pbrAlbedoTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            if let cached = pbrAlbedoCache[handle] { return cached }
            if pbrTriedAndMissed.contains(handle) { return nil }
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else {
                pbrTriedAndMissed.insert(handle); return nil
            }
            let mat = matPtr.pointee
            // Phase 2 sprite-sheet atlas: load the full DDS atlas as a
            // normal albedo texture. The MSL world fragment sub-rect-
            // samples the current frame using drawUniforms.spriteAtlasParams
            // (cols, rows, fps) which is written by the world draw loop
            // when the bound handle has atlas metadata. One log line per
            // atlas-bound material so we can confirm the path is hot.
            if mat.sprite_cols > 0 && mat.sprite_rows > 0 {
                pbrLog("[Q3-PBR-SWIFT] atlas-load handle=\(handle) name='\(textureNameForLog(handle))' cols=\(mat.sprite_cols) rows=\(mat.sprite_rows) fps=\(mat.sprite_fps)")
            }
            guard let albedoCStr = mat.albedo else {
                func hasNonEmptyPath(_ ptr: UnsafePointer<CChar>?) -> Bool {
                    guard let ptr else { return false }
                    return ptr.pointee != 0
                }
                let hasSidecarPayload =
                    hasNonEmptyPath(mat.normal) ||
                    hasNonEmptyPath(mat.roughness) ||
                    hasNonEmptyPath(mat.metallic) ||
                    hasNonEmptyPath(mat.emissive) ||
                    hasNonEmptyPath(mat.height)
                if hasSidecarPayload {
                    pbrLog("[Q3-PBR-SWIFT] no-albedo handle=\(handle) name='\(textureNameForLog(handle))' (material found but albedo slot is NULL)")
                }
                pbrTriedAndMissed.insert(handle); return nil
            }
            let path = String(cString: albedoCStr)
            guard let loader = pbrTextureLoader else {
                pbrLog("[Q3-PBR-SWIFT] no-loader handle=\(handle) path=\(path)")
                pbrTriedAndMissed.insert(handle); return nil
            }
            if shouldSkipCaptureDDSFailure(path: path) {
                pbrTriedAndMissed.insert(handle)
                return nil
            }
            pbrLog("[Q3-PBR-SWIFT] trying handle=\(handle) path=\(path)")
            let url = URL(fileURLWithPath: path)
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: true),   // albedo is color data
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),  // DDS already ships mips
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: url,
                                                     options: opts,
                                                     handle: handle,
                                                     kind: .albedo,
                                                     label: "Q3.pbr.albedo.h\(handle)",
                                                     srgb: true)
                pbrAlbedoCache[handle] = tex
                pbrLog("[Q3-PBR-SWIFT] loaded albedo handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                return tex
            } catch {
                // Some Remix capture DDS files are valid R8G8B8A8 DX10 DDS,
                // but MTKTextureLoader rejects them because the header pitch
                // metadata is non-standard. The entity-atlas path already has
                // a tolerant reader for these files; use it here too so world
                // and item materials do not fall back to magenta/classic only
                // just because the Apple loader refused the capture wrapper.
                pbrLog("[Q3-PBR-SWIFT] MTKLoader rejected albedo handle=\(handle) err=\(error.localizedDescription) — trying capture-format reader path=\(path)")
                if let tex = loadCaptureFormatDDS(path: path, label: "Q3.pbr.albedo.h\(handle).capture") {
                    recordPBRTextureLoad(tex, handle: handle, kind: .albedo, path: path)
                    pbrAlbedoCache[handle] = tex
                    pbrLog("[Q3-PBR-SWIFT] loaded albedo (capture-format) handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                    return tex
                }
                if !shouldSkipCaptureDDSFailure(path: path) {
                    pbrLog("[Q3-PBR-SWIFT] DDS load FAILED handle=\(handle) err=\(error.localizedDescription) path=\(path)")
                }
                pbrTriedAndMissed.insert(handle)
                return nil
            }
        }

        /// Returns the PBR normal map texture for a Q3 handle, or nil
        /// when the material has no normal slot or the load fails.
        /// Note: normal maps are NOT sRGB — they encode tangent-space
        /// vector data, so .SRGB must be false. Without that, the GPU
        /// would gamma-correct the .xyz fields and the per-pixel normals
        /// would point in the wrong direction.
        func pbrNormalTexture(for handle: UInt32, allowGenericFallback: Bool = true) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            if let cached = pbrNormalCache[handle] { return cached }
            if pbrNormalTried.contains(handle) { return nil }
            pbrNormalTried.insert(handle)
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else { return nil }
            let mat = matPtr.pointee
            // Phase 4b — generic normal fallback. If material has albedo
            // but no normal (railgun / grenade / bfg currently), return
            // the cached shotgun.n.rtex.dds as a generic surface relief
            // map. This puts the Phase 4 Fresnel rim on more weapons
            // without requiring per-weapon authored normals.
            // Skips when albedo is also null (shotgun's case — but shotgun
            // DOES have its own normal so this branch never fires for it).
            if mat.normal == nil {
                if !allowGenericFallback {
                    // World surfaces should not poison the normal-cache miss set
                    // for entities using the same handle; they simply render
                    // without a normal map when Remix did not provide one.
                    pbrNormalTried.remove(handle)
                    return nil
                }
                if mat.albedo != nil {
                    if let generic = pbrGenericFallbackNormal() {
                        pbrNormalCache[handle] = generic
                        pbrLog("[Q3-PBR-SWIFT] generic-normal fallback handle=\(handle)")
                        return generic
                    }
                }
                return nil
            }
            guard let normalCStr = mat.normal else { return nil }
            let path = String(cString: normalCStr)
            guard let loader = pbrTextureLoader else { return nil }
            pbrLog("[Q3-PBR-SWIFT] trying-normal handle=\(handle) path=\(path)")
            let url = URL(fileURLWithPath: path)
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: false),  // vector data, NOT color
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: url,
                                                     options: opts,
                                                     handle: handle,
                                                     kind: .normal,
                                                     label: "Q3.pbr.normal.h\(handle)",
                                                     srgb: false)
                recordNormalSourceEncoding(tex, path: path)
                pbrNormalCache[handle] = tex
                pbrLog("[Q3-PBR-SWIFT] loaded normal handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                return tex
            } catch {
                pbrLog("[Q3-PBR-SWIFT] normal DDS load FAILED handle=\(handle) err=\(error.localizedDescription) path=\(path)")
                return nil
            }
        }

        /// Phase 4b — generic fallback normal. Single bundled shotgun.n
        /// DDS (256² ≈ 87 KB, smaller than rocket_body which is 1.4 MB
        /// at 1024²). Loaded once, shared across all handles whose
        /// material has albedo but no normal of its own.
        private var pbrGenericNormalTex: MTLTexture?
        private var pbrGenericNormalAttempted = false
        private func pbrGenericFallbackNormal() -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            if pbrGenericNormalTex != nil { return pbrGenericNormalTex }
            if pbrGenericNormalAttempted { return nil }
            pbrGenericNormalAttempted = true
            guard let loader = pbrTextureLoader else { return nil }
            guard let bundleRoot = Bundle.main.resourcePath else { return nil }
            let path = bundleRoot + "/baseq3/pbr/assets/ingested/shotgun.n.rtex.dds"
            let url = URL(fileURLWithPath: path)
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: false),
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: url,
                                                     options: opts,
                                                     handle: 0,
                                                     kind: .normal,
                                                     label: "Q3.pbr.normal.generic.shotgun_n",
                                                     srgb: false)
                recordNormalSourceEncoding(tex, path: path)
                pbrGenericNormalTex = tex
                pbrLog("[Q3-PBR-SWIFT] loaded generic-normal size=\(tex.width)x\(tex.height)")
                return tex
            } catch {
                pbrLog("[Q3-PBR-SWIFT] generic-normal load FAILED err=\(error.localizedDescription)")
                return nil
            }
        }

        /// Phase 6 v2 — minimal TGA decoder for skybox face files.
        ///
        /// Q3 ships skybox faces as 256×256 uncompressed Type 2 truecolor TGAs
        /// (RGB, 24-bit). A handful are RGBA 32-bit. RLE-compressed (Type 10)
        /// support skipped — none of Q3's stock skyboxes use it.
        ///
        /// Returns RGBA8 bytes (width*height*4) in CPU memory plus dimensions,
        /// or nil on parse failure / unsupported variant. TGA byte order is
        /// stored BGR(A), origin is bottom-left by default; we swap to RGBA
        /// and flip vertically so the caller gets standard top-down RGBA
        /// ready for `MTLTexture.replace(region:slice:withBytes:)`.
        ///
        /// Reference: TGA spec v2.0 §3.1-3.4. Header layout (18 bytes):
        ///   0:  ID length             u8
        ///   1:  color map type        u8 (must be 0 — palette unsupported)
        ///   2:  image type            u8 (must be 2 — uncompressed truecolor)
        ///   3:  color map spec        u16+u16+u8 (5 bytes, all 0 expected)
        ///   8:  X origin              u16 le
        ///   10: Y origin              u16 le
        ///   12: width                 u16 le
        ///   14: height                u16 le
        ///   16: bits per pixel        u8 (24 or 32)
        ///   17: image descriptor      u8 (bit 5 = top-down origin flag,
        ///                                bits 0-3 = alpha bits)
        private func decodeTGAToRGBA(_ data: UnsafeBufferPointer<UInt8>) -> (rgba: [UInt8], width: Int, height: Int)? {
            guard data.count >= 18 else { return nil }
            let idLen     = Int(data[0])
            let mapType   = Int(data[1])
            let imageType = Int(data[2])
            // Tolerate only uncompressed truecolor with no color map.
            guard mapType == 0 else { return nil }
            guard imageType == 2 else { return nil }
            let width  = Int(data[12]) | (Int(data[13]) << 8)
            let height = Int(data[14]) | (Int(data[15]) << 8)
            let bpp    = Int(data[16])
            let descriptor = Int(data[17])
            guard width > 0, height > 0 else { return nil }
            guard bpp == 24 || bpp == 32 else { return nil }
            let bytesPerPixel = bpp / 8
            let pixelDataOffset = 18 + idLen
            let expectedPixelBytes = width * height * bytesPerPixel
            guard data.count >= pixelDataOffset + expectedPixelBytes else { return nil }
            // bit 5 of descriptor → top-down origin if set, bottom-up if clear
            let topDown = (descriptor & 0x20) != 0
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            for row in 0..<height {
                let srcRow = topDown ? row : (height - 1 - row)
                let srcOffset = pixelDataOffset + srcRow * width * bytesPerPixel
                let dstOffset = row * width * 4
                for col in 0..<width {
                    let s = srcOffset + col * bytesPerPixel
                    let d = dstOffset + col * 4
                    // TGA stores BGR(A); swap to RGBA
                    rgba[d + 0] = data[s + 2]
                    rgba[d + 1] = data[s + 1]
                    rgba[d + 2] = data[s + 0]
                    rgba[d + 3] = bpp == 32 ? data[s + 3] : 255
                }
            }
            return (rgba, width, height)
        }

        /// Phase 6 v2 — CoreGraphics-based fallback decoder for image data
        /// CGImageSource recognises (JPG / PNG / HEIC / TIFF). Q3's stock
        /// skybox face TGAs were re-encoded as JPG in pak0.pk3 to save space,
        /// so the JPG path is the actual default; TGA support is for any
        /// modder authoring custom skyboxes in TGA. Renders the decoded
        /// image into a CPU RGBA buffer via a CGBitmapContext.
        private func decodeImageDataToRGBA(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let w = cgImage.width
            let h = cgImage.height
            guard w > 0, h > 0 else { return nil }
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            let ok = rgba.withUnsafeMutableBytes { bytes -> Bool in
                guard let ctx = CGContext(data: bytes.baseAddress,
                                           width: w, height: h,
                                           bitsPerComponent: 8,
                                           bytesPerRow: w * 4,
                                           space: colorSpace,
                                           bitmapInfo: bitmapInfo) else { return false }
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            return (rgba, w, h)
        }

        /// Phase 6 v2 — load a single Q3 skybox face by stem (no extension).
        /// Tries `.tga` first via the minimal TGA decoder (for modders shipping
        /// custom skies as TGA), then `.jpg` via CoreGraphics (Q3 stock skies).
        /// Returns RGBA bytes + dimensions on success, nil if neither variant
        /// resolves. Routes through engine FS so pak0.pk3 content is found.
        private func loadSkyboxFace(stem: String) -> (rgba: [UInt8], width: Int, height: Int)? {
            // Try .tga first
            let tgaPath = "\(stem).tga"
            var bufPtr: UnsafePointer<UInt8>? = nil
            var size: Int32 = 0
            var ok = tgaPath.withCString { cstr -> Int32 in
                return Q3MetalRenderer_FSReadFile(cstr, &bufPtr, &size)
            }
            if ok != 0, let raw = bufPtr, size > 0 {
                let buf = UnsafeBufferPointer(start: raw, count: Int(size))
                let decoded = decodeTGAToRGBA(buf)
                Q3MetalRenderer_FSFreeFile(raw)
                if let r = decoded { return r }
                // TGA file exists but decode failed — could be RLE or palette.
                // Fall through to JPG attempt.
            }
            // Try .jpg via CoreGraphics
            let jpgPath = "\(stem).jpg"
            bufPtr = nil
            size = 0
            ok = jpgPath.withCString { cstr -> Int32 in
                return Q3MetalRenderer_FSReadFile(cstr, &bufPtr, &size)
            }
            guard ok != 0, let raw = bufPtr, size > 0 else { return nil }
            defer { Q3MetalRenderer_FSFreeFile(raw) }
            let buf = UnsafeBufferPointer(start: raw, count: Int(size))
            let data = Data(bytes: buf.baseAddress!, count: buf.count)
            return decodeImageDataToRGBA(data)
        }

        /// Phase 6 v2 — attempt to build the IBL cube from the active map's
        /// skybox faces. Reads the `r_pbr_ibl_skybox` cvar via the C bridge,
        /// then loads 6 TGAs (`<stem>_ft.tga`, `_bk`, `_lf`, `_rt`, `_up`,
        /// `_dn`). Returns the cubemap on full success, or nil if any face
        /// fails — caller falls back to the procedural sky-gradient cube.
        ///
        /// Face mapping (Q3 sky face → Metal cube slice):
        ///   slice 0 (+X right) = _rt
        ///   slice 1 (-X left)  = _lf
        ///   slice 2 (+Y top)   = _up
        ///   slice 3 (-Y bottom)= _dn
        ///   slice 4 (+Z front) = _ft
        ///   slice 5 (-Z back)  = _bk
        ///
        /// Q3 face orientation correction: some TGAs need horizontal/vertical
        /// flips because Q3's world axes don't match Metal's cubemap face
        /// orientation. v1 ships the simple mapping; if the resulting
        /// reflection looks rotated 90° on a face, swap the suffix mapping
        /// in this method.
        private func tryBuildMapSkyboxCube() -> (texture: MTLTexture, authoredMapSkybox: Bool)? {
            // Skybox faces are packed in pk3 files, not loose
            // Bundle.main/baseq3/env files. Always probe through the Q3 FS
            // bridge. If the live cvar is a bad/archived non-env stem like
            // "full", fall back to stock env/space1 so metallic weapons get
            // a real sky image instead of the flat procedural grey cube.
            var nameBuf = [CChar](repeating: 0, count: 128)
            let gotName = nameBuf.withUnsafeMutableBufferPointer { p -> Int32 in
                Q3_PBRIBLSkyboxName(p.baseAddress, Int32(p.count))
            }
            guard gotName != 0 else { return nil }
            let liveStem = String(cString: nameBuf).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !liveStem.isEmpty else { return nil }

            var candidates: [String] = []
            func addCandidate(_ raw: String) {
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty, s != "-" else { return }
                if !candidates.contains(s) { candidates.append(s) }
            }
            addCandidate(liveStem)
            if !liveStem.hasPrefix("env/") { addCandidate("env/\(liveStem)") }
            addCandidate("env/space1")

            let suffixes = ["_rt", "_lf", "_up", "_dn", "_ft", "_bk"]
            for stem in candidates {
                var faceData: [(rgba: [UInt8], width: Int, height: Int)] = []
                var missingFace: String? = nil
                for (i, suffix) in suffixes.enumerated() {
                    let faceStem = "\(stem)\(suffix)"
                    guard let face = loadSkyboxFace(stem: faceStem) else {
                        missingFace = "env probe \(faceStem).tga/.jpg face \(i)/6"
                        break
                    }
                    faceData.append(face)
                }
                if let missingFace {
                    pbrLog("[Q3-PBR-IBL] map skybox FS read MISS stem='\(stem)' live='\(liveStem)' (\(missingFace))")
                    continue
                }
                guard faceData.count == 6 else { continue }

                let baseSize = faceData[0].width
                guard baseSize > 0, baseSize == faceData[0].height else {
                    pbrLog("[Q3-PBR-IBL] map skybox invalid face size stem='\(stem)' — trying next candidate")
                    continue
                }
                var sizeMismatch = false
                for f in faceData where f.width != baseSize || f.height != baseSize {
                    sizeMismatch = true
                    break
                }
                if sizeMismatch {
                    pbrLog("[Q3-PBR-IBL] map skybox face size mismatch stem='\(stem)' — trying next candidate")
                    continue
                }

                guard let device = self.commandQueue?.device else { return nil }
                let desc = MTLTextureDescriptor.textureCubeDescriptor(
                    pixelFormat: .rgba8Unorm,
                    size: baseSize,
                    mipmapped: true
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                guard let cube = device.makeTexture(descriptor: desc) else {
                    pbrLog("[Q3-PBR-IBL] map skybox cube alloc FAILED stem='\(stem)' size=\(baseSize)")
                    continue
                }
                cube.label = "Q3.pbr.envcube.map.\(stem)"

                let bytesPerRow = baseSize * 4
                let bytesPerImage = bytesPerRow * baseSize
                let region = MTLRegionMake2D(0, 0, baseSize, baseSize)
                for face in 0..<6 {
                    faceData[face].rgba.withUnsafeBytes { rawBuf in
                        cube.replace(region: region,
                                     mipmapLevel: 0,
                                     slice: face,
                                     withBytes: rawBuf.baseAddress!,
                                     bytesPerRow: bytesPerRow,
                                     bytesPerImage: bytesPerImage)
                    }
                }
                if let queue = device.makeCommandQueue(),
                   let cb = queue.makeCommandBuffer(),
                   let blit = cb.makeBlitCommandEncoder() {
                    blit.generateMipmaps(for: cube)
                    blit.endEncoding()
                    cb.commit()
                    cb.waitUntilCompleted()
                }
                let authoredCandidate = stem != "env/space1" &&
                    ((stem == liveStem) || (!liveStem.hasPrefix("env/") && stem == "env/\(liveStem)"))
                let fallbackNote = authoredCandidate ? "" : " fallbackFrom='\(liveStem)'"
                NSLog("[Q3-PBR-IBL] map skybox envCube ready stem=%@ %@%dx%dx6 mips=%d",
                      stem, fallbackNote, baseSize, baseSize, cube.mipmapLevelCount)
                pbrLog("[Q3-PBR-IBL] map skybox envCube ready stem=\(stem)\(fallbackNote) \(baseSize)x\(baseSize)x6 mips=\(cube.mipmapLevelCount)")
                return (cube, authoredCandidate)
            }
            return nil
        }

        /// Phase 6 — procedural sky-gradient environment cubemap.
        ///
        /// Built once at first call; reused across all entity draws via
        /// fragment texture slot 5. 64²×6 RGBA8Unorm, mipmapped via blit
        /// `generateMipmaps(for:)` so each higher mip = coarser blur
        /// approximating one fixed roughness step. Procedural sky model:
        ///   - top   (Y=+1): sky blue (0.55, 0.72, 0.92)
        ///   - horiz (Y= 0): warm dusk (0.85, 0.78, 0.65)
        ///   - bottom(Y=-1): dark ground (0.15, 0.13, 0.10)
        /// Direction computed per-texel via standard Metal cube face
        /// convention (slice 0=+X, 1=-X, 2=+Y, 3=-Y, 4=+Z, 5=-Z) so the
        /// MSL fragment can `envCube.sample(envSampler, worldDir, level(m))`
        /// directly without any custom mapping.
        ///
        /// Why procedural over per-map scene cube (deferred to v2): per-map
        /// rendering needs a 6-face render-pass at first valid frame after
        /// world load, which is invasive plumbing. Procedural v1 ships the
        /// headline "rocket reflects sky" win in one self-contained method.
        /// Phase 6 v3 — read the active skybox stem from the C bridge. Returns
        /// the cvar value (which the engine auto-publishes on map load via
        /// GetSkyFaceTextureForSurface) or nil if unavailable / empty.
        func currentPBRSkyboxStem() -> String? {
            var nameBuf = [CChar](repeating: 0, count: 128)
            let ok = nameBuf.withUnsafeMutableBufferPointer { p -> Int32 in
                Q3_PBRIBLSkyboxName(p.baseAddress, Int32(p.count))
            }
            guard ok != 0 else { return nil }
            let stem = String(cString: nameBuf)
            return stem.isEmpty ? nil : stem
        }

        private func ensurePBRStaticEnvCube() -> MTLTexture? {
            // Phase 6 v3 — live cvar-change detection. Read the active stem
            // and compare against the stem the cached cube was built from.
            // If the engine auto-publish (or user console set) has moved the
            // cvar since we last built, invalidate so the lazy builder
            // re-runs. The "<procedural>" sentinel records sessions where
            // the map skybox path missed and we shipped the procedural
            // fallback — those don't invalidate when the cvar changes UNLESS
            // the cvar now names something different from when the procedural
            // was selected (sentinel always != real stem).
            let currentStem = currentPBRSkyboxStem()
            // Suppress the invalidate-on-change when the new stem is one
            // we've already proven can't load from disk — otherwise the
            // cached procedural cube gets thrown away every frame and
            // tryBuildMapSkyboxCube re-walks 6 FS_ReadFile calls just to
            // fall back to procedural again.
            let stemKnownBad = (currentStem.map { pbrEnvCubeFailedStems.contains($0) } ?? false)
            if pbrEnvCube != nil, pbrEnvCubeStem != currentStem, !stemKnownBad {
                pbrLog("[Q3-PBR-IBL] skybox stem changed (\(pbrEnvCubeStem ?? "<nil>") → \(currentStem ?? "<nil>")) — invalidating cache")
                pbrEnvCube = nil
                pbrEnvCubeAttempted = false
                pbrEnvCubeAuthoredMapSkybox = false
            }
            // 2026-06-10: invalidate the cached procedural cube when the
            // `r_pbr_envcube_grey` cvar has changed since we last built.
            // Only applies to procedural cubes (stem sentinel "<procedural>"
            // — map-skybox cubes are colour-independent of the cvar).
            // Tolerance 0.001 so float rounding from cvar string parse
            // doesn't trigger spurious rebuilds.
            if pbrEnvCube != nil, pbrEnvCubeStem == "<procedural>" {
                let liveGrey = Q3_PBREnvCubeGrey()
                if abs(liveGrey - pbrEnvCubeGreyBuilt) > 0.001 {
                    pbrLog("[Q3-PBR-IBL] envcube grey changed (\(String(format: "%.3f", pbrEnvCubeGreyBuilt)) → \(String(format: "%.3f", liveGrey))) — invalidating procedural cube")
                    pbrEnvCube = nil
                    pbrEnvCubeAttempted = false
                    pbrEnvCubeAuthoredMapSkybox = false
                }
            }
            if let cube = pbrEnvCube { return cube }
            if pbrEnvCubeAttempted { return nil }
            pbrEnvCubeAttempted = true

            // Phase 6 v2 — try map-specific skybox cube first. Returns nil on
            // any miss (engine FS not ready, skybox name empty, any of the 6
            // TGAs fail to read, decode fails, sizes mismatch). On success
            // we cache and return immediately; the procedural fallback below
            // never fires for this session.
            if let mapCube = tryBuildMapSkyboxCube() {
                pbrEnvCube = mapCube.texture
                pbrEnvCubeStem = currentStem
                pbrEnvCubeAuthoredMapSkybox = mapCube.authoredMapSkybox
                return mapCube.texture
            }
            // Map cube build failed for currentStem. Remember it so the
            // next stem-change check above doesn't invalidate the cached
            // procedural cube on the very next frame.
            if let s = currentStem, !s.isEmpty {
                pbrEnvCubeFailedStems.insert(s)
            }

            guard let device = self.commandQueue?.device else { return nil }

            // 2026-06-09: raised 64 → 256 for sharper procedural IBL
            // reflections. Memory cost: 256² × 6 × 4 bytes × 1.33 (mips) ≈
            // 2.1 MB resident per cube (was ~130 KB). Acceptable on iPad M4.
            // Sky-driven cubes (when env/ assets ship) keep their native size
            // via tryBuildMapSkyboxCube — this only affects the fallback.
            let size = 256
            let desc = MTLTextureDescriptor.textureCubeDescriptor(
                pixelFormat: .rgba8Unorm,
                size: size,
                mipmapped: true
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let cube = device.makeTexture(descriptor: desc) else {
                pbrLog("[Q3-PBR-IBL] envCube alloc FAILED size=\(size)")
                return nil
            }
            cube.label = "Q3.pbr.envcube.neutral_grey"

            // 2026-06-10: replaced warm sky-gradient (skyTop/horizon/ground)
            // with neutral dark grey (0.08 linear, RGB=20). Original procedural
            // was contributing a strong orange cast to every world surface via
            // the horizon=(0.85,0.78,0.65) term; visible as "warm tint
            // dominates" in the raster-vs-RT q3dm11 comparison
            // (docs/2026-06-10-rt-mode-verified.md). 0.08 is low-energy enough
            // that diffuse IBL fill at default `r_pbr_world_ambient_boost=0.42`
            // contributes ~0.034 — lifts pure black without overpowering the
            // BSP lightmap. If shadow side still reads too dark, bump
            // `r_pbr_world_ambient_boost 0.6` at runtime. Real map skyboxes
            // (when env/ assets ship) still load via tryBuildMapSkyboxCube
            // above; this only affects the procedural fallback.
            // 2026-06-10: cube grey driven by `r_pbr_envcube_grey` cvar
            // (default 0.08). The accessor clamps to [0..1]; we then
            // round-and-clamp to UInt8 for the 8-bit cube faces. We
            // remember the float value used (`pbrEnvCubeGreyBuilt`) so
            // the invalidate-on-cvar-change check upstream can compare
            // against the next call and force a rebuild.
            let greyFloat = Q3_PBREnvCubeGrey()
            pbrEnvCubeGreyBuilt = greyFloat
            let greyValue: UInt8 = UInt8(max(0, min(255, Int((greyFloat * 255.0).rounded()))))
            let bytesPerRow = size * 4
            let bytesPerImage = bytesPerRow * size
            var faceBuf = [UInt8](repeating: greyValue, count: bytesPerImage)
            // Alpha channel = 255 (every 4th byte).
            for i in stride(from: 3, to: faceBuf.count, by: 4) {
                faceBuf[i] = 255
            }
            let region = MTLRegionMake2D(0, 0, size, size)
            for face in 0..<6 {
                faceBuf.withUnsafeBytes { rawBuf in
                    cube.replace(region: region,
                                 mipmapLevel: 0,
                                 slice: face,
                                 withBytes: rawBuf.baseAddress!,
                                 bytesPerRow: bytesPerRow,
                                 bytesPerImage: bytesPerImage)
                }
            }

            // Generate mip chain so the fragment can `level(roughness*maxMip)`
            // for the specular IBL pre-filter approximation. Box-filter mips
            // are not a true GGX importance-sampled prefilter, but at 64² with
            // 7 mips they're close enough for viewmodel-scale visual fidelity.
            if let queue = device.makeCommandQueue(),
               let cb = queue.makeCommandBuffer(),
               let blit = cb.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: cube)
                blit.endEncoding()
                cb.commit()
                cb.waitUntilCompleted()
            }
            pbrEnvCube = cube
            pbrEnvCubeAuthoredMapSkybox = false
            // Phase 6 v3 — stamp the procedural sentinel so if the cvar
            // later changes to a real loadable stem, ensurePBREnvCube
            // invalidates and re-tries the map-cube path next call.
            pbrEnvCubeStem = "<procedural>"
            let requestedGrey = Q3_PBREnvCubeGreyRequested()
            NSLog("[Q3-PBR-IBL] procedural envCube ready %dx%dx6 mips=%d requestedGrey=%.3f effectiveGrey=%.3f",
                  size, size, cube.mipmapLevelCount, requestedGrey, greyFloat)
            pbrLog("[Q3-PBR-IBL] procedural envCube ready \(size)x\(size)x6 mips=\(cube.mipmapLevelCount) requestedGrey=\(String(format: "%.3f", requestedGrey)) effectiveGrey=\(String(format: "%.3f", greyFloat))")
            return cube
        }

        func ensurePBREnvCube() -> MTLTexture? {
            let staticCube = ensurePBRStaticEnvCube()
            guard Q3_PBREnvCubeLive() != 0 else { return staticCube }
            // Authored map skybox cubes keep priority over live captures.
            // The legacy stock env/space1 fallback is not map-authored; live
            // capture may replace it while r_pbr_envcube_live is enabled.
            if pbrEnvCubeAuthoredMapSkybox {
                return staticCube
            }
            guard pbrLiveEnvFacesValidMask == Self.livePBREnvCubeCompleteMask,
                  let liveCube = pbrLiveEnvCube else {
                return staticCube
            }
            return liveCube
        }

        private func livePBREnvCubeCamera(origin: SIMD3<Float>, face: Int) -> PortalCamera {
            let forward: SIMD3<Float>
            let upSeed: SIMD3<Float>
            switch face {
            case 0:
                forward = SIMD3<Float>(1, 0, 0)
                upSeed = SIMD3<Float>(0, 0, 1)
            case 1:
                forward = SIMD3<Float>(-1, 0, 0)
                upSeed = SIMD3<Float>(0, 0, 1)
            case 2:
                forward = SIMD3<Float>(0, 1, 0)
                upSeed = SIMD3<Float>(0, 0, 1)
            case 3:
                forward = SIMD3<Float>(0, -1, 0)
                upSeed = SIMD3<Float>(0, 0, 1)
            case 4:
                forward = SIMD3<Float>(0, 0, 1)
                upSeed = SIMD3<Float>(0, -1, 0)
            default:
                forward = SIMD3<Float>(0, 0, -1)
                upSeed = SIMD3<Float>(0, 1, 0)
            }
            let left = simd_normalize(simd_cross(upSeed, forward))
            let up = simd_normalize(simd_cross(forward, left))
            return PortalCamera(fovX: 90.0,
                                fovY: 90.0,
                                origin: origin,
                                axis0: forward,
                                axis1: left,
                                axis2: up)
        }

        private func ensureLivePBREnvCubeTargets(device: MTLDevice,
                                                 generation: UInt32) -> (color: MTLTexture, depth: MTLTexture)? {
            let size = Self.livePBREnvCubeSize
            if pbrLiveEnvCubeGeneration == generation,
               let color = pbrLiveEnvCube,
               let depth = pbrLiveEnvDepthTexture,
               color.width == size,
               color.height == size,
               depth.width == size,
               depth.height == size {
                return (color, depth)
            }

            if pbrLiveEnvCubeGeneration != 0, pbrLiveEnvCubeGeneration != generation {
                pbrLog("[Q3-PBR-IBL] live envcube reinit generation=\(pbrLiveEnvCubeGeneration)->\(generation)")
            }

            let colorDesc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .bgra8Unorm,
                                                                       size: size,
                                                                       mipmapped: true)
            colorDesc.usage = [.renderTarget, .shaderRead]
            colorDesc.storageMode = .private
            guard let color = device.makeTexture(descriptor: colorDesc) else {
                pbrLog("[Q3-PBR-IBL] live envcube alloc FAILED size=\(size)")
                return nil
            }
            color.label = "Q3.pbr.envcube.live"

            let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                     width: size,
                                                                     height: size,
                                                                     mipmapped: false)
            depthDesc.usage = [.renderTarget]
            depthDesc.storageMode = .private
            guard let depth = device.makeTexture(descriptor: depthDesc) else {
                pbrLog("[Q3-PBR-IBL] live envcube depth alloc FAILED size=\(size)")
                return nil
            }
            depth.label = "Q3.pbr.envcube.live.depth"

            pbrLiveEnvCube = color
            pbrLiveEnvDepthTexture = depth
            pbrLiveEnvCubeGeneration = generation
            pbrLiveEnvFacesValidMask = 0
            pbrLiveEnvNextFace = 0
            pbrLiveEnvFrameCounter = 0
            pbrLiveEnvLoggedActive = false
            pbrLiveEnvLastProbeRadius = 0
            pbrLiveEnvLastProbeDrawCount = 0
            pbrLiveEnvLastBatchCount = 0
            pbrLiveEnvLastBatchIndexCount = 0
            return (color, depth)
        }

        @MainActor
        private func updateLivePBREnvCube(commandBuffer: MTLCommandBuffer,
                                          device: MTLDevice,
                                          snapshot: Q3MetalFrameSnapshot,
                                          sceneView: Q3MetalSceneView,
                                          worldVertexBuffer: MTLBuffer,
                                          worldIndexBuffer: MTLBuffer,
                                          frameSlot: Int) -> Int? {
            guard Q3_PBREnvCubeLive() != 0,
                  snapshot.worldCommandCount > 0,
                  Q3MetalRenderer_IsWorldLoaded() != 0,
                  let worldPipelineState,
                  let worldFilterPipelineState,
                  let worldDrawsPointer = Q3MetalRenderer_GetWorldAllDrawCommands() else {
                return nil
            }

            let staticCube = ensurePBRStaticEnvCube()
            // Authored skybox env assets, when available, are already the best
            // IBL source. Live capture replaces only the non-map fallback
            // cases (procedural grey or stock env/space1 fallback).
            if pbrEnvCubeAuthoredMapSkybox { return nil }
            guard let fallbackEnvCube = staticCube,
                  let targets = ensureLivePBREnvCubeTargets(device: device,
                                                            generation: snapshot.worldGeneration) else {
                return nil
            }

            let drawCount = Int(Q3MetalRenderer_GetWorldAllDrawCommandCount())
            guard drawCount > 0 else { return nil }

            let bootstrapping = pbrLiveEnvFacesValidMask != Self.livePBREnvCubeCompleteMask
            pbrLiveEnvFrameCounter &+= 1
            if !bootstrapping && (pbrLiveEnvFrameCounter % Self.livePBREnvCubeRefreshInterval) != 0 {
                return nil
            }

            let face = max(0, min(5, pbrLiveEnvNextFace))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = targets.color
            pass.colorAttachments[0].slice = face
            pass.colorAttachments[0].level = 0
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(snapshot.clearColor.0),
                                                                 green: Double(snapshot.clearColor.1),
                                                                 blue: Double(snapshot.clearColor.2),
                                                                 alpha: 1.0)
            pass.depthAttachment.texture = targets.depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            pass.depthAttachment.clearDepth = 1.0

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            encoder.label = "Q3.pbr.envcube.live.face\(face)"
            let size = Self.livePBREnvCubeSize
            encoder.setViewport(MTLViewport(originX: 0,
                                            originY: 0,
                                            width: Double(size),
                                            height: Double(size),
                                            znear: 0,
                                            zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: size, height: size))
            encoder.setFrontFacing(.clockwise)
            encoder.setVertexBuffer(worldVertexBuffer, offset: 0, index: 0)

            let origin = SIMD3<Float>(sceneView.viewOrigin.0,
                                      sceneView.viewOrigin.1,
                                      sceneView.viewOrigin.2)
            let camera = livePBREnvCubeCamera(origin: origin, face: face)
            var worldUniforms = makeWorldUniforms(camera: camera, device: device)
            encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
            encoder.setFragmentSamplerState(worldSamplerState, index: 0)
            var lastWorldSamplerWasClamp: Bool? = false
            encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
            encoder.setFragmentTexture(fallbackEnvCube, index: 3)
            encoder.setFragmentTexture(pbrFlatNormalDefault(), index: 2)
            encoder.setFragmentTexture(pbrRoughnessDefault(), index: 4)
            encoder.setFragmentTexture(pbrMetallicDefault(), index: 5)
            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 6)
            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)
            encoder.setFragmentTexture(nil, index: 8)
            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 9)
            Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: device, index: 2, extra: currentBakedDlights())

            let skyFlagBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_SKY)
            let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
            let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
            let envCaptureSkipMask = fogOnlyBit | UInt32(1 << 6)
            let combinedLightmapBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_COMBINED_LIGHTMAP)
            let timeSeconds = snapshot.shaderTime
            var pbrWorldParams = SIMD4<Float>(0, 0, 0, 0)
            encoder.setFragmentBytes(&pbrWorldParams, length: 16, index: 3)

            var envWorldBatches = UnsafeBufferPointer<Q3MetalWorldBatchCmd>(start: nil, count: 0)
            var envWorldBatchIndexBuffer: MTLBuffer?
            let envProbeRadius = Q3_PBREnvCubeProbeRadius()
            var envBatchCount = Int(Q3MetalRenderer_BuildWorldProbeBatches(origin.x,
                                                                           origin.y,
                                                                           origin.z,
                                                                           envProbeRadius,
                                                                           (1 << 0) | (1 << 1)))
            var envProbeDrawCount = Int(Q3MetalRenderer_GetWorldProbeDrawCount())
            var envUsingFullWorldFallback = false
            if envBatchCount == 0 || envProbeDrawCount == 0 {
                // Safety fallback: preserve the Stage63 batched full-world
                // path if the probe cull cannot produce a valid draw set.
                envBatchCount = Int(Q3MetalRenderer_BuildWorldAllBatches((1 << 0) | (1 << 1)))
                envProbeDrawCount = drawCount
                envUsingFullWorldFallback = true
            }
            let envDrawsPointer: UnsafePointer<Q3MetalWorldDrawCmd>
            if envUsingFullWorldFallback {
                envDrawsPointer = worldDrawsPointer
            } else {
                envDrawsPointer = Q3MetalRenderer_GetWorldProbeDrawCommands() ?? worldDrawsPointer
            }
            let envDrawCount = max(0, envProbeDrawCount)
            let worldDraws = UnsafeBufferPointer(start: envDrawsPointer,
                                                 count: envDrawCount)
            let envBatchIndexCount = Int(Q3MetalRenderer_GetWorldBatchIndexCount())
            pbrLiveEnvLastProbeRadius = envProbeRadius
            pbrLiveEnvLastProbeDrawCount = envProbeDrawCount
            pbrLiveEnvLastBatchCount = envBatchCount
            pbrLiveEnvLastBatchIndexCount = envBatchIndexCount
            if envBatchCount > 0,
               envBatchIndexCount > 0,
               let cBatchPointer = Q3MetalRenderer_GetWorldBatches(),
               let cBatchIndexPointer = Q3MetalRenderer_GetWorldBatchIndices(),
               let batchBuffer = ensureLivePBREnvBatchIndexBuffer(device: device,
                                                                  indexCount: envBatchIndexCount,
                                                                  slot: frameSlot) {
                memcpy(batchBuffer.contents(),
                       cBatchIndexPointer,
                       envBatchIndexCount * MemoryLayout<UInt32>.stride)
                envWorldBatches = UnsafeBufferPointer(start: cBatchPointer, count: envBatchCount)
                envWorldBatchIndexBuffer = batchBuffer
            }

            func encodeEnvSkyDraw(_ draw: Q3MetalWorldDrawCmd) {
                guard let skyPipelineState,
                      let skyDepthStencilState else { return }
                let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                guard stageCount > 0 else { return }
                let stage = Self.worldStage(draw, 0)
                guard Self.worldBlendClass(for: stage) == 0,
                      let skyTexture = texture(for: stage.textureHandle, device: device) else { return }
                encoder.setRenderPipelineState(skyPipelineState)
                encoder.setDepthStencilState(skyDepthStencilState)
                encoder.setCullMode(Self.metalCullMode(for: stage.cullMode))
                var skyUniforms = makeWorldDrawUniforms(draw: draw,
                                                        stage: stage,
                                                        timeSeconds: timeSeconds,
                                                        combinedLightmapBit: combinedLightmapBit,
                                                        forcePortalSample: false,
                                                        renderSize: SIMD2<Float>(0, 0))
                skyUniforms.debugMode = 0
                skyUniforms.forceWhiteVertColor = 0
                skyUniforms.alphaTestThreshold = 0
                setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                           lastWasClamp: &lastWorldSamplerWasClamp)
                encoder.setFragmentTexture(skyTexture, index: 0)
                encoder.setFragmentBytes(&skyUniforms,
                                         length: MemoryLayout<WorldDrawUniforms>.stride,
                                         index: 0)
                encoder.setVertexBytes(&skyUniforms,
                                       length: MemoryLayout<WorldDrawUniforms>.stride,
                                       index: 2)
                encoder.drawIndexedPrimitives(type: .triangle,
                                              indexCount: Int(draw.indexCount),
                                              indexType: .uint32,
                                              indexBuffer: worldIndexBuffer,
                                              indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
            }

            func encodeEnvNormalDraw(_ draw: Q3MetalWorldDrawCmd,
                                     _ stage: Q3MetalWorldStage,
                                     _ worldPass: Int,
                                     _ activeIndexBuffer: MTLBuffer,
                                     _ activeIndexOffset: Int,
                                     _ activeIndexCount: Int) {
                guard draw.indexCount > 0,
                      activeIndexCount > 0,
                      (draw.flags & (envCaptureSkipMask | skyFlagBit)) == 0,
                      Self.worldRenderPass(for: stage) == worldPass,
                      let baseTexture = texture(for: stage.textureHandle, device: device),
                      let lightmapTexture = texture(for: draw.lightmapTextureHandle, device: device) else {
                    return
                }

                if worldPass == 1 {
                    encoder.setRenderPipelineState(worldFilterPipelineState)
                    encoder.setDepthStencilState(ensuredDepthStencilState(additiveDepthStencilState, device: device))
                } else {
                    encoder.setRenderPipelineState(worldPipelineState)
                    encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: device))
                }
                encoder.setCullMode(Self.metalCullMode(for: stage.cullMode))
                setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                           lastWasClamp: &lastWorldSamplerWasClamp)
                encoder.setFragmentTexture(baseTexture, index: 0)
                encoder.setFragmentTexture(lightmapTexture, index: 1)

                var drawUniforms = makeWorldDrawUniforms(draw: draw,
                                                          stage: stage,
                                                          timeSeconds: timeSeconds,
                                                          combinedLightmapBit: combinedLightmapBit,
                                                          forcePortalSample: false,
                                                          renderSize: SIMD2<Float>(0, 0))
                drawUniforms.debugMode = 0
                drawUniforms.emissiveParams = SIMD4<Float>(1, 1, 1, 0)
                drawUniforms.parallaxParams = SIMD4<Float>(0, 0, 0, 0)
                encoder.setFragmentBytes(&drawUniforms,
                                         length: MemoryLayout<WorldDrawUniforms>.stride,
                                         index: 0)
                encoder.setVertexBytes(&drawUniforms,
                                       length: MemoryLayout<WorldDrawUniforms>.stride,
                                       index: 2)
                encoder.drawIndexedPrimitives(type: .triangle,
                                              indexCount: activeIndexCount,
                                              indexType: .uint32,
                                              indexBuffer: activeIndexBuffer,
                                              indexBufferOffset: activeIndexOffset)
            }

            for worldPass in [0, 1] {
                if worldPass == 0 {
                    for draw in worldDraws where draw.indexCount > 0 &&
                        (draw.flags & skyFlagBit) != 0 &&
                        (draw.flags & envCaptureSkipMask) == 0 {
                        encodeEnvSkyDraw(draw)
                    }
                }

                if let envWorldBatchIndexBuffer {
                    for batch in envWorldBatches where Int(batch.renderPass) == worldPass && batch.indexCount > 0 {
                        let stageIndex = Int(batch.stageIndex)
                        guard stageIndex >= 0,
                              stageIndex < min(Int(batch.draw.stageCount), Int(Q3_METAL_MAX_STAGES)) else {
                            continue
                        }
                        let stage = Self.worldStage(batch.draw, stageIndex)
                        encodeEnvNormalDraw(batch.draw,
                                            stage,
                                            worldPass,
                                            envWorldBatchIndexBuffer,
                                            Int(batch.firstIndex) * MemoryLayout<UInt32>.stride,
                                            Int(batch.indexCount))
                    }
                    continue
                }

                for draw in worldDraws {
                    guard draw.indexCount > 0,
                          (draw.flags & (fogOnlyBit | portalBit)) == 0 else {
                        continue
                    }

                    if (draw.flags & skyFlagBit) != 0 {
                        if worldPass == 0 {
                            encodeEnvSkyDraw(draw)
                        }
                        continue
                    }

                    let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                    guard stageCount > 0 else { continue }
                    for stageIndex in 0..<stageCount {
                        let stage = Self.worldStage(draw, stageIndex)
                        encodeEnvNormalDraw(draw,
                                            stage,
                                            worldPass,
                                            worldIndexBuffer,
                                            Int(draw.firstIndex) * MemoryLayout<UInt32>.stride,
                                            Int(draw.indexCount))
                    }
                }
            }
            encoder.endEncoding()

            if let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.label = "Q3.pbr.envcube.live.mips"
                blit.generateMipmaps(for: targets.color)
                blit.endEncoding()
            }

            pbrLiveEnvFacesValidMask |= UInt8(1 << face)
            pbrLiveEnvNextFace = (face + 1) % 6
            if pbrLiveEnvFacesValidMask == Self.livePBREnvCubeCompleteMask,
               !pbrLiveEnvLoggedActive {
                pbrLiveEnvLoggedActive = true
                let radiusText = String(format: "%.0f", pbrLiveEnvLastProbeRadius)
                let msg = "[Q3-PBR-IBL] live envcube active size=\(size)x\(size) refresh=bootstrap-6faces-then-one-face-every-\(Self.livePBREnvCubeRefreshInterval)-frames probe=pvs+radius radius=\(radiusText) lastDraws=\(pbrLiveEnvLastProbeDrawCount) lastBatches=\(pbrLiveEnvLastBatchCount) lastIndices=\(pbrLiveEnvLastBatchIndexCount)"
                print(msg)
                pbrLog(msg)
            }
            return face
        }

        /// Phase 6 — env-cube sampler. Always `.clampToEdge` on all axes to
        /// prevent seam artefacts at cube face boundaries (same class of fix
        /// as Q2's sky-seam `.repeat` → `.clampToEdge` switch from ffeb197).
        /// Trilinear filtering across mips for smooth roughness transitions.
        private func ensurePBREnvSampler() -> MTLSamplerState? {
            if let s = pbrEnvSampler { return s }
            guard let device = self.commandQueue?.device else { return nil }
            let d = MTLSamplerDescriptor()
            d.minFilter = .linear
            d.magFilter = .linear
            d.mipFilter = .linear
            d.sAddressMode = .clampToEdge
            d.tAddressMode = .clampToEdge
            d.rAddressMode = .clampToEdge
            d.maxAnisotropy = 1
            d.label = "Q3.pbr.env.sampler"
            pbrEnvSampler = device.makeSamplerState(descriptor: d)
            return pbrEnvSampler
        }

        /// Phase 6+ extension — 1×1 R8Unorm constant-value texture builder.
        /// Shared helper for roughness + metallic fallback textures. Stores
        /// `value` clamped to [0, 1] as a single byte; MSL samples `.r` and
        /// gets the same scalar regardless of which texel it picks.
        private func makeConstantR8Texture(value: Float, label: String) -> MTLTexture? {
            guard let device = self.commandQueue?.device else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm,
                width: 1, height: 1, mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = label
            var byte: UInt8 = UInt8(max(0, min(255, Int((value.isFinite ? value : 0.0) * 255.0))))
            let region = MTLRegionMake2D(0, 0, 1, 1)
            withUnsafePointer(to: &byte) { ptr in
                tex.replace(region: region, mipmapLevel: 0,
                            withBytes: UnsafeRawPointer(ptr),
                            bytesPerRow: 1)
            }
            return tex
        }

        /// 1×1 flat tangent-space normal (R=128, G=128, B=255, A=255 ≈
        /// (0, 0, 1)). Bound at fragment slot 1 on entity draws when no
        /// per-material normal is available, to satisfy the Q3.entity
        /// pipeline shader's `normalTexture` argument. Without this fallback
        /// Metal's API validation flagged a "missing fragment texture at
        /// index 1" warning on 57 entity draws/frame, and the fragment was
        /// reading from undefined GPU memory for tcGen-environment health
        /// pickups / quad shells / chrome FX. The MSL shader still does
        /// `is_null_texture(normalMap)` checks in some paths — this default
        /// is a no-op for those (perturbation magnitude 0 from a flat
        /// normal) while keeping the binding valid for the unprotected
        /// codepath.
        private var pbrFlatNormalDefaultTex: MTLTexture?
        private var pbrFlatNormalDefaultAttempted = false
        func pbrFlatNormalDefault() -> MTLTexture? {
            if let t = pbrFlatNormalDefaultTex { return t }
            if pbrFlatNormalDefaultAttempted { return nil }
            pbrFlatNormalDefaultAttempted = true
            guard let device = self.commandQueue?.device else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: 1, height: 1, mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = "Q3.pbr.normal.flat_default"
            let pixel: [UInt8] = [128, 128, 255, 255]
            pixel.withUnsafeBytes { bytes in
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1),
                            mipmapLevel: 0,
                            withBytes: bytes.baseAddress!,
                            bytesPerRow: 4)
            }
            pbrFlatNormalDefaultTex = tex
            pbrLog("[Q3-PBR-SWIFT] flat-normal default 1x1=(128,128,255) ready")
            return tex
        }

        /// Phase 6+ — default roughness constant (0.55). Lazy-built on first
        /// request; shared across every weapon falling back from no-explicit-
        /// roughness-DDS. Matches the pre-Phase 6 in-MSL default literal so
        /// the GGX peak width stays unchanged for weapons that DID NOT have
        /// explicit textures before this extension.
        func pbrRoughnessDefault() -> MTLTexture? {
            if let t = pbrRoughnessDefaultTex { return t }
            if pbrRoughnessDefaultAttempted { return nil }
            pbrRoughnessDefaultAttempted = true
            let tex = makeConstantR8Texture(value: 0.55, label: "Q3.pbr.roughness.default_0p55")
            pbrRoughnessDefaultTex = tex
            if tex != nil {
                pbrLog("[Q3-PBR-SWIFT] roughness default 1x1=0.55 ready")
            } else {
                pbrLog("[Q3-PBR-SWIFT] roughness default alloc FAILED")
            }
            return tex
        }

        /// Phase 6+ — default metallic constant (0.50). Partial-metal value
        /// reads as "weathered steel": F0 lerps halfway between dielectric
        /// 0.04 and base.rgb, giving the rocket-style tinted highlight + half
        /// diffuse contribution. Same value as the previous in-MSL default.
        func pbrMetallicDefault() -> MTLTexture? {
            if let t = pbrMetallicDefaultTex { return t }
            if pbrMetallicDefaultAttempted { return nil }
            pbrMetallicDefaultAttempted = true
            let tex = makeConstantR8Texture(value: 0.50, label: "Q3.pbr.metallic.default_0p50")
            pbrMetallicDefaultTex = tex
            if tex != nil {
                pbrLog("[Q3-PBR-SWIFT] metallic default 1x1=0.50 ready")
            } else {
                pbrLog("[Q3-PBR-SWIFT] metallic default alloc FAILED")
            }
            return tex
        }

        /// Phase 4 — lazy-load roughness map. Single-channel (R) data:
        /// 0=mirror polish, 1=fully matte. Like normals, must NOT be
        /// sRGB (linear scalar data, not gamma-encoded color).
        ///
        /// Phase 6+ extension: when the material has albedo or normal but
        /// no explicit roughness DDS, return the 1×1 R8 constant fallback
        /// (`pbrRoughnessDefault`, value 0.55) so the MSL `hasFullPBR`
        /// check evaluates true and the weapon enters the Cook-Torrance +
        /// IBL block. Brings shotgun/lightning/railgun/grenade/BFG up to
        /// the same shading path as the rocket.
        private func pbrRoughnessTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            if let cached = pbrRoughnessCache[handle] { return cached }
            if pbrRoughnessTried.contains(handle) { return nil }
            pbrRoughnessTried.insert(handle)
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else { return nil }
            let mat = matPtr.pointee
            if let rCStr = mat.roughness {
                let path = String(cString: rCStr)
                if let loader = pbrTextureLoader {
                    pbrLog("[Q3-PBR-SWIFT] trying-roughness handle=\(handle) path=\(path)")
                    let url = URL(fileURLWithPath: path)
                    let opts: [MTKTextureLoader.Option: Any] = [
                        .SRGB:                NSNumber(value: false),
                        .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                        .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                        .generateMipmaps:     NSNumber(value: false),
                    ]
                    do {
                        let tex = try loadBudgetedPBRTexture(loader: loader,
                                                             url: url,
                                                             options: opts,
                                                             handle: handle,
                                                             kind: .roughness,
                                                             label: "Q3.pbr.roughness.h\(handle)",
                                                             srgb: false)
                        pbrRoughnessCache[handle] = tex
                        pbrRoughnessAuthoredLoaded.insert(handle)
                        pbrLog("[Q3-PBR-SWIFT] loaded roughness handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                        return tex
                    } catch {
                        pbrLog("[Q3-PBR-SWIFT] roughness DDS load FAILED handle=\(handle) err=\(error.localizedDescription) — will try default fallback")
                        // fall through to default fallback below
                    }
                }
            }
            // No explicit roughness map (or load failed) — fall back to the
            // 1×1 R8 default constant when the material has any other PBR
            // slot. This is the Phase 6+ coverage extension for the lower-
            // tier weapons.
            if mat.roughness_constant >= 0.0 {
                let v = max(0.0, min(1.0, mat.roughness_constant))
                if let tex = makeConstantR8Texture(value: v, label: "Q3.pbr.roughness.const_\(v).h\(handle)") {
                    pbrRoughnessCache[handle] = tex
                    pbrLog("[Q3-PBR-SWIFT] roughness CONSTANT fallback handle=\(handle) value=\(v)")
                    return tex
                }
            }
            if mat.albedo != nil || mat.normal != nil {
                if let fallback = pbrRoughnessDefault() {
                    pbrRoughnessCache[handle] = fallback
                    pbrLog("[Q3-PBR-SWIFT] roughness DEFAULT fallback handle=\(handle) value=0.55")
                    return fallback
                }
            }
            return nil
        }

        /// Phase 4 — lazy-load metallic map. Single-channel (R): 0=plastic
        /// dielectric reflects ~4% incoming light at normal incidence,
        /// 1=metal reflects ~100% TINTED by the base color (gold reflects
        /// gold, copper reflects copper). Required for Schlick Fresnel
        /// F0 lerp in the Cook-Torrance BRDF.
        ///
        /// Phase 6+ extension: see pbrRoughnessTexture(for:) comment — same
        /// fallback policy with `pbrMetallicDefault` (value 0.50).
        private func pbrMetallicTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            if let cached = pbrMetallicCache[handle] { return cached }
            if pbrMetallicTried.contains(handle) { return nil }
            pbrMetallicTried.insert(handle)
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else { return nil }
            let mat = matPtr.pointee
            if let mCStr = mat.metallic {
                let path = String(cString: mCStr)
                if let loader = pbrTextureLoader {
                    pbrLog("[Q3-PBR-SWIFT] trying-metallic handle=\(handle) path=\(path)")
                    let url = URL(fileURLWithPath: path)
                    let opts: [MTKTextureLoader.Option: Any] = [
                        .SRGB:                NSNumber(value: false),
                        .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                        .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                        .generateMipmaps:     NSNumber(value: false),
                    ]
                    do {
                        let tex = try loadBudgetedPBRTexture(loader: loader,
                                                            url: url,
                                                            options: opts,
                                                            handle: handle,
                                                            kind: .metallic,
                                                            label: "Q3.pbr.metallic.h\(handle)",
                                                            srgb: false)
                        pbrMetallicCache[handle] = tex
                        pbrMetallicAuthoredLoaded.insert(handle)
                        pbrLog("[Q3-PBR-SWIFT] loaded metallic handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                        return tex
                    } catch {
                        pbrLog("[Q3-PBR-SWIFT] metallic DDS load FAILED handle=\(handle) err=\(error.localizedDescription) — will try default fallback")
                        // fall through to default fallback below
                    }
                }
            }
            // Phase 6+ default fallback (see pbrRoughnessTexture comment).
            if mat.metallic_constant >= 0.0 {
                let v = max(0.0, min(1.0, mat.metallic_constant))
                if let tex = makeConstantR8Texture(value: v, label: "Q3.pbr.metallic.const_\(v).h\(handle)") {
                    pbrMetallicCache[handle] = tex
                    pbrLog("[Q3-PBR-SWIFT] metallic CONSTANT fallback handle=\(handle) value=\(v)")
                    return tex
                }
            }
            if mat.albedo != nil || mat.normal != nil {
                if let fallback = pbrMetallicDefault() {
                    pbrMetallicCache[handle] = fallback
                    pbrLog("[Q3-PBR-SWIFT] metallic DEFAULT fallback handle=\(handle) value=0.50")
                    return fallback
                }
            }
            return nil
        }

        /// Authored-only scalar map accessors for the RT texture table.
        /// `pbrRoughnessTexture` / `pbrMetallicTexture` may legally return
        /// constant fallback textures for raster/entity shading. RT Stage77
        /// needs a sentinel: sample a map only when Remix authored one and it
        /// actually loaded; otherwise keep `materialParams.z/.w` scalars.
        func pbrAuthoredRoughnessTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle),
                  Self.hasNonEmptyPBRPath(matPtr.pointee.roughness) else {
                return nil
            }
            _ = pbrRoughnessTexture(for: handle)
            guard pbrRoughnessAuthoredLoaded.contains(handle) else { return nil }
            return pbrRoughnessCache[handle]
        }

        func pbrAuthoredMetallicTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle),
                  Self.hasNonEmptyPBRPath(matPtr.pointee.metallic) else {
                return nil
            }
            _ = pbrMetallicTexture(for: handle)
            guard pbrMetallicAuthoredLoaded.contains(handle) else { return nil }
            return pbrMetallicCache[handle]
        }

        // MARK: - Emissive

        /// 1×1 RGBA8 (0,0,0,255) zero-emission default. Sampled as (0,0,0,1)
        /// → emissive contribution = 0 (vector add no-op). Bound at fragment
        /// slot 6 on every world/entity draw so the Q3.world / Q3.entity
        /// pipelines never see a nil `emissiveTexture` arg.
        private var pbrEmissiveDefaultTex: MTLTexture?
        private var pbrEmissiveDefaultAttempted = false
        func pbrEmissiveDefault() -> MTLTexture? {
            if let t = pbrEmissiveDefaultTex { return t }
            if pbrEmissiveDefaultAttempted { return nil }
            pbrEmissiveDefaultAttempted = true
            guard let device = self.commandQueue?.device else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: 1, height: 1, mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = "Q3.pbr.emissive.default_zero"
            let pixel: [UInt8] = [0, 0, 0, 255]
            pixel.withUnsafeBytes { bytes in
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1),
                            mipmapLevel: 0,
                            withBytes: bytes.baseAddress!,
                            bytesPerRow: 4)
            }
            pbrEmissiveDefaultTex = tex
            pbrLog("[Q3-PBR-SWIFT] emissive default 1x1=(0,0,0) ready")
            return tex
        }

        /// Handle-keyed emissive DDS loader mirroring normal/roughness/
        /// metallic. RTX-Remix ingested emissive textures live in
        /// `assets/ingested/<HASH>_emissive*.e.rtex.dds`. 122 such files
        /// ship today; before this loader was wired, none of them were
        /// reaching the GPU. Returns nil when the material has no emissive
        /// DDS — the caller (bind site) falls back to `pbrEmissiveDefault()`
        /// (1×1 black) so the pipeline slot stays valid.
        private var pbrEmissiveCache: [UInt32: MTLTexture] = [:]
        private var pbrEmissiveTried: Set<UInt32> = []
        private var pbrEmissiveAverageCache: [UInt32: SIMD3<Float>] = [:]
        private var pbrEmissiveAverageTried: Set<UInt32> = []

        static func isCanonicalEmissivePath(_ path: String) -> Bool {
            let lower = path.lowercased()
            return lower.contains("emissive") || lower.hasSuffix(".e.rtex.dds")
        }

        /// Downsampled CPU average of the authored emissive DDS. ImageIO can
        /// decode the Remix BC7/DX10 DDS files that Metal samples. The result is
        /// used only for the Stage24 area-light importance/radiance estimate;
        /// map-backed lights still sample the real emissive texture in-kernel at
        /// the chosen triangle UV, so sparse masks remain sparse.
        func pbrEmissiveAverage(for handle: UInt32) -> SIMD3<Float>? {
            guard pbrMaterialsEnabled else { return nil }
            if let cached = pbrEmissiveAverageCache[handle] { return cached }
            if pbrEmissiveAverageTried.contains(handle) { return nil }
            pbrEmissiveAverageTried.insert(handle)

            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else { return nil }
            let mat = matPtr.pointee
            guard let eCStr = mat.emissive else { return nil }
            let path = String(cString: eCStr)
            guard Self.isCanonicalEmissivePath(path) else { return nil }

            let url = URL(fileURLWithPath: path) as CFURL
            guard let source = CGImageSourceCreateWithURL(url, [
                kCGImageSourceShouldCache: false
            ] as CFDictionary) else { return nil }

            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
                kCGImageSourceShouldCache: false
            ]
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) ??
                        CGImageSourceCreateImageAtIndex(source, 0, [
                            kCGImageSourceShouldCache: false
                        ] as CFDictionary)
            guard let image else { return nil }

            let width = max(1, image.width)
            let height = max(1, image.height)
            let bytesPerPixel = 4
            let bytesPerRow = width * bytesPerPixel
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
            let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(data: base,
                                          width: width,
                                          height: height,
                                          bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                                      CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drew else { return nil }

            @inline(__always)
            func srgbToLinear(_ v: Float) -> Float {
                if v <= 0.04045 { return v / 12.92 }
                return pow((v + 0.055) / 1.055, 2.4)
            }

            var sum = SIMD3<Float>(0, 0, 0)
            var count: Float = 0
            for i in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
                let r = srgbToLinear(Float(pixels[i + 0]) / 255.0)
                let g = srgbToLinear(Float(pixels[i + 1]) / 255.0)
                let b = srgbToLinear(Float(pixels[i + 2]) / 255.0)
                sum += SIMD3<Float>(r, g, b)
                count += 1
            }
            guard count > 0 else { return nil }
            let avg = sum / count
            pbrEmissiveAverageCache[handle] = avg
            return avg
        }

        func pbrEmissiveTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            if let cached = pbrEmissiveCache[handle] { return cached }
            if pbrEmissiveTried.contains(handle) { return nil }
            pbrEmissiveTried.insert(handle)
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else { return nil }
            let mat = matPtr.pointee
            guard let eCStr = mat.emissive else { return nil }
            let path = String(cString: eCStr)
            // Data-quality guard: materials.json has ~85 entries (audited
            // 2026-06-09) whose `emissive` field points at the material's
            // own albedo/normal/etc. DDS rather than an `*_emissive*` file.
            // Loading those as emissive multiplies the albedo image into
            // the glow term and blows surfaces out. C-side parser +
            // inheritance are correct — this is a JSON authoring slip.
            // Filter at the load boundary: accept only paths containing
            // "emissive" OR ending in the canonical `.e.rtex.dds` suffix.
            if !Self.isCanonicalEmissivePath(path) {
                pbrLog("[Q3-PBR-SWIFT] suspicious emissive path handle=\(handle) path=\(path) reason=not_emissive_or_.e.rtex.dds — skipping load (default zero will bind)")
                pbrEmissiveTried.insert(handle)
                return nil
            }
            guard let loader = pbrTextureLoader else { return nil }
            pbrLog("[Q3-PBR-SWIFT] trying-emissive handle=\(handle) path=\(path)")
            let url = URL(fileURLWithPath: path)
            // SRGB=true: emissive textures encode color in sRGB. Mipmaps off
            // (DDS ships its own) and private storage matches the other
            // PBR loaders. textureUsage shaderRead only.
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: true),
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: url,
                                                     options: opts,
                                                     handle: handle,
                                                     kind: .emissive,
                                                     label: "Q3.pbr.emissive.h\(handle)",
                                                     srgb: true)
                pbrEmissiveCache[handle] = tex
                pbrLog("[Q3-PBR-SWIFT] loaded emissive handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                return tex
            } catch {
                pbrLog("[Q3-PBR-SWIFT] emissive DDS load FAILED handle=\(handle) err=\(error.localizedDescription) path=\(path)")
                return nil
            }
        }

        /// Height (parallax) map loader — mirrors pbrEmissiveTexture.
        /// Returns nil when the material ships no height DDS; callers bind
        /// pbrEmissiveDefault() (1×1 black ⇒ flat) and leave
        /// parallaxParams.x at 0 so the MSL parallax block is skipped.
        var pbrHeightCache: [UInt32: MTLTexture] = [:]
        private var pbrHeightTried: Set<UInt32> = []
        func pbrHeightTexture(for handle: UInt32) -> MTLTexture? {
            guard pbrMaterialsEnabled else { return nil }
            guard !pbrAtlasRequiresClassicFallback(handle) else { return nil }
            if let cached = pbrHeightCache[handle] { return cached }
            if pbrHeightTried.contains(handle) { return nil }
            pbrHeightTried.insert(handle)
            guard let matPtr = Q3MetalRenderer_GetPBRMaterial(handle) else { return nil }
            let mat = matPtr.pointee
            guard let hCStr = mat.height else { return nil }
            let path = String(cString: hCStr)
            let lower = path.lowercased()
            // Canonical-path guard, same rationale as emissive: only accept
            // real height channels (`*_height*` / `.h.rtex.dds`).
            guard lower.contains("height") || lower.hasSuffix(".h.rtex.dds") else {
                pbrLog("[Q3-PBR-SWIFT] suspicious height path handle=\(handle) path=\(path) — skipping")
                return nil
            }
            guard let loader = pbrTextureLoader else { return nil }
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: false),   // height is linear data
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: URL(fileURLWithPath: path),
                                                     options: opts,
                                                     handle: handle,
                                                     kind: .height,
                                                     label: "Q3.pbr.height.h\(handle)",
                                                     srgb: false)
                pbrHeightCache[handle] = tex
                pbrLog("[Q3-PBR-SWIFT] loaded height handle=\(handle) size=\(tex.width)x\(tex.height) path=\(path)")
                return tex
            } catch {
                pbrLog("[Q3-PBR-SWIFT] height DDS load FAILED handle=\(handle) err=\(error.localizedDescription) path=\(path)")
                return nil
            }
        }

        private var loggedParallaxHandles: Set<UInt32> = []
        private func logParallaxBind(handle: UInt32,
                                     stage: Q3MetalWorldStage,
                                     selection: WorldTextureSelection,
                                     heightTex: MTLTexture?,
                                     scale: Float,
                                     site: String) {
            guard loggedParallaxHandles.insert(handle).inserted else { return }
            let name = textureNameForLog(handle)
            let heightState = (heightTex == nil) ? "nil" : "yes"
            pbrLog("[Q3-PARALLAX] site=\(site) handle=\(handle) name='\(name)' useWorldPBR=\(selection.useWorldPBR ? 1 : 0) heightTex=\(heightState) scale=\(scale) tcGen=\(stage.tcGen) blendMode=\(stage.blendMode) classicFX=\(selection.classicFX ? 1 : 0)")
        }

        /// Pack (color_r, color_g, color_b, intensity) for the MSL fragment.
        /// Returns (1,1,1, intensity) when the material doesn't ship its
        /// own color tint, so the MSL multiply is a no-op against the
        /// sampled emissive texel. When the material has no emissive at
        /// all (default texture bound), intensity stays 0 → no contribution.
        ///
        /// Emits a one-shot `emissive-params` diag per handle with non-NULL
        /// emissive path so we can correlate "should glow" surfaces back to
        /// their intensity / color tint. Useful when a known-emissive
        /// surface isn't glowing — the log will show whether intensity is
        /// 0 (data issue) or the texture is just missing.
        private var loggedEmissiveParamHandles: Set<UInt32> = []
        private var loggedHighEmissiveParamHandles: Set<UInt32> = []
        private func emissiveParamsForPBRMaterial(handle: UInt32) -> SIMD4<Float> {
            guard let mat = pbrMaterialInfo(for: handle) else {
                return SIMD4(1, 1, 1, 0)
            }
            let hasEmissive = (mat.emissive != nil)
            // 2026-06-10: ceiling is now tunable via `r_pbr_emissive_intensity_max`
            // cvar (default 3.0). Hard-coded 4.0 was the historical default
            // back when entity-side emissive was silently broken (params
            // mutation happened post-upload). Once today's ordering fix
            // wired emissive correctly on entity draws, 4.0 turned chrome/
            // envmap entities (quad shell, health/armor pickups, viewmodel
            // hot-bits) into white blobs because BGRA8 saturates above
            // ~1.0 luminance. q3dm17 Catalyst sweeps on 2026-06-14 showed
            // 3.0 restores the authored space-map emissive punch without
            // returning to the old all-white 4.0/8.0 look. materials.json values
            // range up to 982 (RTX Remix HDR authoring); they all clamp
            // down to the ceiling. Real fix is `.rgba16Float` backbuffer
            // + tone mapping — deferred.
            let rawIntensity: Float = hasEmissive ? mat.emissiveIntensity : 0.0
            let intensity: Float = min(rawIntensity, Q3_PBREmissiveIntensityMax())
            if hasEmissive && !loggedEmissiveParamHandles.contains(handle) {
                loggedEmissiveParamHandles.insert(handle)
                pbrLog("[Q3-PBR-SWIFT] emissive-params handle=\(handle) intensity=\(intensity) raw=\(rawIntensity) color=(\(mat.emissiveColor.x),\(mat.emissiveColor.y),\(mat.emissiveColor.z)) hasColor=\(mat.hasEmissiveColor ? 1 : 0)")
            }
            if hasEmissive && rawIntensity > 8.0 && !loggedHighEmissiveParamHandles.contains(handle) {
                loggedHighEmissiveParamHandles.insert(handle)
                let name = textureNameForLog(handle)
                let ePath = mat.emissive ?? "<nil>"
                pbrLog("[Q3-PBR-SWIFT] high-emissive handle=\(handle) name='\(name)' raw=\(rawIntensity) clamped=\(intensity) emissive='\(ePath)'")
            }
            if mat.hasEmissiveColor {
                return SIMD4(mat.emissiveColor.x, mat.emissiveColor.y, mat.emissiveColor.z, intensity)
            }
            return SIMD4(1, 1, 1, intensity)
        }

        /// Phase 3 — lazy-load the metal-plate normal map for uniform
        /// world-surface relief. One bundled DDS, shared across every
        /// world draw. Sticks to nil until first call; subsequent calls
        /// hit the cached texture.
        private func ensurePBRWorldNormal() -> MTLTexture? {
            if pbrWorldNormalTexture != nil { return pbrWorldNormalTexture }
            if pbrWorldNormalAttempted { return nil }
            pbrWorldNormalAttempted = true
            // Only attach when the r_pbrMaterials cvar is on, so the world
            // shader falls back to vanilla when PBR is disabled.
            if q3_pbr_enabled() == 0 { return nil }
            guard let loader = pbrTextureLoader else { return nil }
            guard let bundleRoot = Bundle.main.resourcePath else { return nil }
            let path = bundleRoot + "/baseq3/pbr/assets/ingested/metal_plate_normal_2k_OTH_Normal.n.rtex.dds"
            pbrLog("[Q3-PBR-SWIFT] world-normal trying path=\(path)")
            let url = URL(fileURLWithPath: path)
            let opts: [MTKTextureLoader.Option: Any] = [
                .SRGB:                NSNumber(value: false),   // vector data
                .textureUsage:        NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode:  NSNumber(value: MTLStorageMode.private.rawValue),
                .generateMipmaps:     NSNumber(value: false),
            ]
            do {
                let tex = try loadBudgetedPBRTexture(loader: loader,
                                                     url: url,
                                                     options: opts,
                                                     handle: 0,
                                                     kind: .worldNormal,
                                                     label: "Q3.pbr.world.normal.metal_plate",
                                                     srgb: false)
                recordNormalSourceEncoding(tex, path: path)
                pbrWorldNormalTexture = tex
                pbrLog("[Q3-PBR-SWIFT] loaded world-normal size=\(tex.width)x\(tex.height)")
                return tex
            } catch {
                pbrLog("[Q3-PBR-SWIFT] world-normal DDS load FAILED err=\(error.localizedDescription)")
                return nil
            }
        }

        static let maxInflightFrames = 3
        private let frameInflightSemaphore = DispatchSemaphore(value: Coordinator.maxInflightFrames)
        private var nextFrameSlot = 0
        private var didLogMetalSync = false
        private struct FrameSpikeDiagSubmission {
            let serial: UInt64
            let inFlightAfterSubmit: Int
        }
        private struct FrameSpikeDiagRecord {
            let flags: Int32
            let serial: UInt64
            let frameCounter: UInt32
            let frameSlot: Int
            let inFlightBeforeWait: Int
            let inFlightAfterSubmit: Int
            let drawableAcquireMs: Double
            let semaphoreWaitMs: Double
            let q3FrameMs: Double
            let frameCpuCommitMs: Double
            let worldDraws: UInt32
            let entityDraws: UInt32
            let rtMix: Float
            let liveEnvFace: Int
            let commitWallTime: CFTimeInterval
        }
        private let frameSpikeDiagLock = NSLock()
        private var frameSpikeDiagInFlight = 0
        private var frameSpikeDiagSerial: UInt64 = 0
        private var vertexBuffers: [MTLBuffer?] = Array(repeating: nil, count: Coordinator.maxInflightFrames)
        private var vertexBufferCapacities: [Int] = Array(repeating: 0, count: Coordinator.maxInflightFrames)
        var worldVertexBuffer: MTLBuffer?
        var worldIndexBuffer: MTLBuffer?
        var cachedWorldGeneration: UInt32 = 0
        var entityVertexBuffers: [MTLBuffer?] = Array(repeating: nil, count: Coordinator.maxInflightFrames)
        private var entityVertexBufferCapacities: [Int] = Array(repeating: 0, count: Coordinator.maxInflightFrames)
        var entityIndexBuffers: [MTLBuffer?] = Array(repeating: nil, count: Coordinator.maxInflightFrames)
        private var entityIndexBufferCapacities: [Int] = Array(repeating: 0, count: Coordinator.maxInflightFrames)
        private var auditEntityDrawRecords: [[String: Any]] = []
        private func auditSceneInputs(snapshot: Q3MetalFrameSnapshot, path: String) {
            let outPath = path + ".scene.json"

            var root: [String: Any] = [:]
            root["frameNumber"] = Int(snapshot.frameNumber)
            root["shaderTime"] = snapshot.shaderTime
            root["description"] = "Scene submissions plus actual encoded entity draws; worldCommands are not draw-call proof"
            root["encodedEntityDraws"] = auditEntityDrawRecords
            root["bulgeVertices"] = rtWorldBulges.count
            root["worldVertexStride"] = MemoryLayout<GPUWorldVertex>.stride
            for (name, buffer) in [("worldVertices", rtASVertexBuffer), ("previousWorldVertices", rtPreviousWorldVertexBuffer), ("worldIndices", rtASIndexBuffer)] {
                if let buffer { try? Data(bytes: buffer.contents(), count: buffer.length).write(to: URL(fileURLWithPath: path + "." + name + ".bin")) }
            }
            var textures: [[String: Any]] = []
            let handles = Set(auditEntityDrawRecords.compactMap { $0["textureHandle"] as? Int })
            for handle in handles.sorted() {
                var info = Q3MetalTextureInfo()
                if Q3MetalRenderer_GetTextureInfo(UInt32(handle), &info) != 0, let bytes = info.rgbaBytes {
                    let count = Int(info.width) * Int(info.height) * 4
                    guard count > 0, count <= 4194304 else { continue }
                    let name = Q3MetalRenderer_GetTextureName(UInt32(handle)).map { String(cString: $0) } ?? "unknown"
                    try? Data(bytes: bytes, count: count).write(to: URL(fileURLWithPath: path + ".texture-\(handle).rgba"))
                    textures.append(["handle": handle, "name": name, "width": Int(info.width), "height": Int(info.height)])
                }
            }
            root["sourceTextures"] = textures


            // World draw commands
            var worldCmds: [[String: Any]] = []
            if let rawWorld = Q3MetalRenderer_GetWorldDrawCommands() {
                for i in 0..<Int(snapshot.worldCommandCount) {
                    let draw = rawWorld[i]
                    var cmd: [String: Any] = [:]
                    cmd["firstIndex"] = Int(draw.firstIndex)
                    cmd["indexCount"] = Int(draw.indexCount)
                    cmd["flags"] = Int(draw.flags)
                    cmd["stageCount"] = Int(draw.stageCount)
                    cmd["fogIndex"] = Int(draw.fogIndex)

                    var stages: [[String: Any]] = []
                    let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                    for s in 0..<stageCount {
                        let stg = Self.worldStage(draw, s)
                        var stageDict: [String: Any] = [:]
                        stageDict["textureHandle"] = Int(stg.textureHandle)
                        stageDict["textureName"] = textureNameForLog(stg.textureHandle)
                        stageDict["blendMode"] = Int(stg.blendMode)
                        stageDict["rgbGen"] = Int(stg.rgbGen)
                        stageDict["alphaGen"] = Int(stg.alphaGen)
                        stageDict["tcGen"] = Int(stg.tcGen)
                        stageDict["useLightmap"] = stg.useLightmap != 0
                        stageDict["deformWaveFunc"] = Int(stg.deformWaveFunc)
                        stageDict["deformMoveFunc"] = Int(stg.deformMoveFunc)
                        stageDict["deformWaveAmp"] = stg.deformWaveAmp
                        stageDict["deformBulgeWidth"] = stg.deformBulgeWidth
                        stageDict["deformBulgeHeight"] = stg.deformBulgeHeight
                        stageDict["deformBulgeSpeed"] = stg.deformBulgeSpeed
                        stages.append(stageDict)
                    }
                    cmd["stages"] = stages
                    worldCmds.append(cmd)
                }
            }
            root["worldCommands"] = worldCmds

            // Entity draw commands
            var entityCmds: [[String: Any]] = []
            if let rawEntity = Q3MetalRenderer_GetEntityDrawCommands() {
                for i in 0..<Int(snapshot.entityCommandCount) {
                    let ent = rawEntity[i]
                    var cmd: [String: Any] = [:]
                    cmd["firstIndex"] = Int(ent.firstIndex)
                    cmd["indexCount"] = Int(ent.indexCount)
                    cmd["textureHandle"] = Int(ent.textureHandle)
                    cmd["textureName"] = textureNameForLog(ent.textureHandle)
                    cmd["flags"] = Int(ent.flags)
                    cmd["fogIndex"] = Int(ent.fogIndex)
                    cmd["shaderTime"] = ent.shaderTime

                    var colorArr: [Float] = []
                    colorArr.append(ent.entityColor.0)
                    colorArr.append(ent.entityColor.1)
                    colorArr.append(ent.entityColor.2)
                    colorArr.append(ent.entityColor.3)
                    cmd["entityColor"] = colorArr

                    entityCmds.append(cmd)
                }
            }
            root["entityCommands"] = entityCmds

            // Lights
            var lights: [[String: Any]] = []
            if let rawLights = Q3MetalRenderer_GetLights() {
                for i in 0..<Int(snapshot.lightCount) {
                    let lt = rawLights[i]
                    var lightDict: [String: Any] = [:]

                    var originArr: [Float] = []
                    originArr.append(lt.origin.0)
                    originArr.append(lt.origin.1)
                    originArr.append(lt.origin.2)
                    lightDict["origin"] = originArr

                    lightDict["radius"] = lt.radius

                    var colorArr: [Float] = []
                    colorArr.append(lt.color.0)
                    colorArr.append(lt.color.1)
                    colorArr.append(lt.color.2)
                    lightDict["color"] = colorArr

                    lights.append(lightDict)
                }
            }
            root["lights"] = lights

            do {
                let data = try JSONSerialization.data(withJSONObject: root, options: [])
                try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
            } catch {
                print("[Q3-AUDIT-ERROR] \(error)")
            }
        }
        var auditCaptureActive = false
        private var auditCaptureAttempted = false
        private func beginAuditCapture(queue: MTLCommandQueue, path: String) -> Bool {
            let manager = MTLCaptureManager.shared()
            guard !manager.isCapturing else { print("[Q3-GPU-CAPTURE] already active"); return false }
            guard manager.supportsDestination(.gpuTraceDocument) else { print("[Q3-GPU-CAPTURE] destination unsupported"); return false }

            let descriptor = MTLCaptureDescriptor()
            // Device-wide scope includes the separate Metal4/MetalFX queue,
            // including explicit captures of optimized Release builds.
            descriptor.captureObject = ProcessInfo.processInfo.environment["Q3_GPU_TRACE_ALL_QUEUES"] == "1"
                ? queue.device : queue
            descriptor.destination = .gpuTraceDocument
            descriptor.outputURL = URL(fileURLWithPath: path)

            do {
                try manager.startCapture(with: descriptor)
                print("GPU trace capture started -> \(path)")
                return true
            } catch {
                print("Failed to start GPU trace capture: \(error)")
                return false
            }
        }

        private var debugFrameCounter: UInt32 = 0
        private var fogVolumeLogged = false
        private var fogOverlayInsideClipLogged: Set<Int> = []
        private var frameTimeOrigin = CACurrentMediaTime()
        private var lastPerfLogTime = CACurrentMediaTime()
        private var lastPerfLogFrame: UInt32 = 0

        override init() {
            super.init()
        }

        private func frameSpikeDiagCurrentInFlight() -> Int {
            frameSpikeDiagLock.lock()
            let value = frameSpikeDiagInFlight
            frameSpikeDiagLock.unlock()
            return value
        }

        private func frameSpikeDiagBeginSubmission() -> FrameSpikeDiagSubmission {
            frameSpikeDiagLock.lock()
            frameSpikeDiagSerial &+= 1
            frameSpikeDiagInFlight += 1
            let result = FrameSpikeDiagSubmission(serial: frameSpikeDiagSerial,
                                                  inFlightAfterSubmit: frameSpikeDiagInFlight)
            frameSpikeDiagLock.unlock()
            return result
        }

        private func frameSpikeDiagFinishSubmission() -> Int {
            frameSpikeDiagLock.lock()
            if frameSpikeDiagInFlight > 0 {
                frameSpikeDiagInFlight -= 1
            }
            let value = frameSpikeDiagInFlight
            frameSpikeDiagLock.unlock()
            return value
        }

        private func frameSpikeDiagLogIfNeeded(record: FrameSpikeDiagRecord,
                                               commandBuffer: MTLCommandBuffer,
                                               inFlightAfterComplete: Int) {
            #if DEBUG
            if commandBuffer.status == .error, let error = commandBuffer.error as NSError? {
                print("[MTL-ERROR] frame=\(record.frameCounter) label=\(commandBuffer.label ?? "<nil>") domain=\(error.domain) code=\(error.code) description=\(error.localizedDescription) info=\(error.userInfo)")
            }
            #endif
            let gpuMs = (commandBuffer.gpuEndTime > commandBuffer.gpuStartTime)
                ? (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000.0
                : 0.0
            let completionWallMs = (CACurrentMediaTime() - record.commitWallTime) * 1000.0
            let spikeReasons: [String] = [
                record.frameCpuCommitMs >= 50.0 ? "cpu" : nil,
                record.semaphoreWaitMs >= 8.0 ? "sem" : nil,
                record.drawableAcquireMs >= 8.0 ? "drawable" : nil,
                gpuMs >= 25.0 ? "gpu" : nil
            ].compactMap { $0 }
            let shouldLogEveryFrame = (record.flags & 2) != 0
            let shouldLogSpike = (record.flags & 1) != 0 && !spikeReasons.isEmpty
            guard shouldLogEveryFrame || shouldLogSpike else { return }
            let envFaceText = record.liveEnvFace >= 0 ? "\(record.liveEnvFace)" : "-"
            let spikeText = spikeReasons.isEmpty ? "-" : spikeReasons.joined(separator: "+")
            print(String(format: "[MTL-FRAME] frame=%llu dbg=%u slot=%d inflight=%d/%d/%d sem=%.2fms drawable=%.2fms q3=%.2fms cpuCommit=%.2fms gpu=%.2fms completeWall=%.2fms world=%u entity=%u rt=%.2f envFace=%@ spike=%@ status=%ld",
                         record.serial,
                         record.frameCounter,
                         record.frameSlot,
                         record.inFlightBeforeWait,
                         record.inFlightAfterSubmit,
                         inFlightAfterComplete,
                         record.semaphoreWaitMs,
                         record.drawableAcquireMs,
                         record.q3FrameMs,
                         record.frameCpuCommitMs,
                         gpuMs,
                         completionWallMs,
                         record.worldDraws,
                         record.entityDraws,
                         record.rtMix,
                         envFaceText,
                         spikeText,
                         Int(commandBuffer.status.rawValue)))
        }

        private func makeDiagnosticFrameCommandBuffer(queue: MTLCommandQueue) -> MTLCommandBuffer? {
            #if DEBUG
            if ProcessInfo.processInfo.environment["Q3_DIAG_GPU_ERRORS"] == "1" {
                let descriptor = MTLCommandBufferDescriptor()
                descriptor.errorOptions = .encoderExecutionStatus
                return queue.makeCommandBuffer(descriptor: descriptor)
            }
            #endif
            return queue.makeCommandBuffer()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            // Do not assign drawableSize from its own callback. UIKit may
            // notify between width and height updates; a nested assignment
            // corrupts the final aspect on physical devices. draw(in:) applies
            // the target outside this callback, then uses the real attachment.
            Q3MetalRenderer_UpdateDrawableSize(Int32(size.width), Int32(size.height))
        }

        @MainActor
        private func encodeEntityDrawRange(encoder: MTLRenderCommandEncoder,
                                           device: MTLDevice,
                                           snapshot: Q3MetalFrameSnapshot,
                                           frameSlot: Int,
                                           entityDrawFirst: Int,
                                           entityDrawCount: Int,
                                           viewProjection: simd_float4x4,
                                           cameraPos entityCameraPos: SIMD3<Float>,
                                           cameraForward entityCameraForward: SIMD3<Float>,
                                           renderW: Int,
                                           renderH: Int,
                                           skipThirdPerson: Bool,
                                           allowDepthHack: Bool) {
            guard entityDrawCount > 0,
                  let entityPipelineState,
                  let entityBuffers = uploadEntityBuffers(device: device, slot: frameSlot) else {
                return
            }
                let entityVertexBuffer = entityBuffers.vertexBuffer
                let entityIndexBuffer = entityBuffers.indexBuffer
                let entityViewProjection = viewProjection
                let cameraPos = entityCameraPos
                let cameraForward = entityCameraForward
                let entityTimeSeconds = sceneAnimationClock
                var entityUniforms = EntityUniforms(viewProjection: entityViewProjection, cameraPos: cameraPos, tcGen: 0, timeSeconds: entityTimeSeconds)
                populateEntitySun(&entityUniforms)
                entityUniforms.cameraForward = cameraForward
                encoder.setRenderPipelineState(entityPipelineState)
                encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: device))
                encoder.setFrontFacing(.clockwise)
                encoder.setCullMode(.none)
                encoder.setVertexBuffer(entityVertexBuffer, offset: 0, index: 0)
                encoder.setVertexBytes(&entityUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                encoder.setFragmentBytes(&entityUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                // Q3 per-stage wrap routing — sampler is bound per-draw
                // inside the loop below based on the new
                // Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP bit (sourced from the
                // Q3 .shader `clampmap` vs `map` directive). World samp
                // (.repeat) is the default for `map` stages (quad damage
                // breathing field, scrolling chrome shells); ui samp
                // (.clampToEdge) for `clampmap` stages (dlight projection
                // discs, HUD pics). Seed with repeat — the prior
                // single-bind-clampToEdge here killed the quad shell.
                encoder.setFragmentSamplerState(worldSamplerState, index: 0)
                var entityLastSamplerWasClamp: Bool = false
                /* RF_DEPTHHACK / first-person weapon depth range.
                 *
                 * Q3's GL backend calls glDepthRange(0, 0.3) for depth-hack
                 * entities. Keeping only `.lessEqual` without the depth-range
                 * compression lets stored world depth occlude the viewmodel
                 * after the RT preserve path ends/reopens the render encoder.
                 * Use Metal's viewport z range per draw so self-occlusion is
                 * preserved while the weapon projects into the near depth
                 * slice, then restore 0..1 for normal entities/flares/UI. */
                var entityDepthRangeHackActive = false
                func setEntityDepthRangeHack(_ active: Bool) {
                    guard entityDepthRangeHackActive != active else { return }
                    entityDepthRangeHackActive = active
                    encoder.setViewport(MTLViewport(originX: 0, originY: 0,
                                                    width: Double(renderW),
                                                    height: Double(renderH),
                                                    znear: 0.0,
                                                    zfar: active ? 0.3 : 1.0))
                }

                // Dlights for entities (viewmodel, players, pickups lit by
                // nearby muzzle flash / rocket glow). Same block as world pass.
                Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: device, index: 2, extra: currentBakedDlights())

                if let entityDrawsPointer = Q3MetalRenderer_GetEntityDrawCommands() {
                    let totalEntityDraws = Int(snapshot.entityCommandCount)
                    guard totalEntityDraws > 0 else { return }
                    let allEntityDraws = UnsafeBufferPointer(start: entityDrawsPointer, count: totalEntityDraws)
                    let first = max(0, min(entityDrawFirst, totalEntityDraws))
                    let requestedEnd = first + max(0, entityDrawCount)
                    let end = min(totalEntityDraws, max(first, requestedEnd))
                    guard first < end else { return }
                    let depthHackBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_DEPTHHACK)
                    let thirdPersonBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_THIRD_PERSON)
                    let additiveBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE)
                    let additiveFullBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL)
                    let alphaBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ALPHA)
                    let filterBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_FILTER)
                    let subtractBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT)
                    let tcGenEnvBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_TCGEN_ENV)
                    let scenePolyBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_SCENE_POLY)
                    let polygonOffsetBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_POLYGON_OFFSET)
                    let aTestGT0Bit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ATEST_GT0)
                    let entityFrameContext = buildEntityFrameContext(draws: allEntityDraws,
                                                                     first: first,
                                                                     end: end)
                    // P0.2: hoisted once per frame — feeds
                    // entityUniforms.viewmodelParams.z per draw below.
                    let rtDebugEntityMaskActive = Q3_RTDebugEntityMask() != 0

                    // Ordered entity passes:
                    // 0 = opaque, 1 = filter, 2 = alpha,
                    // 3 = additive (GL_SRC_ALPHA/GL_ONE — alpha-modulated),
                    // 4 = subtract (blood/bullet/shadow decals),
                    // 5 = additive-full (GL_ONE/GL_ONE — explosion cores).
                    var entityPolygonOffsetActive = false
                    for entityPass in 0..<6 {
                    for drawIdx in first..<end {
                        let draw = allEntityDraws[drawIdx]
                        guard draw.indexCount > 0 else { continue }
                        if skipThirdPerson && (draw.flags & thirdPersonBit) != 0 { continue }
                        let isEntityAdditive = (draw.flags & additiveBit) != 0
                        let isEntityAdditiveFull = (draw.flags & additiveFullBit) != 0
                        let isEntityAlpha = (draw.flags & alphaBit) != 0
                        let isEntityFilter = (draw.flags & filterBit) != 0
                        let isEntitySubtract = (draw.flags & subtractBit) != 0
                        let drawPass = isEntityAdditiveFull ? 5
                                     : isEntitySubtract ? 4
                                     : isEntityAdditive ? 3
                                     : isEntityAlpha ? 2
                                     : isEntityFilter ? 1
                                     : 0
                        guard drawPass == entityPass else { continue }
                        guard let texture = texture(for: draw.textureHandle, device: device) else {
                            continue
                        }
                        let wantsDepthHack = (draw.flags & depthHackBit) != 0
                        if !allowDepthHack && wantsDepthHack { continue }
                        setEntityDepthRangeHack(wantsDepthHack)
                        // Per-draw tcGen flag — rebind EntityUniforms so the
                        // fragment shader picks up the current reflection-map
                        // switch. Default is 0 (mesh ST). Quad shell, regen,
                        // battlesuit carry TCGEN_ENV, sharing a viewProjection
                        // and cameraPos with the base entity pass.
                        entityUniforms.tcGen = (draw.flags & tcGenEnvBit) != 0 ? 1.0 : 0.0
                        Self.packEntityTcMods(handle: draw.textureHandle, into: &entityUniforms)
                        Self.packEntityAlphaFunc(handle: draw.textureHandle, into: &entityUniforms)
                        Self.packEntityRgbGen(handle: draw.textureHandle, into: &entityUniforms)
                        /* deformVertexes wave (shell shaders: quad, quadWeapon,
                         * regen, battlesuit). Per-draw because each customShader
                         * carries its own div/base/amp. */
                        Self.packEntityDeform(handle: draw.textureHandle, into: &entityUniforms)
                        // Reset to (0,0,0,0) before packing so a previous
                        // atlas draw doesn't bleed into a non-atlas one
                        // sharing the same uniform buffer across the loop.
                        entityUniforms.spriteAtlasParams = SIMD4<Float>(0, 0, 0, 0)
                        // EntityFrameContext resolves unique handles once per
                        // frame. Per draw, only copy prepacked atlas params and
                        // return the atlas albedo override when an indirect
                        // name hit landed (e.g. yellow health → envmapyel).
                        let entityAtlasKey = EntityAtlasCacheKey(
                            handle: draw.textureHandle,
                            allowsIndirectRedirect: (draw.flags & tcGenEnvBit) != 0)
                        let entityAtlasAlbedoOverride = applyEntityAtlas(
                            entityFrameContext.atlasByKey[entityAtlasKey],
                            into: &entityUniforms)
                        /* Per-draw refEntity_t.shaderRGBA fed through to MSL
                         * for rgbGen=entity / oneMinusEntity (5/6) and
                         * alphaGen=entity / oneMinusEntity (5/6). */
                        let ec = draw.entityColor
                        entityUniforms.entityColor = SIMD4<Float>(ec.0, ec.1, ec.2, ec.3)
                        entityUniforms.timeSeconds = draw.shaderTime
                        // Decals/filter stages consume their authored RGB. Adding a
                        // light to a black subtractive texel darkens the entire carrier.
                        entityUniforms.suppressDlights = (drawPass != 0 || (draw.flags & scenePolyBit) != 0) ? 1 : 0
                        /* Per TASK PART 3: no rgbGen/alphaGen override for
                         * scene polys — the shader's resolved genMode
                         * flows through verbatim from packEntityRgbGen. */
                        let isScenePoly = (draw.flags & scenePolyBit) != 0
                        let usesPolygonOffset = (draw.flags & polygonOffsetBit) != 0
                        entityUniforms.fogColorDistance = SIMD4<Float>(0, 0, 0, 0)
                        entityUniforms.fogParams = SIMD4<Float>(0, 0, 0, 0)
                        entityUniforms.fogSurface = SIMD4<Float>(0, 0, 0, 0)
                        if draw.fogIndex != UInt32(Q3_METAL_NO_FOG) {
                            let count = Q3MetalRenderer_GetWorldFogCount()
                            if Int(draw.fogIndex) < count,
                               let fogs = Q3MetalRenderer_GetWorldFogs() {
                                let f = fogs.advanced(by: Int(draw.fogIndex)).pointee
                                entityUniforms.fogColorDistance = SIMD4(f.color.0, f.color.1, f.color.2, f.distance)
                                entityUniforms.fogParams = SIMD4(f.tcScale, f.hasSurface != 0 ? 1.0 : 0.0, 0, 0)
                                entityUniforms.fogSurface = SIMD4(f.surface.0, f.surface.1, f.surface.2, f.surface.3)
                            }
                        }
                        /* Implicit alphaFunc GT0 for sprite billboards whose
                         * additive shader didn't declare alphaFunc. Matches
                         * upstream Q3 intent: dark / transparent regions of
                         * rlboom/plasma/flash JPEGs must not contribute to
                         * GL_ONE/GL_ONE blending. Threshold 0.004 (GT0). */
                        if (draw.flags & aTestGT0Bit) != 0,
                           entityUniforms.alphaTestThreshold == 0 {
                            entityUniforms.alphaTestThreshold = 0.004
                        }
                        encoder.setFragmentBytes(&entityUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                        /* CRITICAL: also bind to the vertex stage. Before
                         * this, entityUniforms was bound ONCE before the
                         * loop (line ~3498) with the initial state where
                         * deformWaveFunc=0, then per-draw updates from
                         * packEntityDeform / packEntityTcMods / etc. only
                         * pushed to setFragmentBytes. The vertex shader
                         * kept reading the stale outside-loop uniforms —
                         * so q3_entity_vertex's `if (uniforms.deformWaveFunc
                         * != 0u)` outer guard always failed for chrome
                         * shell entities (powerups/quadWeapon, regen,
                         * battlesuit, battleWeapon, redflag, blueflag),
                         * silently skipping the +base unit halo expansion.
                         * Diagnosed via 10× multiplier producing zero
                         * visible effect — proved the block never entered.
                         * Fragment-only path was a footgun: tcGen env +
                         * chrome appearance worked because those uniforms
                         * are fragment-side; deformWave is vertex-side. */
                        encoder.setVertexBytes(&entityUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                        if drawPass == 5, let entityAdditiveFullPipelineState {
                            /* GL_ONE/GL_ONE — NEVER shared with the alpha-
                             * modulated additive pipeline per strict spec. */
                            encoder.setRenderPipelineState(entityAdditiveFullPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveLessDepthStencilState, device: device))
                        } else if drawPass == 4, let entitySubtractPipelineState {
                            encoder.setRenderPipelineState(entitySubtractPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveEntityDepthStencilState, device: device))
                        } else if drawPass == 3, let entityAdditivePipelineState {
                            encoder.setRenderPipelineState(entityAdditivePipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveLessDepthStencilState, device: device))
                        } else if drawPass == 2, let entityAlphaPipelineState {
                            encoder.setRenderPipelineState(entityAlphaPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveEntityDepthStencilState, device: device))
                            // NOTE 2026-06-01: tried swapping to depthStencilState
                            // (write=YES) so the fog volume could see alpha
                            // entities. Symptom did exist (health/armor floating
                            // above fog) but the fix had cross-pass side effects
                            // — fog turned green, rocket-explosion brightness
                            // dropped. The Q3.entity.alpha pipeline is shared
                            // by multi-stage shaders where some stages also
                            // route through additive blending; writing depth on
                            // an alpha stage occluded subsequent additive stages
                            // of the same entity. Proper fix requires per-stage
                            // depth control (write depth only on the OPAQUE
                            // base stage of multi-stage entity shaders, leave
                            // additive overlay stages with write=NO). Defer.
                        } else if drawPass == 1, let entityFilterPipelineState {
                            encoder.setRenderPipelineState(entityFilterPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveEntityDepthStencilState, device: device))
                        } else {
                            encoder.setRenderPipelineState(entityPipelineState)
                            /* Scene polys never write depth regardless of
                             * pass — emulates upstream Q3 decal
                             * `polygonOffset` behaviour so decals can't
                             * z-fight with the surface they sit on. */
                            let state = isScenePoly ? additiveEntityDepthStencilState
                                      : (wantsDepthHack ? depthHackDepthStencilState : depthStencilState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(state, device: device))
                        }
                        // The compressed viewmodel depth range still needs ordinary
                        // self-occlusion, including when preserved over the RT composite.
                        // PBR Phase 1: when q3_pbr_lookup_by_name matched
                        // a Q3 shader (rocket / shotgun / bfg / etc.), the
                        // C-side stamped pbrMaterial on the metalTexture
                        // and we bind the HD DDS albedo here instead of
                        // the original pak0 JPG-decoded texture. Falls
                        // back to the original on miss / DDS-load fail.
                        let q3Name = Q3MetalRenderer_GetTextureName(draw.textureHandle).map { String(cString: $0) } ?? "unknown"
                        let replacementAlphaMode = Self.textureAlphaSynthesisMode(q3Name)
                        entityUniforms.forceLuminanceAlpha = 0
                        let isInlineBrush = (draw.flags & UInt32(Q3_METAL_ENTITY_DRAWFLAG_INLINE_MODEL)) != 0
                        // BSP brushes are opaque surfaces even when the authored base
                        // shader uses destination-color blending over a lightmap.
                        let preferClassicFX = !isInlineBrush && (isEntityAdditive || isEntityAdditiveFull || isEntityAlpha || isScenePoly ||
                                              replacementAlphaMode != 0 ||
                                              shouldPreferClassicTextureForAlphaFX(q3Name, isEntity: true))
                        // Entity-side FX-stage sidecar promotion experiment
                        // reverted 2026-06-12: enabling the world-path
                        // useWorldPBR/classicFX combined return on entities
                        // tanked frame time from 13.9 ms → 121 ms (72 fps → 8 fps)
                        // on q3dm1, even after caching the Q3MetalRenderer_GetPBRMaterial
                        // lookup Swift-side. The cost wasn't the lookup itself but
                        // the per-draw pbrAlbedoTexture/pbrNormalTexture cache
                        // probes that fire for every FX entity once the gate
                        // promotes them. The plasammo chrome-clobbering bug is
                        // still fixed by the packEntityAtlas hasAuthoredAlbedo
                        // gate from earlier this session — that runs once per
                        // (handle, atlas) lookup, not per draw. Full entity-side
                        // PBR sidecar promotion needs either (a) cached per-handle
                        // texture references in EntityFrameContext to skip the
                        // dict probe, or (b) the per-frame texture cache promoted
                        // to a flat array keyed by handle. Deferred.
                        let pbrTex = preferClassicFX ? nil : pbrAlbedoTexture(for: draw.textureHandle)
                        entityUniforms.forceLuminanceAlpha = (!isInlineBrush && pbrTex != nil) ? replacementAlphaMode : 0
                        let brushLightmap = isInlineBrush && draw.lightmapTextureHandle != 0
                            ? self.texture(for: draw.lightmapTextureHandle, device: device) : nil
                        let brushHeight = isInlineBrush && pbrTex != nil ? pbrHeightTexture(for: draw.textureHandle) : nil
                        entityUniforms.brushMaterialParams = SIMD4<Float>(isInlineBrush ? 1 : 0,
                            brushLightmap != nil ? 1 : 0,
                            brushHeight != nil ? Q3_PBRParallaxScale() * Q3_PBRDisplacementFactor() : 0, 0)
                        encoder.setFragmentTexture(brushLightmap ?? pbrRoughnessDefault(), index: 2)
                        encoder.setFragmentTexture(brushHeight ?? pbrEmissiveDefault(), index: 7)
                        // 2026-06-10: emissiveParams must be written BEFORE the
                        // setVertexBytes/setFragmentBytes upload, not after.
                        // Previously assigned ~98 lines below, which meant the
                        // GPU only ever saw the struct's default `(1,1,1,0)`
                        // — the `.w == 0` MSL gate then skipped the emissive
                        // accumulation on every entity draw, regardless of
                        // material. Visible as flat/dark viewmodels with no
                        // emissive glow even when the material had an
                        // emissive map bound at fragment slot 6.
                        entityUniforms.emissiveParams = preferClassicFX ? SIMD4<Float>(1, 1, 1, 0) : emissiveParamsForPBRMaterial(handle: draw.textureHandle)
                        // 2026-06-10: viewmodel-only base-color floor. .x is
                        // the floor strength from `r_pbr_viewmodel_floor`
                        // (CVAR_ARCHIVE, default 0). .y is the gate flag
                        // (1.0 for RF_DEPTHHACK, 0.0 for world entities) so
                        // the MSL `if (.y > 0.5)` runs only on first-person
                        // weapons. World pickups, scene polys, and HUD heads
                        // get (0,0,0,0) and skip the floor entirely.
                        // Authored FX use black as the additive identity; a readability floor
                        // would reveal their polygon carriers even with the stock texture.
                        let vmFloor: Float = (pbrMaterialsEnabled && !preferClassicFX) ? Q3_PBRViewmodelFloor() : 0
                        // P0.2: .z doubles as the r_rt_debug_entity_mask
                        // flag — q3_entity_fragment returns solid white
                        // when it is > 0.5 (after alpha-test discards), to
                        // visualize the entity coverage preserved over the
                        // RT composite. Main-scene entity loop only; the
                        // HUD/scoreboard sub-pass leaves viewmodelParams at
                        // struct default (0,0,0,0) so it is never masked.
                        entityUniforms.viewmodelParams = SIMD4<Float>(
                            vmFloor,
                            wantsDepthHack ? 1.0 : 0.0,
                            rtDebugEntityMaskActive ? 1.0 : 0.0,
                            // .w = world-entity readability floor (non-viewmodel
                            // pickups) so full-metal items (RL/plasma/ammo/health,
                            // metallic=1.0) don't go near-invisible under the dark
                            // IBL cube. Viewmodels use .x instead.
                            (wantsDepthHack || isInlineBrush || !pbrMaterialsEnabled || preferClassicFX) ? 0.0 : Q3_PBREntityFloor())
                        if wantsDepthHack && !loggedViewmodelFloorOnce && vmFloor > 0.0 {
                            loggedViewmodelFloorOnce = true
                            pbrLog("[Q3-PBR-ENTITY] viewmodel floor enabled strength=\(String(format: "%.3f", vmFloor))")
                        }
                        // 2026-06-19: additive-stage brightness cap (RT mode only).
                        // Chrome-envmap / explosion additive stages pass the
                        // .lessEqual depth test (they ARE in front) but their bright
                        // additive specular blooms and reads through dark RT walls.
                        // Cap the per-fragment output for additive/additive-full
                        // stages; non-additive draws and raster mode get a huge
                        // value so the MSL `min()` is a no-op. Set explicitly every
                        // draw so no stale cap bleeds into the next entity.
                        let entityAdditiveStage = isEntityAdditive || isEntityAdditiveFull
                        entityUniforms.additiveClampParams = SIMD4<Float>(
                            (Q3_RTMix() > 0 && entityAdditiveStage) ? Q3_RTEntityAdditiveMax() : 1e9,
                            isEntityAdditiveFull ? 5 : (isEntityAdditive ? 1 : 0), 0, 0)
                        let authoredEntityNormal = preferClassicFX ? nil : pbrNormalTexture(for: draw.textureHandle)
                        let entityNormalTex = authoredEntityNormal ?? pbrFlatNormalDefault()
                        entityUniforms.normalDecodeParams.x = normalDecodeMode(entityNormalTex)
                        encoder.setVertexBytes(&entityUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                        encoder.setFragmentBytes(&entityUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                        if (preferClassicFX || (draw.flags & aTestGT0Bit) != 0),
                           loggedAlphaEffectTextures.insert(draw.textureHandle).inserted {
                            var info = Q3MetalTextureInfo()
                            _ = Q3MetalRenderer_GetTextureInfo(draw.textureHandle, &info)
                            let pbrLabel = pbrTex?.label ?? "nil"
                            let srcLabel = texture.label ?? "nil"
                            logAlphaTextureDiagnostic("[ALPHA-TEX] handle=\(draw.textureHandle) name='\(q3Name)' pass=\(drawPass) flags=0x\(String(draw.flags, radix: 16)) alphaFunc=\(info.alphaFunc) rgbGen=\(info.rgbGen) alphaGen=\(info.alphaGen) forceLum=\(entityUniforms.forceLuminanceAlpha) classicFX=\(preferClassicFX ? 1 : 0) pbr='\(pbrLabel)' src='\(srcLabel)' size=\(info.width)x\(info.height)")
                        }
                        let baseEntityColor = preferClassicFX
                            ? texture
                            : entityBaseTextureForPBRDebug(handle: draw.textureHandle, fallback: texture)
                        // Atlas override wins over the base color binding. When
                        // packEntityAtlas resolved the indirect-name fallback,
                        // it returned the atlas DDS; that's what slot 0 needs to
                        // be, not the static 64×64 envmap source .jpg.
                        let entityColorTexture = entityAtlasAlbedoOverride ?? baseEntityColor
                        encoder.setFragmentTexture(entityColorTexture, index: 0)
                        // PBR Phase 2 — bind normal map only for opaque PBR entity
                        // base skins. Alpha/additive FX stages keep the original Q3
                        // shader texture/alpha behaviour; a normal map on those
                        // quads creates white blobs and bogus lighting.
                        // Normal at index 1: never bind nil — Q3.entity pipeline
                        // shader declares `normalTexture` as required, and an
                        // unbound slot causes Metal API-validation warnings
                        // (57/frame) plus undefined GPU reads on tcGen-env
                        // entity draws (yellow/red health, quad shell). Fall
                        // back to a 1×1 flat normal so the binding stays valid
                        // while behaving as identity for PBR-off draws.
                        encoder.setFragmentTexture(entityNormalTex, index: 1)
                        // PBR Phase 4 — viewmodel-vs-world entity gating.
                        // Viewmodels (RF_DEPTHHACK) get the wide
                        // (0.6..1.2) range for prominent surface relief;
                        // world entities (spinning pickups, dropped
                        // weapons) get the tight (0.78..1.18) range to
                        // avoid Mikkelsen TBN derivative instability on
                        // rotating geometry.
                        // Material presence gates shading even when a missing normal
                        // map uses the required flat fallback texture.
                        var pbrNormalScaleEntity: Float = !preferClassicFX && pbrMaterialExists(draw.textureHandle)
                            ? (wantsDepthHack ? 1.0 : 0.0) : -1.0
                        encoder.setFragmentBytes(&pbrNormalScaleEntity, length: 4, index: 3)
                        // PBR Phase F — rim params at buffer(4). Disable the
                        // Fresnel rim for now: it reads as a white outline on
                        // weapons/items with the current RTX/PBR assets.
                        // 2026-06-10: viewmodels (RF_DEPTHHACK) get a small rim
                        // intensity (0.25) so PBR-metal viewmodels get a visible
                        // edge highlight without the white-outline overdrive that
                        // killed it on world pickups. World entities keep 0.0 —
                        // the rim term was causing white halos on tcGen-env
                        // chrome items previously.
                        let rimIntensity: Float = wantsDepthHack ? 0.25 : 0.0
                        var pbrRimParamsEntity = SIMD2<Float>(rimIntensity, Q3_PBRRimFalloff())
                        encoder.setFragmentBytes(&pbrRimParamsEntity, length: 8, index: 4)
                        // PBR Phase 4 — Cook-Torrance specular textures.
                        // Roughness at slot 3, metallic at slot 4. The
                        // MSL fragment guards both with is_null_texture
                        // so weapons without the maps (machinegun, etc.)
                        // skip the specular block entirely. Currently
                        // only the rocket launcher has both maps wired
                        // in materials.json.
                        // PBR Phase 5 A/B gate — when r_pbr_phase5=0, bind nil
                        // for roughness + metallic so the MSL `hasFullPBR`
                        // check falls through and the Cook-Torrance + Burley
                        // direct-sun block is skipped. Pure v6 Fresnel rim
                        // remains active. Note: this also disables Phase 6 IBL
                        // (gated inside hasFullPBR) so a clean Phase 5 A/B
                        // requires IBL stays on — but IBL is only PRESENT
                        // inside hasFullPBR, so without Phase 5 there's no
                        // hasFullPBR block to host IBL either. Two-axis A/B
                        // (phase5 × ibl) needs both cvars: r_pbr_phase5=0
                        // → no GGX peak, no IBL; r_pbr_ibl=0 → IBL replaced
                        // by 0.35 ambient floor (Phase 5 GGX still fires).
                        let phase5Enabled = Q3_PBRPhase5Enabled() != 0 && !preferClassicFX && pbrTex != nil
                        // Roughness slot 3 + metallic slot 4: never nil.
                        // Same reasoning as the normal slot above —
                        // Q3.entity pipeline declares them, and unbound
                        // slots produce Metal validation warnings plus
                        // undefined reads. Fall back to the 1×1 default
                        // constants so the binding is valid even when
                        // phase5 is disabled.
                        let entityRoughTex = phase5Enabled
                            ? (pbrRoughnessTexture(for: draw.textureHandle) ?? pbrRoughnessDefault())
                            : pbrRoughnessDefault()
                        let entityMetalTex = phase5Enabled
                            ? (pbrMetallicTexture(for: draw.textureHandle) ?? pbrMetallicDefault())
                            : pbrMetallicDefault()
                        encoder.setFragmentTexture(entityRoughTex, index: 3)
                        encoder.setFragmentTexture(entityMetalTex, index: 4)
                        // Phase 6 IBL — procedural env cubemap + dedicated
                        // clampToEdge sampler. Bound nil-safe; MSL guards via
                        // is_null_texture so a fail-to-alloc falls back to
                        // Phase 5 ambient floor without crashing.
                        // envCube at index 5 — always bind to procedural cube
                        // even when IBL disabled. The MSL fragment branches on
                        // its own IBL gate so the bound cube is unused, but the
                        // pipeline slot stays valid for Metal validation.
                        encoder.setFragmentTexture(ensurePBREnvCube(), index: 5)
                        encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
                        // Emissive @ 6 for primary entity bind site. Always
                        // bound — material's emissive DDS if present, zero
                        // default otherwise. Pair with entityUniforms.
                        // emissiveParams written below.
                        let entityEmissiveTex = pbrEmissiveTexture(for: draw.textureHandle) ?? pbrEmissiveDefault()
                        encoder.setFragmentTexture(entityEmissiveTex, index: 6)
                        // (emissiveParams now assigned above, pre-upload — see comment near line 7541)
                        // 2026-06-10: one-shot per-handle viewmodel PBR resolution log.
                        // Surfaces what materials each first-person weapon resolves
                        // to, dedup'd by handle. Fires only for wantsDepthHack draws
                        // (RF_DEPTHHACK = viewmodel) so HUD/world-entity noise is
                        // suppressed. Use to diagnose "viewmodel looks dark/flat":
                        // if albedo/normal/roughness/metallic show "nil-default",
                        // the material is missing from materials.json. If the
                        // preferClassicFX flag is 1, an FX classifier rule is
                        // forcing the viewmodel onto the non-PBR path.
                        if wantsDepthHack,
                           loggedViewmodelPBRHandles.insert(draw.textureHandle).inserted {
                            let albedoSrc: String
                            if preferClassicFX {
                                albedoSrc = "classicFX-forced"
                            } else if pbrTex != nil {
                                albedoSrc = pbrTex?.label ?? "pbr"
                            } else {
                                albedoSrc = "nil-default(classic-q3-tex)"
                            }
                            let normalSrc = (!preferClassicFX && pbrNormalTexture(for: draw.textureHandle) != nil) ?
                                (pbrNormalTexture(for: draw.textureHandle)?.label ?? "pbr") : "nil-default(flat)"
                            let roughSrc = (phase5Enabled && pbrRoughnessTexture(for: draw.textureHandle) != nil) ?
                                (pbrRoughnessTexture(for: draw.textureHandle)?.label ?? "pbr") : "nil-default(0.55)"
                            let metalSrc = (phase5Enabled && pbrMetallicTexture(for: draw.textureHandle) != nil) ?
                                (pbrMetallicTexture(for: draw.textureHandle)?.label ?? "pbr") : "nil-default(0.50)"
                            let emissiveSrc = (pbrEmissiveTexture(for: draw.textureHandle) != nil) ?
                                (pbrEmissiveTexture(for: draw.textureHandle)?.label ?? "pbr") : "nil-default(0,0,0)"
                            pbrLog("[Q3-PBR-ENTITY] viewmodel handle=\(draw.textureHandle) name='\(q3Name)' albedo=\(albedoSrc) normal=\(normalSrc) roughness=\(roughSrc) metallic=\(metalSrc) emissive=\(emissiveSrc) phase5=\(phase5Enabled ? 1 : 0) preferClassicFX=\(preferClassicFX ? 1 : 0) envCubeBound=1")
                        }
                        // Per-draw sampler routing.
                        //
                        // Two ways to land on clampToEdge:
                        //   1. Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP bit — set
                        //      from the shader's `clampmap` directive via
                        //      EntityFlagsForTexture → wrapClampMode.
                        //   2. isScenePoly — force clamp for blast-marks /
                        //      blood / shadow decals submitted via
                        //      RE_AddPolyToScene. Q3 decal textures fade
                        //      to alpha=0 at UV edges; with the world
                        //      sampler's .repeat wrap, edge UVs (~0.99
                        //      from the poly clip) sample from the
                        //      opposite side of the texture (which has
                        //      alpha=1 near the center), producing the
                        //      "checkerboard square tile" artifact the
                        //      user reported on rocket blasts. Decal
                        //      shaders use `map` not `clampmap`, so the
                        //      CLAMPMAP flag is off — but Q3's stock
                        //      ref_gl behaviour is to clamp ALL scene
                        //      polys regardless.
                        let wantClamp = isScenePoly ||
                            (draw.flags & UInt32(Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP)) != 0
                        if wantClamp != entityLastSamplerWasClamp {
                            encoder.setFragmentSamplerState(wantClamp ? uiSamplerState : worldSamplerState, index: 0)
                            entityLastSamplerWasClamp = wantClamp
                        }
                        if auditCaptureActive {
                            var record: [String: Any] = [:]
                            record["pass"] = entityPass
                            record["textureHandle"] = Int(draw.textureHandle)
                            record["textureName"] = q3Name
                            record["boundTexture"] = entityColorTexture.label ?? "unlabeled"
                            record["textureSize"] = [entityColorTexture.width, entityColorTexture.height]
                            record["firstIndex"] = Int(draw.firstIndex)
                            record["indexCount"] = Int(draw.indexCount)
                            record["flags"] = Int(draw.flags)
                            record["fogIndex"] = Int(draw.fogIndex)
                            record["time"] = entityUniforms.timeSeconds
                            let atlas = entityUniforms.spriteAtlasParams
                            record["spriteAtlasParams"] = [atlas.x, atlas.y, atlas.z, atlas.w]
                            record["rgbGen"] = Int(entityUniforms.rgbGenMode)
                            record["alphaGen"] = Int(entityUniforms.alphaGenMode)
                            record["forceLuminanceAlpha"] = Int(entityUniforms.forceLuminanceAlpha)
                            record["suppressDlights"] = Int(entityUniforms.suppressDlights)
                            record["rgbWaveFunc"] = Int(entityUniforms.rgbWaveFunc)
                            let w = entityUniforms.rgbGenWaveParams
                            record["rgbWaveParams"] = [w.x, w.y, w.z, w.w]
                            record["classicFX"] = preferClassicFX
                            let floorParams = entityUniforms.viewmodelParams
                            record["viewmodelParams"] = [floorParams.x, floorParams.y, floorParams.z, floorParams.w]
                            record["clampSampler"] = wantClamp
                            record["additiveMax"] = entityUniforms.additiveClampParams.x
                            auditEntityDrawRecords.append(record)
                            encoder.pushDebugGroup("Q3.audit.entity pass=\(entityPass) tex=\(q3Name)")
                        }
                        if usesPolygonOffset != entityPolygonOffsetActive {
                            /* Faithful GL->Metal translation of Quake's
                             * glPolygonOffset(factor, units), with the ioq3
                             * defaults (1, -2) for the bare `polygonOffset`
                             * directive used by every mark/decal shader
                             * (bloodMark, bullet_mrk, burn/plasma/hole marks,
                             * markShadow, projectionShadow, pentagram floors):
                             *   GL:    bias = factor * slope + units * rmin
                             *   Metal: bias = slopeScale * slope + constant
                             * where both slopes are dZ/dX of [0,1]-normalized
                             * depth in pixel units. rmin for a 24-bit depth
                             * format is 2^-24 ~= 5.96e-8, so units=-2 becomes
                             * constant = -2 * 5.96e-8 ~= -1.2e-7 and
                             * factor=1 becomes slopeScale = 1.0. The slope
                             * term keeps a coplanar mark attached to the
                             * surface at every viewing angle; a constant-only
                             * bias would float at range and sink close-up.
                             * Keep this state local to flagged shaders to
                             * avoid shifting ordinary entities or leaking
                             * into later UI passes. */
                            encoder.setDepthBias(usesPolygonOffset ? -1.2e-7 : 0,
                                                 slopeScale: usesPolygonOffset ? 1.0 : 0,
                                                 clamp: 0)
                            entityPolygonOffsetActive = usesPolygonOffset
                        }
                        encoder.drawIndexedPrimitives(
                            type: .triangle,
                            indexCount: Int(draw.indexCount),
                            indexType: .uint32,
                            indexBuffer: entityIndexBuffer,
                            indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride
                        )
                        if auditCaptureActive { encoder.popDebugGroup() }
                    }
                    } // end entityPass loop
                    if entityPolygonOffsetActive {
                        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
                    }
                    setEntityDepthRangeHack(false)
                }
            }

        @MainActor
        private func encodeHUDAndUIPasses(encoder: MTLRenderCommandEncoder,
                                          snapshot: Q3MetalFrameSnapshot,
                                          device: MTLDevice,
                                          frameSlot: Int,
                                          renderW: Int,
                                          renderH: Int,
                                          mainSceneViewForLatePasses: Q3MetalSceneView?,
                                          mainFlaresDrawnBeforeFog: Bool) {
            let uiScaleX = Float(renderW) / max(Float(snapshot.drawableWidth), 1.0)
            let uiScaleY = Float(renderH) / max(Float(snapshot.drawableHeight), 1.0)
            /* Multi-scene HUD sub-scenes. Scene 0 is the main world view
             * handled by the blocks above. Scenes 1..sceneCount are HUD
             * portrait heads, rotating ammo pickups, scoreboard faces,
             * etc. Each has its own viewport rect + camera. Render only
             * the entities in each scene's [entityCommandFirst .. +Count)
             * range. Depth is cleared between sub-scenes by wrapping the
             * whole thing after the world pass — currently we rely on
             * each sub-scene's entities self-overlapping cleanly since
             * they all submit at origin (0,0,0) with close depths. */
            if snapshot.sceneCount > 1,
               let scenesPointer = Q3MetalRenderer_GetSceneSnapshots(),
               let entityDrawsPointer = Q3MetalRenderer_GetEntityDrawCommands(),
               let entityPipelineState,
               let entityBuffers = uploadEntityBuffers(device: device, slot: frameSlot) {
                let entityVertexBuffer = entityBuffers.vertexBuffer
                let entityIndexBuffer = entityBuffers.indexBuffer
                let scenes = UnsafeBufferPointer(start: scenesPointer, count: Int(snapshot.sceneCount))
                let allEntityDraws = UnsafeBufferPointer(start: entityDrawsPointer, count: Int(snapshot.entityCommandCount))
                for sceneIdx in 1..<Int(snapshot.sceneCount) {
                    let scene = scenes[sceneIdx]
                    guard scene.entityCommandCount > 0 else { continue }
                    guard scene.viewportWidth > 0 && scene.viewportHeight > 0 else { continue }
                    let sx = Float(scene.viewportX) * uiScaleX
                    let sy = Float(scene.viewportY) * uiScaleY
                    let sw = max(1.0, Float(scene.viewportWidth) * uiScaleX)
                    let sh = max(1.0, Float(scene.viewportHeight) * uiScaleY)

                    let scissorX = min(max(0, Int(sx.rounded(.down))), max(renderW - 1, 0))
                    let scissorY = min(max(0, Int(sy.rounded(.down))), max(renderH - 1, 0))
                    let scissorW = max(1, min(max(renderW - scissorX, 1), Int(sw.rounded(.up))))
                    let scissorH = max(1, min(max(renderH - scissorY, 1), Int(sh.rounded(.up))))

                    encoder.setViewport(MTLViewport(
                        originX: Double(sx),
                        originY: Double(sy),
                        width: Double(sw),
                        height: Double(sh),
                        znear: 0.0, zfar: 1.0))
                    encoder.setScissorRect(MTLScissorRect(
                        x: scissorX,
                        y: scissorY,
                        width: scissorW,
                        height: scissorH))

                    let subSceneView = Q3MetalSceneView(
                        fovX: scene.fovX, fovY: scene.fovY,
                        viewOrigin: scene.viewOrigin, viewAxis: scene.viewAxis)
                    let subViewProj = makeWorldViewProjection(subSceneView)
                    var subUniforms = EntityUniforms(viewProjection: subViewProj)
                    populateEntitySun(&subUniforms)

                    encoder.setRenderPipelineState(entityPipelineState)
                    /* Sub-scenes share the framebuffer's depth buffer with
                     * the world pass, so lessEqual depth-test would reject
                     * origin-space HUD geometry under world pixels at the
                     * same screen position. Use the dedicated always-pass
                     * depth state so HUD portraits render on top regardless
                     * of what the world wrote. ensuredDepthStencilState
                     * with nil falls back to lessEqual — not what we want. */
                    if let alwaysDepth = alwaysPassDepthStencilState {
                        encoder.setDepthStencilState(alwaysDepth)
                    }
                    encoder.setFrontFacing(.clockwise)
                    encoder.setCullMode(.none)
                    encoder.setVertexBuffer(entityVertexBuffer, offset: 0, index: 0)
                    encoder.setVertexBytes(&subUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&subUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                    // HUD sub-scene entity samples need clampToEdge — see
                    // comment at the world-scene entity bind above. Same
                    // reason: dlight/sprite/refraction stages tile under
                    // .repeat. Sub-scenes run inside Q3.render.postFog.
                    encoder.setFragmentSamplerState(uiSamplerState, index: 0)
                    Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: device, index: 2, extra: currentBakedDlights())

                    let first = Int(scene.entityCommandFirst)
                    let rawEnd = first + Int(scene.entityCommandCount)
                    let end = min(max(first, rawEnd), allEntityDraws.count)
                    guard first < end else { continue }
                    for drawIdx in first..<end {
                        let draw = allEntityDraws[drawIdx]
                        guard draw.indexCount > 0 else { continue }
                        guard let texture = texture(for: draw.textureHandle, device: device) else { continue }
                        // PBR Phase 1 — entity sub-pass (HUD heads,
                        // ammo rotations, scoreboard portraits). Keep classic
                        // fallback here; PBR-only diagnostics are for 3D world/main
                        // entity surfaces, not HUD/UI overlays.
                        let q3Name = Q3MetalRenderer_GetTextureName(draw.textureHandle).map { String(cString: $0) } ?? "unknown"
                        let preferClassicFX = shouldPreferClassicTextureForAlphaFX(q3Name, isEntity: true)
                        let pbrTex = preferClassicFX ? nil : pbrAlbedoTexture(for: draw.textureHandle)
                        encoder.setFragmentTexture(pbrTex ?? texture, index: 0)
                        // PBR Phase 2 — bind normal map to slot 1 if the
                        // material ships one. Nil bind leaves the slot
                        // unbound; q3_entity_fragment uses is_null_texture
                        // to skip the normal-mapped lighting branch.
                        // Normal at index 1 — same fallback chain as the
                        // primary entity bind site. Never nil to satisfy
                        // Q3.entity pipeline's required `normalTexture` slot.
                        let authoredSubNormal = preferClassicFX ? nil : pbrNormalTexture(for: draw.textureHandle)
                        let entityNormalTexSub = authoredSubNormal ?? pbrFlatNormalDefault()
                        encoder.setFragmentTexture(entityNormalTexSub, index: 1)
                        encoder.setFragmentTexture(pbrRoughnessDefault(), index: 2)
                        encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)
                        subUniforms.normalDecodeParams.x = normalDecodeMode(entityNormalTexSub)
                        encoder.setFragmentBytes(&subUniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
                        // Roughness@3 + metallic@4 — same correctness rule as
                        // the primary bind site. Q3.entity pipeline declares
                        // them as required slots; an unbound texture there is
                        // a Metal API-validation "missing fragment texture"
                        // warning + UB GPU read on the sub-pass entity draws
                        // (HUD/scoreboard portrait, weapon icons, etc.). The
                        // 1×1 defaults are no-ops for non-PBR sub-pass paths.
                        encoder.setFragmentTexture(pbrRoughnessDefault(), index: 3)
                        encoder.setFragmentTexture(pbrMetallicDefault(), index: 4)
                        // envCube @ 5 + envSampler @ 1 — required by
                        // q3_entity_fragment even when PBR is off; missing
                        // bindings trigger Metal validation errors on NV15's
                        // ~44K entity draws (the sub-pass hits many surfaces).
                        encoder.setFragmentTexture(ensurePBREnvCube(), index: 5)
                        encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
                        // Emissive @ 6 for HUD/sub-pass entity draws. Zero
                        // default (HUD elements have no emissive layer); the
                        // sub-pass entityUniforms.emissiveParams left at the
                        // struct default (1,1,1,0) so the MSL gate skips.
                        encoder.setFragmentTexture(pbrEmissiveDefault(), index: 6)
                        var pbrNormalScaleSub: Float = !preferClassicFX && pbrMaterialExists(draw.textureHandle) ? 0.0 : -1.0
                        encoder.setFragmentBytes(&pbrNormalScaleSub, length: 4, index: 3)
                        // PBR Phase F — rim params at buffer(4).
                        var pbrRimParamsSub = SIMD2<Float>(0.0, Q3_PBRRimFalloff())
                        encoder.setFragmentBytes(&pbrRimParamsSub, length: 8, index: 4)
                        encoder.drawIndexedPrimitives(
                            type: .triangle,
                            indexCount: Int(draw.indexCount),
                            indexType: .uint32,
                            indexBuffer: entityIndexBuffer,
                            indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
                    }
                }

                // Restore full-screen viewport for flare + UI passes
                // (renderW/H = upscale RT size when MetalFX active).
                encoder.setViewport(MTLViewport(
                    originX: 0, originY: 0,
                    width: Double(renderW),
                    height: Double(renderH),
                    znear: 0.0, zfar: 1.0))
                encoder.setScissorRect(MTLScissorRect(
                    x: 0, y: 0,
                    width: renderW,
                    height: renderH))
            }

            /* Flare pass. When fog ray-box is active, main-scene flares
             * were already drawn before fog so they are attenuated by the
             * volume integration pass. Without fog, draw them here just
             * before UI as before. */
            if !mainFlaresDrawnBeforeFog, let sceneView = mainSceneViewForLatePasses {
                _ = encodeMainFlarePass(encoder: encoder,
                                        sceneView: sceneView,
                                        snapshot: snapshot,
                                        device: device)
            }

            let vertexCount = Int(snapshot.vertexCount)
            if vertexCount > 0, let verticesPointer = Q3MetalRenderer_GetVertices(),
               let vertexBuffer = uploadVertices(UnsafeBufferPointer(start: verticesPointer, count: vertexCount), device: device, slot: frameSlot) {
                let vertices = UnsafeBufferPointer(start: verticesPointer, count: vertexCount)
                let projection = makeOrthoProjection(width: max(Float(snapshot.drawableWidth), 1.0), height: max(Float(snapshot.drawableHeight), 1.0))
                var uniforms = Uniforms(projection: projection)

                encoder.setDepthStencilState(ensuredDepthStencilState(nil, device: device))
                encoder.setFragmentSamplerState(uiSamplerState, index: 0)
                encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)

                if let drawCommandsPointer = Q3MetalRenderer_GetDrawCommands() {
                    let drawCommands = UnsafeBufferPointer(start: drawCommandsPointer, count: Int(snapshot.commandCount))
                    for draw in drawCommands {
                        /* Per-draw pipeline bind — no cross-draw reuse.
                         * Pipelines themselves are cached by (srcFactor,
                         * dstFactor) as distinct MTLRenderPipelineState
                         * objects built once in configureRenderer. The
                         * binding call below is always issued before the
                         * draw so a GL_ONE/GL_ONE additive state cannot
                         * leak into a subsequent GL_DST_COLOR/GL_ZERO
                         * filter draw. */
                        let pipeline: MTLRenderPipelineState? = {
                            switch draw.blendMode {
                            /* Strict blend split — blendMode 1 and 5 MUST
                             * use distinct pipelines. GL_ONE/GL_ONE must
                             * never route through a .sourceAlpha pipeline
                             * and GL_SRC_ALPHA/GL_ONE must never route
                             * through a .one/.one pipeline. */
                            case 1: return uiAdditiveAlphaPipelineState ?? uiPipelineState
                            case 5: return uiAdditiveFullPipelineState ?? uiPipelineState
                            case 3: return uiFilterPipelineState ?? uiPipelineState
                            default: return uiPipelineState
                            }
                        }()
                        if let pipeline {
                            encoder.setRenderPipelineState(pipeline)
                        }
                        if let texture = texture(for: draw.textureHandle, device: device) {
                            // StretchPic UVs and alpha describe the original UI
                            // artwork. A world-material replacement can be an
                            // atlas (e.g. menu/tab/score), which corrupts labels
                            // and icons when sampled as a single UI image.
                            encoder.setFragmentTexture(texture, index: 0)
                            encoder.drawPrimitives(type: .triangle, vertexStart: Int(draw.firstVertex), vertexCount: Int(draw.vertexCount))
                        }
                    }
                }
            }
        }

        func draw(in view: MTKView) {
            let drawFrameStart = CACurrentMediaTime()
            if commandQueue == nil {
                configureRenderer(for: view)
            }

            /* MetalFX upscale path: when upscaleQuality != .native, we
             * render the frame at a lower resolution (renderW × renderH)
             * into upscaleColorTarget and then MetalFX spatially upscales
             * to the drawable. The Q3 renderer needs to know its
             * "effective drawable" is the RT size so projection / viewport
             * / scissor math is consistent with what we'll actually feed
             * to MetalFX. Native quality keeps the existing direct path. */
            // Acquiring the drawable can trigger a resize callback. Derive all
            // per-frame dimensions from the acquired attachment, not a size
            // cached before that callback (which can exceed the render target).
            let targetSize = Q3MetalOutputTargetSize(screen: view.window?.screen ?? UIScreen.main)
            if view.drawableSize != targetSize {
                view.drawableSize = targetSize
            }
            if let layer = view.layer as? CAMetalLayer, layer.drawableSize != targetSize {
                layer.drawableSize = targetSize
            }
            // Explicit one-frame GPU audit; ordinary launches do not capture or wait.
            let auditEnv = ProcessInfo.processInfo.environment
            let auditFrame = UInt32(auditEnv["Q3_GPU_TRACE_FRAME"] ?? "0") ?? 0
            if !auditCaptureAttempted && auditFrame > 0 && debugFrameCounter &+ 1 == auditFrame,
               Q3MetalRenderer_IsWorldLoaded() != 0,
               let queue = commandQueue, let path = auditEnv["Q3_GPU_TRACE_PATH"] {
                auditCaptureAttempted = true
                auditEntityDrawRecords.removeAll(keepingCapacity: true)
                auditCaptureActive = beginAuditCapture(queue: queue, path: path)
            }
            let ownsAuditCapture = auditCaptureActive
            defer {
                if ownsAuditCapture {
                    MTLCaptureManager.shared().stopCapture()
                    auditCaptureActive = false
                    print("[Q3-GPU-CAPTURE-END] frame=\(debugFrameCounter)")
                }
            }
            let drawableAcquireStart = CACurrentMediaTime()
            guard let drawable = view.currentDrawable,
                  let descriptor = view.currentRenderPassDescriptor,
                  let commandQueue,
                  let uiSamplerState,
                  let worldSamplerState,
                  let commandBuffer = makeDiagnosticFrameCommandBuffer(queue: commandQueue)
            else { return }
            let drawableAcquireMs = (CACurrentMediaTime() - drawableAcquireStart) * 1000.0
            let outputW = drawable.texture.width
            let outputH = drawable.texture.height
            if frameInterpolation != .on {
                resetFrameInterpolationHistory(reason: "toggle-off")
            }
            if presentPendingFrameInterpolationDisplay(in: view, outputW: outputW, outputH: outputH) {
                return
            }
            // Keep "Native" literal even with RT enabled. The old safety
            // override silently forced Native+RT through the 0.75 MetalFX
            // path; on current iOS/Xcode that path can assert inside
            // MetalFX with "Motion texture must not be nil" even though
            // frame interpolation is off. RT already has its own
            // r_rt_trace_scale knob, so do not require MetalFX here.
            let effectiveUpscaleQuality: Q3UpscaleQuality = upscaleQuality
            let upscaleActive: Bool
            let renderW: Int
            let renderH: Int
            if effectiveUpscaleQuality != .native, let device = view.device, outputW > 0, outputH > 0 {
                let rs = effectiveUpscaleQuality.renderSize(forOutput: CGSize(width: outputW, height: outputH))
                let rW = max(1, Int(rs.width))
                let rH = max(1, Int(rs.height))
                if ensureSpatialUpscaleTargets(device: device,
                                               inputW: rW,
                                               inputH: rH,
                                               outputW: outputW,
                                               outputH: outputH,
                                               colorFormat: view.colorPixelFormat) {
                    upscaleActive = true
                    renderW = rW
                    renderH = rH
                } else {
                    // MetalFX unavailable on this device — fall back.
                    upscaleActive = false
                    renderW = outputW
                    renderH = outputH
                }
            } else {
                upscaleActive = false
                renderW = outputW
                renderH = outputH
            }
            Q3MetalRenderer_UpdateDrawableSize(Int32(renderW), Int32(renderH))
            Q3MetalRenderer_UpdateCaptureSize(Int32(outputW), Int32(outputH))

            commandBuffer.label = auditCaptureActive ? "Q3.audit.frame" : "Q3.frame"
            var rtPerfFrame: RTPerfFrame? = nil
            var frameDiagLiveEnvFace: Int? = nil

            let frameDiagFlags = Int32(Q3_MetalFrameDiag())
            let frameDiagEnabled = frameDiagFlags != 0
            let frameDiagInFlightBeforeWait = frameDiagEnabled ? frameSpikeDiagCurrentInFlight() : 0
            let frameDiagSemaphoreWaitStart = frameDiagEnabled ? CACurrentMediaTime() : 0.0
            frameInflightSemaphore.wait()
            let frameDiagSemaphoreWaitMs = frameDiagEnabled
                ? (CACurrentMediaTime() - frameDiagSemaphoreWaitStart) * 1000.0
                : 0.0
            var frameSemaphoreNeedsSignal = true
            func signalFrameSemaphoreIfNeeded() {
                if frameSemaphoreNeedsSignal {
                    frameSemaphoreNeedsSignal = false
                    frameInflightSemaphore.signal()
                }
            }
            defer { signalFrameSemaphoreIfNeeded() }

            let frameSlot = nextFrameSlot
            nextFrameSlot = (nextFrameSlot + 1) % Self.maxInflightFrames
            if !didLogMetalSync {
                didLogMetalSync = true
                print("[MTL_SYNC] maxInflight=\(Self.maxInflightFrames) slot=\(frameSlot)")
                pbrLog("[MTL_SYNC] maxInflight=\(Self.maxInflightFrames) slot=\(frameSlot)")
            }

            let q3FrameStart = CACurrentMediaTime()
            offlineDidTrace = false
            if offlineDirectory != nil {
                prepareOfflineFrame(view: view)
            } else {
                Quake3_Frame()
            }
            let q3FrameMs = (CACurrentMediaTime() - q3FrameStart) * 1000.0
            let materialsEnabled = q3_pbr_enabled() != 0
            if materialsEnabled != pbrMaterialsEnabled {
                pbrMaterialsEnabled = materialsEnabled
                rtMaterialSignatureCacheKey = nil
                // Cached primitive buffers share the current handle-to-slot tables.
                // Rebuild them together when material routing changes.
                rtPrimitiveMaterialBufferCache.removeAll(keepingCapacity: true)
                rtEmissiveLightCache.removeAll(keepingCapacity: true)
                clearRTAnimatedMaterialCache()
                rtLastMaterialSignature = 0
                rtLastMaterialRefreshTime = -.infinity
                rtHistoryValid = false
            }

            guard let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee else { return }
            if Q3MetalRenderer_IsWorldLoaded() != 0 {
                rtPerfFrame = view.device.flatMap { makeRTPerfFrame(device: $0) }
            }

            let fiActiveThisFrame = canUseFrameInterpolation(device: view.device,
                                                             outputW: outputW,
                                                             outputH: outputH,
                                                             upscaleActive: upscaleActive)
            let fiSceneTarget = fiActiveThisFrame
                ? view.device.flatMap { nextFrameInterpolationSceneTarget(device: $0,
                                                                          width: renderW,
                                                                          height: renderH,
                                                                          pixelFormat: view.colorPixelFormat) }
                : nil
            let fiCurrentSceneTexture = fiSceneTarget?.texture
            let fiCurrentSceneSlot = fiSceneTarget?.slot
            if frameInterpolation == .on && !fiActiveThisFrame {
                resetFrameInterpolationHistory(reason: "inactive")
            }

            descriptor.colorAttachments[0].clearColor = MTLClearColor(
                red: Double(snapshot.clearColor.0),
                green: Double(snapshot.clearColor.1),
                blue: Double(snapshot.clearColor.2),
                alpha: Double(snapshot.clearColor.3)
            )
            /* Start every frame from Q3's requested clear colour. A
             * CAMetalLayer drawable's previous contents are undefined, and
             * transparent/additive passes (sky overlays, flares, UI, filter
             * decals) can expose pixels the opaque world did not overwrite.
             *
             * GL_DST_COLOR/GL_ZERO and other read-modify-write stages still
             * see valid destinationColor because they execute later in the
             * same encoder, after the world/sky passes have populated the
             * framebuffer. Keeping .load here leaked stale drawable pixels
             * into sky/additive/UI captures as intermittent "light" patches. */
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            if let fiCurrentSceneTexture {
                descriptor.colorAttachments[0].texture = fiCurrentSceneTexture
            }

            /* MetalFX path: redirect the main color attachment to our
             * offscreen RT. The descriptor's drawable.texture is left
             * untouched (we'll fill it via spatial upscale after
             * encoder.endEncoding). Depth attachment is ALSO swapped to
             * match the RT's dimensions — Metal rejects a render pass
             * where color/depth dims disagree. */
            if upscaleActive, let colorRT = upscaleColorTarget, let depthRT = upscaleDepthTarget {
                descriptor.colorAttachments[0].texture = colorRT
                descriptor.depthAttachment.texture = depthRT
                descriptor.depthAttachment.loadAction = .clear
                descriptor.depthAttachment.storeAction = .store
                descriptor.depthAttachment.clearDepth = 1.0
            }

            /* Sanity: the drawable texture MUST NOT be memoryless — filter
             * blending needs a real framebuffer to sample destinationColor
             * from. MTKView with framebufferOnly=false (set in
             * configureRenderer) guarantees .private storage, not
             * .memoryless. Log once if this invariant is ever violated. */
            if let drawableTexture = descriptor.colorAttachments[0].texture,
               drawableTexture.storageMode == .memoryless {
                print("[Metal] FATAL: drawable is memoryless — destinationColor will be undefined. Filter/subtract blends will not work.")
            }

            let wantsFogRayBox = hasRenderableFogVolume()
            // RT splits the world and preserved entities into separate render
            // passes. Preserve world depth on every RT map, including maps
            // without fog, so loaded depth remains defined for entity tests.
            let needsPersistentSceneDepth = wantsFogRayBox || Q3_RTMix() > 0
            let sceneDepth = needsPersistentSceneDepth ? view.device.flatMap { device in
                ensureSceneDepthTexture(device: device,
                                        width: renderW,
                                        height: renderH)
            } : nil
            if let sceneDepth, !upscaleActive {
                // Native path: drive the descriptor's depth from our scene
                // depth (drawable-sized). Upscale path already set depth
                // to upscaleDepthTarget above.
                descriptor.depthAttachment.texture = sceneDepth
                descriptor.depthAttachment.loadAction = .clear
                descriptor.depthAttachment.storeAction = .store
                descriptor.depthAttachment.clearDepth = 1.0
            }

            func encodeLateWorldFogOverlayPass(_ passEncoder: MTLRenderCommandEncoder,
                                               sceneView: Q3MetalSceneView) -> Int {
                guard Q3_RTMix() > 0,
                      let device = view.device,
                      let worldAlphaPipelineState,
                      snapshot.worldCommandCount > 0,
                      let drawsPointer = Q3MetalRenderer_GetWorldDrawCommands(),
                      let vertexBuffer = uploadWorldBuffers(device: device, generation: snapshot.worldGeneration),
                      let indexBuffer = worldIndexBuffer else {
                    return 0
                }

                let draws = UnsafeBufferPointer(start: drawsPointer, count: Int(snapshot.worldCommandCount))
                let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
                let fogOverlayBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_OVERLAY)
                let noFog = UInt32(Q3_METAL_NO_FOG)
                let timeSeconds = snapshot.shaderTime
                let viewProjection = makeWorldViewProjection(sceneView)
                var passWorldUniforms = makeWorldUniforms(sceneView: sceneView,
                                                           viewProjection: viewProjection,
                                                           device: device)

                passEncoder.setFrontFacing(.clockwise)
                passEncoder.setRenderPipelineState(worldAlphaPipelineState)
                // RT blending changes color only; fog reuses raster scene depth.
                passEncoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
                passEncoder.setVertexBytes(&passWorldUniforms,
                                           length: MemoryLayout<WorldUniforms>.stride,
                                           index: 1)
                passEncoder.setFragmentBytes(&passWorldUniforms,
                                             length: MemoryLayout<WorldUniforms>.stride,
                                             index: 1)
                passEncoder.setFragmentSamplerState(worldSamplerState, index: 0)
                passEncoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
                passEncoder.setFragmentTexture(pbrFlatNormalDefault(), index: 2)
                passEncoder.setFragmentTexture(ensurePBREnvCube(), index: 3)
                passEncoder.setFragmentTexture(pbrRoughnessDefault(), index: 4)
                passEncoder.setFragmentTexture(pbrMetallicDefault(), index: 5)
                passEncoder.setFragmentTexture(pbrFlatNormalDefault(), index: 6)
                passEncoder.setFragmentTexture(pbrFlatNormalDefault(), index: 7)
                passEncoder.setFragmentTexture(nil, index: 8)
                passEncoder.setFragmentTexture(pbrFlatNormalDefault(), index: 9)
                Self.bindDlightBlock(snapshot: snapshot,
                                     encoder: passEncoder,
                                     device: device,
                                     index: 2,
                                     extra: currentBakedDlights())
                var pbrWorldFogParams = SIMD4<Float>(0, 0, 0, 0)
                passEncoder.setFragmentBytes(&pbrWorldFogParams, length: 16, index: 3)

                var encoded = 0
                for draw in draws {
                    guard draw.indexCount > 0,
                          (draw.flags & fogOnlyBit) != 0,
                          draw.fogIndex != noFog,
                          let fogs = Q3MetalRenderer_GetWorldFogs(),
                          Int(draw.fogIndex) < Q3MetalRenderer_GetWorldFogCount(),
                          let lightmapTexture = texture(for: draw.lightmapTextureHandle, device: device) else {
                        continue
                    }

                    let fog = fogs.advanced(by: Int(draw.fogIndex)).pointee
                    guard fog.distance > 0 else { continue }
                    let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                    guard stageCount > 0 else { continue }

                    let fogOverlayDraw = (draw.flags & fogOverlayBit) != 0
                    // Only hide the boundary if a requested volume pass replaces it.
                    if fogOverlayDraw && wantsFogRayBox && sceneDepth != nil && fog.hasBounds != 0 {
                        let rawMin = SIMD3<Float>(fog.boundsMin.0, fog.boundsMin.1, fog.boundsMin.2)
                        let rawMax = SIMD3<Float>(fog.boundsMax.0, fog.boundsMax.1, fog.boundsMax.2)
                        let bmin = simd_min(rawMin, rawMax)
                        let bmax = simd_max(rawMin, rawMax)
                        let margin: Float = 0.5
                        if passWorldUniforms.cameraPos.x >= bmin.x - margin,
                           passWorldUniforms.cameraPos.x <= bmax.x + margin,
                           passWorldUniforms.cameraPos.y >= bmin.y - margin,
                           passWorldUniforms.cameraPos.y <= bmax.y + margin,
                           passWorldUniforms.cameraPos.z >= bmin.z - margin,
                           passWorldUniforms.cameraPos.z <= bmax.z + margin {
                            continue
                        }
                    }

                    let stage = Self.worldStage(draw, 0)
                    let chain = Self.fillTcMods(stage)
                    let (tv0, tv1) = Self.tcGenVectors(stage)
                    var fogUniforms = WorldDrawUniforms(
                        tcGen: Float(stage.tcGen),
                        tcModCount: chain.count,
                        rgbGen: 0,
                        alphaGen: 0,
                        blendMode: 2,
                        timeSeconds: timeSeconds,
                        rgbWaveFunc: 0,
                        alphaWaveFunc: 0,
                        tcModType: chain.types,
                        tcModParams0: chain.p0,
                        tcModParams1: chain.p1,
                        tcModParams2: chain.p2,
                        tcModParams3: chain.p3,
                        fogColorDistance: SIMD4<Float>(fog.color.0, fog.color.1, fog.color.2, fog.distance),
                        fogParams: SIMD4<Float>(fog.tcScale, fog.hasSurface != 0 ? 1.0 : 0.0, 0, 0),
                        fogSurface: SIMD4<Float>(fog.surface.0, fog.surface.1, fog.surface.2, fog.surface.3),
                        tcGenVec0: tv0,
                        tcGenVec1: tv1,
                        deformWaveFunc: stage.deformWaveFunc,
                        deformWaveDiv: stage.deformWaveDiv != 0 ? stage.deformWaveDiv : 1.0,
                        deformWaveBase: stage.deformWaveBase,
                        deformWaveAmp: stage.deformWaveAmp,
                        deformWavePhase: stage.deformWavePhase,
                        deformWaveFreq: stage.deformWaveFreq,
                        deformMoveFunc: stage.deformMoveFunc,
                        deformMoveVector: SIMD3(stage.deformMoveVector.0,
                                                stage.deformMoveVector.1,
                                                stage.deformMoveVector.2),
                        deformMoveBase: stage.deformMoveBase,
                        deformMoveAmp: stage.deformMoveAmp,
                        deformMovePhase: stage.deformMovePhase,
                        deformMoveFreq: stage.deformMoveFreq,
                        deformBulgeWidth: stage.deformBulgeWidth,
                        deformBulgeHeight: stage.deformBulgeHeight,
                        deformBulgeSpeed: stage.deformBulgeSpeed,
                        autospriteMode: stage.autospriteMode,
                        debugMode: 0,
                        forceWhiteVertColor: 0,
                        alphaTestThreshold: 0,
                        fogOnly: 1,
                        stageUsesLightmap: 0,
                        drawHasLightmapStage: 0,
                        _pad0: fogOverlayDraw ? 1.0 : 0.0)

                    // Stock FP_EQUAL for surface fog, FP_LE for volume boundaries.
                    passEncoder.setDepthStencilState(ensuredDepthStencilState(
                        fogOverlayDraw ? additiveDepthStencilState : fogEqualDepthStencilState,
                        device: device))
                    passEncoder.setCullMode(fogOverlayDraw ? .none : Self.metalCullMode(for: stage.cullMode))
                    passEncoder.setFragmentTexture(lightmapTexture, index: 0)
                    passEncoder.setFragmentTexture(lightmapTexture, index: 1)
                    passEncoder.setFragmentBytes(&fogUniforms,
                                                 length: MemoryLayout<WorldDrawUniforms>.stride,
                                                 index: 0)
                    passEncoder.setVertexBytes(&fogUniforms,
                                               length: MemoryLayout<WorldDrawUniforms>.stride,
                                               index: 2)
                    if auditCaptureActive {
                        passEncoder.pushDebugGroup("Q3.audit.fog late firstIndex=\(draw.firstIndex) boundary=\(fogOverlayDraw) depth=\(fogOverlayDraw ? "lessEqual" : "equal")")
                    }
                    passEncoder.drawIndexedPrimitives(type: .triangle,
                                                      indexCount: Int(draw.indexCount),
                                                      indexType: .uint32,
                                                      indexBuffer: indexBuffer,
                                                      indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
                    if auditCaptureActive { passEncoder.popDebugGroup() }
                    encoded += 1
                }
                return encoded
            }

            var currentSunShadowTexture: MTLTexture? = nil
            var currentSunShadowMatrix = matrix_identity_float4x4
            if let device = view.device,
               let sceneViewForShadow = Q3MetalRenderer_GetSceneView()?.pointee,
               let shadow = encodeSunShadowMap(commandBuffer: commandBuffer,
                                               device: device,
                                               snapshot: snapshot,
                                               sceneView: sceneViewForShadow) {
                currentSunShadowTexture = shadow.texture
                currentSunShadowMatrix = shadow.matrix
            }

            var portalRenderActive = false
            var activePortalTexture: MTLTexture? = nil
            var activePortalSurface: PortalSurface? = nil
            rtPortalMaterialExclusionActive = false
            if let device = view.device,
               snapshot.worldCommandCount > 0,
               let sceneViewForPortal = Q3MetalRenderer_GetSceneView()?.pointee,
               let portalSurface = currentPortalSurface(),
               hasVisiblePortalDraw(snapshot: snapshot),
               let portalCamera = portalCamera(sceneView: sceneViewForPortal,
                                                  portal: portalSurface),
               let portalTargets = ensurePortalRenderTargets(device: device,
                                                             pixelFormat: view.colorPixelFormat,
                                                             width: max(1, renderW / 2),
                                                             height: max(1, renderH / 2)),
               let portalWorldBuffers = cachedWorldBuffersForPortal(snapshot: snapshot,
                                                                     generation: snapshot.worldGeneration) {
                portalRenderActive = encodePortalWorldPass(commandBuffer: commandBuffer,
                                                           device: device,
                                                           snapshot: snapshot,
                                                           camera: portalCamera,
                                                           colorTexture: portalTargets.color,
                                                           depthTexture: portalTargets.depth,
                                                           worldVertexBuffer: portalWorldBuffers.vertexBuffer,
                                                           worldIndexBuffer: portalWorldBuffers.indexBuffer,
                                                           frameSlot: frameSlot,
                                                           sunShadowTexture: currentSunShadowTexture,
                                                           sunShadowMatrix: currentSunShadowMatrix)
                if portalRenderActive {
                    activePortalTexture = portalTargets.color
                    activePortalSurface = portalSurface
                    let portalLogKey = "\(portalSurface.firstIndex):\(portalSurface.isMirror)"
                    if portalActiveLogKey != portalLogKey {
                        portalActiveLogKey = portalLogKey
                        let msg = String(format: "[Q3-PORTAL] portal view active plane=(origin %.1f %.1f %.1f normal %.3f %.3f %.3f) mirror=%d rt=%dx%d clip=oblique firstIndex=%u destination=(%.1f %.1f %.1f)",
                                         portalSurface.origin.x,
                                         portalSurface.origin.y,
                                         portalSurface.origin.z,
                                         portalSurface.axis0.x,
                                         portalSurface.axis0.y,
                                         portalSurface.axis0.z,
                                         portalSurface.isMirror ? 1 : 0,
                                         portalTargets.color.width,
                                         portalTargets.color.height, portalSurface.firstIndex,
                                         portalSurface.destinationOrigin.x,
                                         portalSurface.destinationOrigin.y,
                                         portalSurface.destinationOrigin.z)
                        print(msg)
                    }
                }
            }
            rtPortalMaterialExclusionActive = portalRenderActive

            if let device = view.device,
               snapshot.worldCommandCount > 0,
               let sceneViewForEnvCube = Q3MetalRenderer_GetSceneView()?.pointee,
               let liveWorldVertexBuffer = uploadWorldBuffers(device: device,
                                                               generation: snapshot.worldGeneration),
               let liveWorldIndexBuffer = worldIndexBuffer {
                frameDiagLiveEnvFace = updateLivePBREnvCube(commandBuffer: commandBuffer,
                                                            device: device,
                                                            snapshot: snapshot,
                                                            sceneView: sceneViewForEnvCube,
                                                            worldVertexBuffer: liveWorldVertexBuffer,
                                                            worldIndexBuffer: liveWorldIndexBuffer,
                                                            frameSlot: frameSlot)
            }

            attachRTPerfSamples(to: descriptor, frame: rtPerfFrame, start: .rasterStart, end: .rasterEnd)
            guard var encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                return
            }
            encoder.label = "Q3.render"
            var rtCompositeForUpscale: MTLTexture? = nil

            // Viewport matches the actual render-target size (RT when
            // upscaling, drawable when native).
            encoder.setViewport(MTLViewport(
                originX: 0,
                originY: 0,
                width: Double(renderW),
                height: Double(renderH),
                znear: 0.0,
                zfar: 1.0
            ))

            if snapshot.worldCommandCount > 0,
               let worldPipelineState,
               let sceneView = Q3MetalRenderer_GetSceneView()?.pointee,
               let worldVertexBuffer = uploadWorldBuffers(device: view.device, generation: snapshot.worldGeneration),
               let worldIndexBuffer {
                let viewProjection = makeWorldViewProjection(sceneView)
                let cameraPos = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
                /* sceneView.viewAxis is a row-major 3x3 in Q3 axis
                 * convention: axis[0]=forward, axis[1]=left,
                 * axis[2]=up. For a screen-right billboard basis we
                 * negate axis[1] to get camera-right. */
                let camRight = SIMD3<Float>(
                    -sceneView.viewAxis.3,
                    -sceneView.viewAxis.4,
                    -sceneView.viewAxis.5)
                let camUp = SIMD3<Float>(
                    sceneView.viewAxis.6,
                    sceneView.viewAxis.7,
                    sceneView.viewAxis.8)
                var worldUniforms = WorldUniforms(
                    viewProjection: viewProjection,
                    cameraPos: cameraPos,
                    cameraRight: camRight,
                    cameraUp: camUp)
                // USD sun pull. ensureRTLightBuffer is cached per-map; this
                // is the raster-path callsite (RT path makes its own call at
                // line ~5004) — needed so r_rt_mix=0 also gets USD sun.
                // rtLightsCPU[0] is sorted to the slot-0 DistantLight when
                // present (kernel contract). When map has no sun the array
                // is empty or slot 0's dirType.w != 0 — we leave sunColor.w
                // at the struct default 0 so MSL falls back to hardcoded dir.
                _ = ensureRTLightBuffer(device: view.device!)
                if rtLightCount > 0,
                   let sun = rtLightsCPU.first,
                   sun.dirType.w == 0 {
                    worldUniforms.sunDir = SIMD3<Float>(sun.dirType.x, sun.dirType.y, sun.dirType.z)
                    worldUniforms.sunIntensity = sun.colorIntensity.w
                    worldUniforms.sunColor = SIMD4<Float>(sun.colorIntensity.x,
                                                          sun.colorIntensity.y,
                                                          sun.colorIntensity.z,
                                                          1.0)
                }
                if let shadowTexture = currentSunShadowTexture, worldUniforms.sunColor.w > 0.5 {
                    worldUniforms.sunShadowMatrix = currentSunShadowMatrix
                    worldUniforms.sunShadowParams = SIMD4<Float>(0.0025, 0.32, 1.0 / Float(max(shadowTexture.width, 1)), 1.0)
                }
                encoder.setRenderPipelineState(worldPipelineState)
                encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: view.device))
                encoder.setFrontFacing(.clockwise)
                // Default: backface cull. Per-stage overrides below.
                encoder.setCullMode(.back)
                encoder.setVertexBuffer(worldVertexBuffer, offset: 0, index: 0)
                encoder.setVertexBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
                // Also bind WorldUniforms at fragment index 1. The sky
                // fragment shader reads `constant WorldUniforms &uniforms
                // [[buffer(1)]]` for cameraPos; without this bind, the
                // read hits undefined memory and produces vertical
                // smear bands across the sky.
                encoder.setFragmentBytes(&worldUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)
                encoder.setFragmentSamplerState(worldSamplerState, index: 0)
                encoder.setFragmentTexture(currentSunShadowTexture, index: 8)
                encoder.setFragmentTexture(activePortalTexture ?? pbrEmissiveDefault(), index: 9)

                // Bind dlight block at fragment buffer(2). Shared across all
                // world draws in this scene — scene-constant, not per-draw.
                Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: view.device, index: 2, extra: currentBakedDlights())

                var worldPassEntryCount = 0
                var worldEncodedDrawCalls = 0
                var worldPassEntryCounts = [Int](repeating: 0, count: 6)
                var worldEncodedDrawCallsByPass = [Int](repeating: 0, count: 6)
                var worldBatchGroupCounts = [Int](repeating: 0, count: 6)
                var worldBatchBuildMs: Double = 0
                var worldBatchCopyMs: Double = 0
                var worldEncodeMs: Double = 0
                if let worldDrawsPointer = Q3MetalRenderer_GetWorldDrawCommands(),
                   let indicesPointer = Q3MetalRenderer_GetWorldIndices() {
                    let _ = indicesPointer
                    let worldDraws = UnsafeBufferPointer(start: worldDrawsPointer, count: Int(snapshot.worldCommandCount))
                    let timeSeconds = snapshot.shaderTime
                    // Atlas animation must keep running even when demo/game shaderTime stalls
                    // or snaps during warmup. Keep UV alignment unchanged; only the frame clock
                    // comes from a monotonic renderer timer and is packed in spriteAtlasParams.w.
                    let atlasTimeSeconds = sceneAnimationClock

                    let skyFlagBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_SKY)
                    let fogOverlayBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_OVERLAY)
                    let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
                    let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
                    let combinedLightmapBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_COMBINED_LIGHTMAP)

                    // Ordered world passes:
                    // 0 = opaque, 1 = filter, 2 = alpha,
                    // 3 = additive (GL_SRC_ALPHA/GL_ONE — alpha-modulated),
                    // 4 = additive-full (GL_ONE/GL_ONE — explosion/glow cores),
                    // 5 = fog overlay pass (post-stage alpha fog).
                    // Sky draws are handled in pass 0 through the sky pipeline
                    // (view-direction spherical projection, no lightmap).
                    var worldPassEntriesByPass = Array(repeating: [WorldPassEntry](), count: 6)
                    if !worldDraws.isEmpty {
                        worldPassEntriesByPass[0].reserveCapacity(worldDraws.count)
                        worldPassEntriesByPass[1].reserveCapacity(worldDraws.count)
                        for pass in 2..<6 {
                            worldPassEntriesByPass[pass].reserveCapacity(max(16, worldDraws.count / 8))
                        }
                    }

                    for drawIndex in 0..<worldDraws.count {
                        let draw = worldDraws[drawIndex]
                        guard draw.indexCount > 0 else { continue }
                        if portalRenderActive && (draw.flags & portalBit) != 0 && draw.firstIndex == activePortalSurface?.firstIndex { continue }

                        if (draw.flags & fogOnlyBit) != 0 {
                            worldPassEntriesByPass[5].append(WorldPassEntry(drawIndex: drawIndex, stageIndex: -2))
                            continue
                        }

                        if (draw.flags & skyFlagBit) != 0 {
                            worldPassEntriesByPass[0].append(WorldPassEntry(drawIndex: drawIndex, stageIndex: -1))
                            continue
                        }

                        let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                        guard stageCount > 0 else { continue }

                        for stageIndex in 0..<stageCount {
                            let stage = Self.worldStage(draw, stageIndex)
                            let drawPass = Self.worldRenderPass(for: stage)
                            worldPassEntriesByPass[drawPass].append(WorldPassEntry(drawIndex: drawIndex, stageIndex: stageIndex))
                        }
                    }
                    worldPassEntryCount = worldPassEntriesByPass.reduce(0) { $0 + $1.count }
                    for pass in 0..<6 {
                        worldPassEntryCounts[pass] = worldPassEntriesByPass[pass].count
                    }
                    let shouldSampleWorldBatchGroups = ((debugFrameCounter &+ 1) % 60) == 0
                    if shouldSampleWorldBatchGroups {
                        for pass in 0...1 {
                            var hashes = Set<UInt64>()
                            hashes.reserveCapacity(min(worldPassEntriesByPass[pass].count, 256))
                            for entry in worldPassEntriesByPass[pass] where entry.stageIndex >= 0 {
                                let d = worldDraws[entry.drawIndex]
                                let s = Self.worldStage(d, entry.stageIndex)
                                hashes.insert(Self.worldBatchHash(draw: d, stage: s, pass: pass))
                            }
                            worldBatchGroupCounts[pass] = hashes.count
                        }
                    }

                    var cWorldBatches = UnsafeBufferPointer<Q3MetalWorldBatchCmd>(start: nil, count: 0)
                    var cWorldBatchIndexBuffer: MTLBuffer?
                    let batchBuildStart = CACurrentMediaTime()
                    let cBatchCount = Int(Q3MetalRenderer_BuildWorldBatches((1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4)))
                    worldBatchBuildMs = (CACurrentMediaTime() - batchBuildStart) * 1000.0
                    let cBatchIndexCount = Int(Q3MetalRenderer_GetWorldBatchIndexCount())
                    if cBatchCount > 0,
                       cBatchIndexCount > 0,
                       let cBatchPointer = Q3MetalRenderer_GetWorldBatches(),
                       let cBatchIndexPointer = Q3MetalRenderer_GetWorldBatchIndices(),
                       let device = view.device,
                       let batchBuffer = ensureWorldBatchIndexBuffer(device: device,
                                                                      indexCount: cBatchIndexCount,
                                                                      slot: frameSlot) {
                        let byteCount = cBatchIndexCount * MemoryLayout<UInt32>.stride
                        let batchCopyStart = CACurrentMediaTime()
                        memcpy(batchBuffer.contents(), cBatchIndexPointer, byteCount)
                        worldBatchCopyMs = (CACurrentMediaTime() - batchCopyStart) * 1000.0
                        cWorldBatches = UnsafeBufferPointer(start: cBatchPointer, count: cBatchCount)
                        cWorldBatchIndexBuffer = batchBuffer
                    }

                    var lastWorldPipelineState: MTLRenderPipelineState?
                    var lastWorldDepthStencilState: MTLDepthStencilState?
                    var lastWorldCullMode: MTLCullMode?
                    var lastWorldFragmentTexture0: MTLTexture?
                    var lastWorldFragmentTexture1: MTLTexture?
                    // The encoder starts with repeat. A clampmap stage must
                    // restore repeat for the next ordinary map stage.
                    var lastWorldSamplerWasClamp: Bool? = false

                    func invalidateWorldStateCache() {
                        lastWorldPipelineState = nil
                        lastWorldDepthStencilState = nil
                        lastWorldCullMode = nil
                        lastWorldFragmentTexture0 = nil
                        lastWorldFragmentTexture1 = nil
                        lastWorldSamplerWasClamp = nil
                    }

                    func setWorldPipelineStateCached(_ state: MTLRenderPipelineState) {
                        if lastWorldPipelineState !== state {
                            encoder.setRenderPipelineState(state)
                            lastWorldPipelineState = state
                        }
                    }

                    func setWorldDepthStencilStateCached(_ state: MTLDepthStencilState?) {
                        if lastWorldDepthStencilState !== state {
                            encoder.setDepthStencilState(state)
                            lastWorldDepthStencilState = state
                        }
                    }

                    func setWorldCullModeCached(_ mode: MTLCullMode) {
                        if lastWorldCullMode != mode {
                            encoder.setCullMode(mode)
                            lastWorldCullMode = mode
                        }
                    }

                    func setWorldFragmentTextureCached(_ texture: MTLTexture?, index: Int) {
                        if index == 0 {
                            if lastWorldFragmentTexture0 !== texture {
                                encoder.setFragmentTexture(texture, index: index)
                                lastWorldFragmentTexture0 = texture
                            }
                        } else if index == 1 {
                            if lastWorldFragmentTexture1 !== texture {
                                encoder.setFragmentTexture(texture, index: index)
                                lastWorldFragmentTexture1 = texture
                            }
                        } else {
                            encoder.setFragmentTexture(texture, index: index)
                        }
                    }

                    func encodeNormalWorldDraw(_ draw: Q3MetalWorldDrawCmd,
                                               _ stage: Q3MetalWorldStage,
                                               _ stageIndex: Int,
                                               _ worldPass: Int,
                                               _ activeIndexBuffer: MTLBuffer,
                                               _ activeIndexOffset: Int,
                                               _ activeIndexCount: Int) -> Bool {
                        if portalRenderActive && (draw.flags & portalBit) != 0 && draw.firstIndex == activePortalSurface?.firstIndex {
                            return false
                        }
                        guard let lightmapTexture = texture(for: draw.lightmapTextureHandle, device: view.device),
                              let baseTexture = texture(for: stage.textureHandle, device: view.device) else {
                            return false
                        }
                        let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                        let drawHasLightmapStage = Self.worldDrawHasLightmapStage(draw)
                        let noFog = UInt32(Q3_METAL_NO_FOG)
                        var fogCD = SIMD4<Float>(0, 0, 0, 0)
                        var fogParams = SIMD4<Float>(0, 0, 0, 0)
                        var fogSurface = SIMD4<Float>(0, 0, 0, 0)
                        if draw.fogIndex != noFog {
                            let count = Q3MetalRenderer_GetWorldFogCount()
                            if Int(draw.fogIndex) < count,
                               let fogs = Q3MetalRenderer_GetWorldFogs() {
                                let f = fogs.advanced(by: Int(draw.fogIndex)).pointee
                                fogCD = SIMD4(f.color.0, f.color.1, f.color.2, f.distance)
                                fogParams = SIMD4(f.tcScale, f.hasSurface != 0 ? 1.0 : 0.0, 0, 0)
                                fogSurface = SIMD4(f.surface.0, f.surface.1, f.surface.2, f.surface.3)
                                /* DIAG: log first time each distinct (fogIndex, color)
                                 * pair shows up so we can determine whether q3dm4's
                                 * "fog changes between visits" is multiple BSP-authored
                                 * fog volumes (expected) or a single volume returning
                                 * varying state (bug). Grep q3_diag.log for FOG-DIAG. */
                                if Coordinator.fogSeen.insert(Int(draw.fogIndex)).inserted {
                                    NSLog("[FOG-DIAG] fogIndex=%d color=(%.3f, %.3f, %.3f) distance=%.1f tcScale=%.3f",
                                          Int(draw.fogIndex), f.color.0, f.color.1, f.color.2, f.distance, f.tcScale)
                                }
                            }
                        }

                        let blendMode = Self.worldBlendClass(for: stage)
                        let drawPass = Self.worldRenderPass(for: stage)
                        guard drawPass == worldPass, stageCount > 0 else { return false }
                        let blendedDepthState = (stage.useLightmap == 0 && stage.depthWrite != 0)
                            ? depthStencilState
                            : additiveDepthStencilState
                        if drawPass == 4, let worldAdditiveFullPipelineState {
                            encoder.setRenderPipelineState(worldAdditiveFullPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveDepthStencilState, device: view.device))
                        } else if drawPass == 3, let worldAdditivePipelineState {
                            encoder.setRenderPipelineState(worldAdditivePipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(additiveDepthStencilState, device: view.device))
                        } else if drawPass == 2, let worldAlphaPipelineState {
                            encoder.setRenderPipelineState(worldAlphaPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(blendedDepthState, device: view.device))
                        } else if drawPass == 1, let worldFilterPipelineState {
                            encoder.setRenderPipelineState(worldFilterPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(blendedDepthState, device: view.device))
                        } else {
                            encoder.setRenderPipelineState(worldPipelineState)
                            encoder.setDepthStencilState(ensuredDepthStencilState(depthStencilState, device: view.device))
                        }
                        encoder.setCullMode(Self.metalCullMode(for: stage.cullMode))
                        setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                                   lastWasClamp: &lastWorldSamplerWasClamp)
                        let alphaTest = Self.alphaTestThreshold(for: stage.alphaFunc)
                        // RING-DIAG (non-cached path): one-shot per
                        // (handle, drawPass) for any stage whose texture name
                        // contains "center2trn". Confirms the draw actually
                        // reaches the encoder, and whether the alpha pipeline
                        // got chosen vs the opaque fallback (when
                        // worldAlphaPipelineState is nil).
                        do {
                            let h = stage.textureHandle
                            let key = (UInt64(h) << 8) | UInt64(drawPass & 0xFF)
                            if !loggedRingDiagKeys.contains(key),
                               let cName = Q3MetalRenderer_GetTextureName(h) {
                                let name = String(cString: cName)
                                if name.contains("center2trn") {
                                    loggedRingDiagKeys.insert(key)
                                    let pipeChosen: String
                                    if drawPass == 2 && worldAlphaPipelineState != nil { pipeChosen = "alpha" }
                                    else if drawPass == 2 { pipeChosen = "OPAQUE-FALLBACK(alphaNil)" }
                                    else if drawPass == 1 && worldFilterPipelineState != nil { pipeChosen = "filter" }
                                    else { pipeChosen = "other(\(drawPass))" }
                                    pbrLog("[RING-DIAG] center2trn nonCached pass=\(drawPass) blendMode=\(blendMode) useLightmap=\(stage.useLightmap) depthWrite=\(stage.depthWrite) alphaFunc=\(stage.alphaFunc) alphaTest=\(alphaTest) tcModCount=\(stage.tcModCount) pipelineChosen=\(pipeChosen) handle=\(h) name='\(name)'")
                                }
                            }
                        }
                        let chain = worldTcModChain(for: stage, drawFlags: draw.flags)
                        let (tv0, tv1) = Self.tcGenVectors(stage)
                        var drawUniforms = WorldDrawUniforms(
                            tcGen: stage.useLightmap != 0 ? Float(4) : Float(stage.tcGen),
                            tcModCount: chain.count,
                            rgbGen: Float(stage.rgbGen),
                            alphaGen: Float(stage.alphaGen),
                            blendMode: Float(blendMode),
                            timeSeconds: timeSeconds,
                            rgbWaveFunc: stage.rgbWaveFunc,
                            alphaWaveFunc: stage.alphaWaveFunc,
                            tcModType: chain.types,
                            tcModParams0: chain.p0,
                            tcModParams1: chain.p1,
                            tcModParams2: chain.p2,
                            tcModParams3: chain.p3,
                            rgbWaveParams: SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp, stage.rgbWavePhase, stage.rgbWaveFreq),
                            alphaWaveParams: SIMD4(stage.alphaWaveBase, stage.alphaWaveAmp, stage.alphaWavePhase, stage.alphaWaveFreq),
                            // rgbGen const (4) / alphaGen const stages: the C
                            // parser fills these (identity when not const), so
                            // pass them through — hardcoding (1,1,1,1) made
                            // const-tinted stages render white.
                            rgbConstColor: SIMD4(stage.rgbConstColor.0,
                                                 stage.rgbConstColor.1,
                                                 stage.rgbConstColor.2,
                                                 stage.alphaConst),
                            entityColor: SIMD4(1, 1, 1, 1),
                            fogColorDistance: fogCD,
                            fogParams: fogParams,
                            fogSurface: fogSurface,
                            tcGenVec0: tv0,
                            tcGenVec1: tv1,
                            deformWaveFunc: stage.deformWaveFunc,
                            deformWaveDiv: stage.deformWaveDiv != 0 ? stage.deformWaveDiv : 1.0,
                            deformWaveBase: stage.deformWaveBase,
                            deformWaveAmp: stage.deformWaveAmp,
                            deformWavePhase: stage.deformWavePhase,
                            deformWaveFreq: stage.deformWaveFreq,
                            deformMoveFunc: stage.deformMoveFunc,
                            deformMoveVector: SIMD3(stage.deformMoveVector.0,
                                                    stage.deformMoveVector.1,
                                                    stage.deformMoveVector.2),
                            deformMoveBase: stage.deformMoveBase,
                            deformMoveAmp: stage.deformMoveAmp,
                            deformMovePhase: stage.deformMovePhase,
                            deformMoveFreq: stage.deformMoveFreq,
                            deformBulgeWidth: stage.deformBulgeWidth,
                            deformBulgeHeight: stage.deformBulgeHeight,
                            deformBulgeSpeed: stage.deformBulgeSpeed,
                            autospriteMode: stage.autospriteMode,
                            // r_world_debug_mode cvar: 0=normal, 1=base, 2=lightmap, 3=UV1, 4=vertex color.
                            // Replaces compile-time `Coordinator.worldDebugMode` constant.
                            debugMode: Float(Q3_WorldDebugMode()),
                            forceWhiteVertColor: 0,
                            alphaTestThreshold: alphaTest,
                            fogOnly: 0,
                            stageUsesLightmap: stage.useLightmap != 0 ? 1.0 : 0.0,
                            drawHasLightmapStage: drawHasLightmapStage ? 1.0 : 0.0,
                            pbrRoughness: stage.pbrRoughness,
                            pbrMetallic: stage.pbrMetallic,
                            _pad0: (draw.flags & combinedLightmapBit) != 0 ? 1.0 : 0.0
                        )
                        let materialHandle = worldOwnerMaterialHandle(for: draw, stageIndex: stageIndex, stage: stage)
                        let classicRelief = isClassicReliefStage(stage, drawFlags: draw.flags)
                        let worldSelection = (stage.useLightmap == 0 && (draw.flags & (UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS) | UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS))) == 0)
                            ? worldTextureSelectionForPBRDebug(handle: stage.textureHandle, fallback: baseTexture, stage: stage, materialHandle: materialHandle)
                            : WorldTextureSelection(texture: baseTexture, useWorldPBR: false, classicFX: false, atlasParams: nil, materialHandle: stage.textureHandle)
                        encoder.setFragmentTexture(worldSelection.texture, index: 0)
                        encoder.setFragmentTexture(lightmapTexture, index: 1)
                        // FX/alpha/additive/tcMod stages must stay in the authored
                        // Q3 shader path. For real world PBR, bind the material's
                        // own normal/roughness/metallic maps instead of the old
                        // global generic metal-plate normal; that was making the
                        // world read noisy/flat and unlike the Remix reference.
                        // Q3.world pipeline declares normal/roughness/metallic
                        // as required slots. Mirror the entity fix: never nil,
                        // always fall back to the 1×1 defaults so Metal
                        // validation doesn't flag "missing binding" and MSL
                        // sees defined data. envCube falls back to the
                        // procedural cube via ensurePBREnvCube().
                        let worldNormalTex = (worldSelection.useWorldPBR || classicRelief)
                            ? (pbrNormalTexture(for: worldSelection.materialHandle, allowGenericFallback: false) ?? pbrFlatNormalDefault())
                            : pbrFlatNormalDefault()
                        encoder.setFragmentTexture(worldNormalTex, index: 2)
                        drawUniforms.normalDecodeParams.x = normalDecodeMode(worldNormalTex)
                        if worldSelection.useWorldPBR && Q3_PBRIBLEnabled() != 0 && Q3_PBRWorldEnabled() != 0 {
                            encoder.setFragmentTexture(ensurePBREnvCube(), index: 3)
                            encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
                            encoder.setFragmentTexture(pbrRoughnessTexture(for: worldSelection.materialHandle) ?? pbrRoughnessDefault(), index: 4)
                            encoder.setFragmentTexture(pbrMetallicTexture(for: worldSelection.materialHandle) ?? pbrMetallicDefault(), index: 5)
                        } else {
                            encoder.setFragmentTexture(ensurePBREnvCube(), index: 3)
                            encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
                            encoder.setFragmentTexture(pbrRoughnessDefault(), index: 4)
                            encoder.setFragmentTexture(pbrMetallicDefault(), index: 5)
                        }
                        // Emissive slot @ 6 — always bound (default 1×1 zero
                        // when material ships no emissive DDS). drawUniforms.
                        // emissiveParams carries (color, intensity); MSL
                        // gates the sample + add on intensity > 0.
                        let worldEmissiveTex = pbrEmissiveTexture(for: worldSelection.materialHandle) ?? pbrEmissiveDefault()
                        encoder.setFragmentTexture(worldEmissiveTex, index: 6)
                        drawUniforms.emissiveParams = (draw.flags & (UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS) | UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS))) == 0 ? emissiveParamsForPBRMaterial(handle: worldSelection.materialHandle) : SIMD4<Float>(repeating: 0)
                        // Height/parallax slot @ 7 — only active (scale > 0)
                        // when the material ships a real height DDS. Log both
                        // the active and fallthrough paths so q3_diag shows
                        // exactly where authored height data drops out.
                        let heightTex = (worldSelection.useWorldPBR || classicRelief) ? pbrHeightTexture(for: worldSelection.materialHandle) : nil
                        let parallaxScale: Float = (heightTex == nil) ? 0.0 : Q3_PBRParallaxScale()
                        let parallaxTint: Float = (heightTex == nil || Q3_PBRParallaxTint() == 0) ? 0.0 : 1.0
                        logParallaxBind(handle: worldSelection.materialHandle,
                                        stage: stage,
                                        selection: worldSelection,
                                        heightTex: heightTex,
                                        scale: parallaxScale,
                                        site: "primary")
                        if let heightTex {
                            encoder.setFragmentTexture(heightTex, index: 7)
                            drawUniforms.parallaxParams = SIMD4<Float>(parallaxScale, 0, 0, parallaxTint)
                        } else {
                            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)
                            drawUniforms.parallaxParams = SIMD4<Float>(0, 0, 0, 0)
                        }
                        var pbrWorldParams = SIMD4<Float>(
                            (worldSelection.useWorldPBR && Q3_PBRWorldEnabled() != 0) ? 1.0 : 0.0,
                            Q3_PBRWorldAmbientBoost(),
                            Q3_PBRWorldSpecBoost(),
                            Q3_PBRWorldClassMatchEnabled() != 0 ? 1.0 : 0.0)
                        encoder.setFragmentBytes(&pbrWorldParams, length: 16, index: 3)
                        // Phase 2 atlas wiring. When the bound world handle
                        // has RTX Remix sprite-sheet metadata (or a targeted
                        // compatibility fallback), surface cols/rows/fps to the
                        // MSL fragment so it sub-rect-samples the current frame.
                        // Non-atlas materials leave x=0, keeping the atlas branch off.
                        drawUniforms.spriteAtlasParams = worldSelection.atlasParams
                            ?? (worldSelection.useWorldPBR ? pbrSpriteAtlasParams(for: worldSelection.materialHandle, atlasTime: atlasTimeSeconds) : SIMD4<Float>(0, 0, 0, 0))
                        bindClassicMaskedAdditive(draw, stage: stage, device: view.device,
                                                  encoder: encoder, uniforms: &drawUniforms)
                        encoder.setFragmentBytes(&drawUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 0)
                        encoder.setVertexBytes(&drawUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 2)
                        if auditCaptureActive {
                            encoder.pushDebugGroup("Q3.audit.world pass=\(worldPass) stage=\(stageIndex) tex=\(textureNameForLog(stage.textureHandle)) t=\(drawUniforms.timeSeconds)")
                        }
                        encoder.drawIndexedPrimitives(
                            type: .triangle,
                            indexCount: activeIndexCount,
                            indexType: .uint32,
                            indexBuffer: activeIndexBuffer,
                            indexBufferOffset: activeIndexOffset
                        )
                        if auditCaptureActive { encoder.popDebugGroup() }
                        return true
                    }

                    let worldEncodeStart = CACurrentMediaTime()
                    // Pass dispatch order — NOT the same as pass-index numbering.
                    // Pass indices stay: 0=opaque, 1=filter/lightmap, 2=alpha,
                    // 3=additive(src-alpha), 4=additive-full(ONE/ONE), 5=fog.
                    // But we DISPATCH filter/lightmap (1) AFTER alpha/additive
                    // (2,3,4) so multi-stage shaders that author their lightmap
                    // as the final stage (e.g. textures/gothic_floor/center2trn
                    // = fireswirl base + 2x center2trn alpha overlays + $lightmap)
                    // get the Q3-correct composite order
                    //   fire → alpha overlay → alpha overlay → lightmap modulate
                    // instead of the previous lightmap-too-early
                    //   fire → lightmap → alpha overlay (overlays unlit, ring
                    // never gets the lightmap multiply).
                    // For 2-stage opaque+lightmap shaders the result is identical
                    // (no surface has touched those pixels between pass 0 and
                    // the later pass 1).
                    let worldPassOrder = [0, 2, 3, 4, 1, 5]
                    for worldPass in worldPassOrder {
                        if worldPass == 5 && Q3_RTMix() > 0 {
                            continue
                        }
                        let passEntries = worldPassEntriesByPass[worldPass]
                        let useCWorldBatchesForPass = cWorldBatchIndexBuffer != nil && worldPass <= 4
                        if false && worldPass <= 1 && !passEntries.contains(where: { $0.stageIndex < 0 }) {
                            var batches: [WorldIndexBatch] = []
                            batches.reserveCapacity(128)
                            var buckets: [UInt64: [Int]] = [:]
                            buckets.reserveCapacity(128)
                            var entryBatchIndices = [Int](repeating: -1, count: passEntries.count)
                            var totalBatchIndexCount = 0

                            for (entryOrdinal, entry) in passEntries.enumerated() {
                                let draw = worldDraws[entry.drawIndex]
                                guard entry.stageIndex >= 0,
                                      entry.stageIndex < min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES)),
                                      draw.indexCount > 0 else { continue }
                                let stage = Self.worldStage(draw, entry.stageIndex)
                                let key = Self.worldBatchHash(draw: draw, stage: stage, pass: worldPass)
                                var batchIndex: Int? = nil
                                if let candidates = buckets[key] {
                                    for candidate in candidates {
                                        let b = batches[candidate]
                                        let bd = worldDraws[b.drawIndex]
                                        let bs = Self.worldStage(bd, b.stageIndex)
                                        if Self.worldDrawsCanBatch(bd,
                                                                   stage: bs,
                                                                   nextDraw: draw,
                                                                   nextStage: stage,
                                                                   pass: worldPass) {
                                            batchIndex = candidate
                                            break
                                        }
                                    }
                                }
                                if batchIndex == nil {
                                    let newIndex = batches.count
                                    batches.append(WorldIndexBatch(drawIndex: entry.drawIndex,
                                                                  stageIndex: entry.stageIndex,
                                                                  firstMergedIndex: 0,
                                                                  indexCount: 0))
                                    buckets[key, default: []].append(newIndex)
                                    batchIndex = newIndex
                                }
                                let srcCount = Int(draw.indexCount)
                                if let bi = batchIndex {
                                    entryBatchIndices[entryOrdinal] = bi
                                    batches[bi].indexCount += srcCount
                                    totalBatchIndexCount += srcCount
                                }
                            }

                            if !batches.isEmpty,
                               let device = view.device,
                               let batchedIndexBuffer = ensureWorldBatchIndexBuffer(device: device,
                                                                                    indexCount: totalBatchIndexCount,
                                                                                    slot: frameSlot) {
                                var runningIndex = 0
                                for batchIndex in batches.indices {
                                    batches[batchIndex].firstMergedIndex = runningIndex
                                    runningIndex += batches[batchIndex].indexCount
                                }
                                var batchWriteCursors = batches.map { $0.firstMergedIndex }
                                worldBatchIndexScratch.removeAll(keepingCapacity: true)
                                worldBatchIndexScratch.reserveCapacity(totalBatchIndexCount)
                                if totalBatchIndexCount > 0 {
                                    worldBatchIndexScratch.append(contentsOf: repeatElement(0, count: totalBatchIndexCount))
                                }
                                if totalBatchIndexCount > 0 {
                                    worldBatchIndexScratch.withUnsafeMutableBufferPointer { dst in
                                        guard let dstBase = dst.baseAddress else { return }
                                        for (entryOrdinal, entry) in passEntries.enumerated() {
                                            let bi = entryBatchIndices[entryOrdinal]
                                            guard bi >= 0 else { continue }
                                            let draw = worldDraws[entry.drawIndex]
                                            let srcCount = Int(draw.indexCount)
                                            guard srcCount > 0 else { continue }
                                            let writeIndex = batchWriteCursors[bi]
                                            memcpy(dstBase.advanced(by: writeIndex),
                                                   indicesPointer.advanced(by: Int(draw.firstIndex)),
                                                   srcCount * MemoryLayout<UInt32>.stride)
                                            batchWriteCursors[bi] = writeIndex + srcCount
                                        }
                                    }
                                }
                                let byteCount = totalBatchIndexCount * MemoryLayout<UInt32>.stride
                                if byteCount > 0 {
                                    worldBatchIndexScratch.withUnsafeBytes { src in
                                        memcpy(batchedIndexBuffer.contents(), src.baseAddress!, byteCount)
                                    }
                                }
                                for batch in batches where batch.indexCount > 0 {
                                    let draw = worldDraws[batch.drawIndex]
                                    let stage = Self.worldStage(draw, batch.stageIndex)
                                    if encodeNormalWorldDraw(draw,
                                                             stage,
                                                             batch.stageIndex,
                                                             worldPass,
                                                             batchedIndexBuffer,
                                                             batch.firstMergedIndex * MemoryLayout<UInt32>.stride,
                                                             batch.indexCount) {
                                        worldEncodedDrawCalls += 1
                                        worldEncodedDrawCallsByPass[worldPass] += 1
                                    }
                                }
                                continue
                            }
                        }
                        var entryCursor = 0
                        while entryCursor < passEntries.count {
                        let entry = passEntries[entryCursor]
                        let drawIndex = entry.drawIndex
                        let draw = worldDraws[drawIndex]
                        let isSky = (draw.flags & skyFlagBit) != 0
                        if (draw.flags & fogOnlyBit) != 0 && worldPass != 5 {
                            entryCursor += 1
                            continue
                        }
                        if isSky {
                            // Only emit sky during the opaque pass to avoid
                            // duplicated draws across 4 pass iterations.
                            if worldPass != 0 {
                                entryCursor += 1
                                continue
                            }
                            guard let skyPipelineState, let skyDepthStencilState else {
                                entryCursor += 1
                                continue
                            }
                            let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                            guard stageCount > 0 else {
                                entryCursor += 1
                                continue
                            }

                            // One-shot diagnostic: log the sky draw's stage
                            // layout so we can confirm killsky (stage0=base,
                            // stage1=additive cloud overlay) is wired end-to-end.
                            if !skyStagesLogged {
                                skyStagesLogged = true
                                print("[Metal] sky draw stageCount=\(stageCount) flags=0x\(String(draw.flags, radix: 16))")
                                for i in 0..<stageCount {
                                    let s = Self.worldStage(draw, i)
                                    let m0 = s.tcMods.0
                                    print("[Metal]   sky stage \(i): tex=\(s.textureHandle) blend=\(s.blendMode) tcModCount=\(s.tcModCount) tcMod0.type=\(m0.type) tcMod0.params=(\(m0.params.0),\(m0.params.1),\(m0.params.2),\(m0.params.3))")
                                }
                            }

                            // Render each sky stage in order. Stage 0 is the
                            // base sky (opaque through the sky pipeline with
                            // depth-write off). Subsequent stages are overlays
                            // — killsky spec sheet stage 1 is GL_ONE/GL_ONE
                            // additive. Use the stage's blendMode to decide.
                            var skyDrawCalls = 0
                            for stageIndex in 0..<stageCount {
                                let stage = Self.worldStage(draw, stageIndex)
                                guard let skyStageTexture = texture(for: stage.textureHandle, device: view.device) else {
                                    continue
                                }
                                /* Strict blend split — NEVER merge 1 and 5. */
                                let skyBlend = Self.worldBlendClass(for: stage)
                                let isAdditiveAlpha = skyBlend == 1
                                let isAdditiveFull  = skyBlend == 5
                                let pipeline: MTLRenderPipelineState
                                if isAdditiveFull, let p = skyAdditiveFullPipelineState {
                                    pipeline = p
                                } else if isAdditiveAlpha, let p = skyAdditiveAlphaPipelineState {
                                    pipeline = p
                                } else {
                                    pipeline = skyPipelineState
                                }
                                encoder.setRenderPipelineState(pipeline)
                                encoder.setDepthStencilState(skyDepthStencilState)
                                // Sky shaders commonly specify 'cull disable'
                                // to render the sky sphere inside-out; honour
                                // per-stage cullMode just like world stages.
                                encoder.setCullMode(Self.metalCullMode(for: stage.cullMode))
                                let skyChain = Self.fillTcMods(stage)
                                let (skyTV0, skyTV1) = Self.tcGenVectors(stage)
                                // Sky never receives fog — fogColorDistance=0.
                                var skyDrawUniforms = WorldDrawUniforms(
                                    tcGen: Float(stage.tcGen),
                                    tcModCount: skyChain.count,
                                    rgbGen: Float(stage.rgbGen),
                                    alphaGen: Float(stage.alphaGen),
                                    blendMode: Float(skyBlend),
                                    timeSeconds: timeSeconds,
                                    rgbWaveFunc: stage.rgbWaveFunc,
                                    alphaWaveFunc: stage.alphaWaveFunc,
                                    tcModType: skyChain.types,
                                    tcModParams0: skyChain.p0,
                                    tcModParams1: skyChain.p1,
                                    tcModParams2: skyChain.p2,
                                    tcModParams3: skyChain.p3,
                                    rgbWaveParams: SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp, stage.rgbWavePhase, stage.rgbWaveFreq),
                                    alphaWaveParams: SIMD4(stage.alphaWaveBase, stage.alphaWaveAmp, stage.alphaWavePhase, stage.alphaWaveFreq),
                                    fogColorDistance: SIMD4<Float>(0, 0, 0, 0),
                                    tcGenVec0: skyTV0,
                                    tcGenVec1: skyTV1,
                                    deformMoveFunc: stage.deformMoveFunc,
                                    deformMoveVector: SIMD3(stage.deformMoveVector.0,
                                                            stage.deformMoveVector.1,
                                                            stage.deformMoveVector.2),
                                    deformMoveBase: stage.deformMoveBase,
                                    deformMoveAmp: stage.deformMoveAmp,
                                    deformMovePhase: stage.deformMovePhase,
                                    deformMoveFreq: stage.deformMoveFreq,
                                    deformBulgeWidth: stage.deformBulgeWidth,
                                    deformBulgeHeight: stage.deformBulgeHeight,
                                    deformBulgeSpeed: stage.deformBulgeSpeed,
                                    debugMode: 0,
                                    forceWhiteVertColor: 0,
                                    alphaTestThreshold: 0,
                                    _pad0: 0
                                )
                                setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                                           lastWasClamp: &lastWorldSamplerWasClamp)
                                encoder.setFragmentTexture(skyStageTexture, index: 0)
                                encoder.setFragmentBytes(&skyDrawUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 0)
                                encoder.drawIndexedPrimitives(
                                    type: .triangle,
                                    indexCount: Int(draw.indexCount),
                                    indexType: .uint32,
                                    indexBuffer: worldIndexBuffer,
                                    indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride
                                )
                                skyDrawCalls += 1
                            }
                            worldEncodedDrawCalls += skyDrawCalls
                            worldEncodedDrawCallsByPass[worldPass] += skyDrawCalls
                            invalidateWorldStateCache()
                            entryCursor += 1
                            continue
                        }
                        if useCWorldBatchesForPass {
                            entryCursor += 1
                            continue
                        }
                        guard let lightmapTexture = texture(for: draw.lightmapTextureHandle, device: view.device) else {
                            entryCursor += 1
                            continue
                        }
                        let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                        guard stageCount > 0 else {
                            entryCursor += 1
                            continue
                        }
                        /* Identity flag: true if any stage in this draw
                         * binds the lightmap. C-side no longer sets
                         * Q3_METAL_WORLD_DRAWFLAG_LIGHTMAP_MULTIPLY, so
                         * detect directly from per-stage useLightmap.
                         * Kept as metadata for diagnostics; NOT consumed
                         * by the world fragment's rgbGen/alphaGen path. */
                        let drawHasLightmapStage = (0..<stageCount).contains { Self.worldStage(draw, $0).useLightmap != 0 }
                        let noFog = UInt32(Q3_METAL_NO_FOG)
                        var fogCD = SIMD4<Float>(0, 0, 0, 0)
                        var fogParams = SIMD4<Float>(0, 0, 0, 0)
                        var fogSurface = SIMD4<Float>(0, 0, 0, 0)
                        var fogHasBounds: UInt32 = 0
                        var fogBoundsMin = SIMD3<Float>(0, 0, 0)
                        var fogBoundsMax = SIMD3<Float>(0, 0, 0)
                        if draw.fogIndex != noFog {
                            let count = Q3MetalRenderer_GetWorldFogCount()
                            if Int(draw.fogIndex) < count,
                               let fogs = Q3MetalRenderer_GetWorldFogs() {
                                let f = fogs.advanced(by: Int(draw.fogIndex)).pointee
                                fogCD = SIMD4(f.color.0, f.color.1, f.color.2, f.distance)
                                fogParams = SIMD4(f.tcScale, f.hasSurface != 0 ? 1.0 : 0.0, 0, 0)
                                fogSurface = SIMD4(f.surface.0, f.surface.1, f.surface.2, f.surface.3)
                                fogHasBounds = f.hasBounds
                                fogBoundsMin = SIMD3<Float>(f.boundsMin.0, f.boundsMin.1, f.boundsMin.2)
                                fogBoundsMax = SIMD3<Float>(f.boundsMax.0, f.boundsMax.1, f.boundsMax.2)
                            }
                        }
                        if worldPass == 5 {
                            /* Render any FOG_ONLY draw on pass 5. */
                            guard fogCD.w > 0,
                                  (draw.flags & fogOnlyBit) != 0,
                                  let worldAlphaPipelineState else {
                                entryCursor += 1
                                continue
                            }
                            let fogOverlayDraw = (draw.flags & fogOverlayBit) != 0
                            // Suppress a boundary only when the volume pass will replace it.
                            // Classic raster must retain the authored boundary from inside too.
                            if fogOverlayDraw && wantsFogRayBox && sceneDepth != nil && fogHasBounds != 0 {
                                let bmin = simd_min(fogBoundsMin, fogBoundsMax)
                                let bmax = simd_max(fogBoundsMin, fogBoundsMax)
                                let margin: Float = 0.5
                                if worldUniforms.cameraPos.x >= bmin.x - margin,
                                   worldUniforms.cameraPos.x <= bmax.x + margin,
                                   worldUniforms.cameraPos.y >= bmin.y - margin,
                                   worldUniforms.cameraPos.y <= bmax.y + margin,
                                   worldUniforms.cameraPos.z >= bmin.z - margin,
                                   worldUniforms.cameraPos.z <= bmax.z + margin {
                                    let fogKey = Int(draw.fogIndex)
                                    if fogOverlayInsideClipLogged.insert(fogKey).inserted {
                                        NSLog("[Q3-FOG] clipped fog overlay inside bounds fogIndex=%d bounds=(%.0f,%.0f,%.0f)-(%.0f,%.0f,%.0f)",
                                              fogKey, bmin.x, bmin.y, bmin.z, bmax.x, bmax.y, bmax.z)
                                    }
                                    entryCursor += 1
                                    continue
                                }
                            }
                            let stage = Self.worldStage(draw, 0)
                            let chain = Self.fillTcMods(stage)
                            let (tv0, tv1) = Self.tcGenVectors(stage)
                            var fogUniforms = WorldDrawUniforms(
                                tcGen: Float(stage.tcGen),
                                tcModCount: chain.count,
                                rgbGen: 0,
                                alphaGen: 0,
                                blendMode: 2,
                                timeSeconds: timeSeconds,
                                rgbWaveFunc: 0,
                                alphaWaveFunc: 0,
                                tcModType: chain.types,
                                tcModParams0: chain.p0,
                                tcModParams1: chain.p1,
                                tcModParams2: chain.p2,
                                tcModParams3: chain.p3,
                                fogColorDistance: fogCD,
                                fogParams: fogParams,
                                fogSurface: fogSurface,
                                tcGenVec0: tv0,
                                tcGenVec1: tv1,
                                deformWaveFunc: stage.deformWaveFunc,
                                deformWaveDiv: stage.deformWaveDiv != 0
                                    ? stage.deformWaveDiv : 1.0,
                                deformWaveBase: stage.deformWaveBase,
                                deformWaveAmp: stage.deformWaveAmp,
                                deformWavePhase: stage.deformWavePhase,
                                deformWaveFreq: stage.deformWaveFreq,
                                deformMoveFunc: stage.deformMoveFunc,
                                deformMoveVector: SIMD3(stage.deformMoveVector.0,
                                                        stage.deformMoveVector.1,
                                                        stage.deformMoveVector.2),
                                deformMoveBase: stage.deformMoveBase,
                                deformMoveAmp: stage.deformMoveAmp,
                                deformMovePhase: stage.deformMovePhase,
                                deformMoveFreq: stage.deformMoveFreq,
                                deformBulgeWidth: stage.deformBulgeWidth,
                                deformBulgeHeight: stage.deformBulgeHeight,
                                deformBulgeSpeed: stage.deformBulgeSpeed,
                                autospriteMode: stage.autospriteMode,
                                debugMode: 0,
                                forceWhiteVertColor: 0,
                                alphaTestThreshold: 0,
                                fogOnly: 1,
                                stageUsesLightmap: 0,
                                drawHasLightmapStage: 0,
                                _pad0: (draw.flags & fogOverlayBit) != 0 ? 1.0 : 0.0
                            )
                            encoder.setRenderPipelineState(worldAlphaPipelineState)
                            // Match stock FP_EQUAL on surfaces and FP_LE on boundaries.
                            encoder.setDepthStencilState(ensuredDepthStencilState(
                                fogOverlayDraw ? additiveDepthStencilState : fogEqualDepthStencilState,
                                device: view.device))
                            if fogOverlayDraw {
                                encoder.setCullMode(.none)
                            } else {
                                encoder.setCullMode(Self.metalCullMode(for: stage.cullMode))
                            }
                            // Fog uses its existing repeat sampler, independent of the prior stage.
                            setWorldSamplerStateCached(clamp: false, encoder: encoder,
                                                       lastWasClamp: &lastWorldSamplerWasClamp)
                            encoder.setFragmentTexture(lightmapTexture, index: 0)
                            encoder.setFragmentTexture(lightmapTexture, index: 1)
                            // Fog overlay path — bind PBR-slot defaults (not
                            // nil) so the world pipeline's required slots
                            // 2/3/4/5 stay satisfied. Pipeline shader uses
                            // pbrWorldParams.x to skip the PBR block; the
                            // bound defaults are no-ops for fog rendering.
                            encoder.setFragmentTexture(pbrFlatNormalDefault(), index: 2)
                            encoder.setFragmentTexture(ensurePBREnvCube(), index: 3)
                            encoder.setFragmentTexture(pbrRoughnessDefault(), index: 4)
                            encoder.setFragmentTexture(pbrMetallicDefault(), index: 5)
                            // Fog overlay never emits emissive; bind the
                            // zero default and let drawUniforms.emissiveParams
                            // stay at (1,1,1,0) so the MSL gate skips.
                            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 6)
                            // Height slot @7: default; fogUniforms leaves
                            // parallaxParams at 0 so the MSL block skips.
                            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)
                            var pbrWorldFogParams = SIMD4<Float>(
                                0.0,
                                Q3_PBRWorldAmbientBoost(),
                                Q3_PBRWorldSpecBoost(),
                                0.0)
                            encoder.setFragmentBytes(&pbrWorldFogParams, length: 16, index: 3)
                            encoder.setFragmentBytes(&fogUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 0)
                            encoder.setVertexBytes(&fogUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 2)
                            if auditCaptureActive {
                                encoder.pushDebugGroup("Q3.audit.fog raster firstIndex=\(draw.firstIndex) boundary=\(fogOverlayDraw) depth=\(fogOverlayDraw ? "lessEqual" : "equal")")
                            }
                            encoder.drawIndexedPrimitives(
                                type: .triangle,
                                indexCount: Int(draw.indexCount),
                                indexType: .uint32,
                                indexBuffer: worldIndexBuffer,
                                indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride
                            )
                            if auditCaptureActive { encoder.popDebugGroup() }
                            worldEncodedDrawCalls += 1
                            worldEncodedDrawCallsByPass[worldPass] += 1
                            invalidateWorldStateCache()
                            entryCursor += 1
                            continue
                        }
                        let stageIndex = entry.stageIndex
                        guard stageIndex >= 0 && stageIndex < stageCount else {
                            entryCursor += 1
                            continue
                        }
                            let stage = Self.worldStage(draw, stageIndex)
                            let blendMode = Self.worldBlendClass(for: stage)
                            let drawPass = Self.worldRenderPass(for: stage)
                            guard drawPass == worldPass else {
                                entryCursor += 1
                                continue
                            }
                            guard let baseTexture = texture(for: stage.textureHandle, device: view.device) else {
                                entryCursor += 1
                                continue
                            }
                            // Per-stage depth-write override. Q3 shaders
                            // can carry an explicit `depthwrite` keyword
                            // even on a blended stage (e.g. q3dm6's
                            // blocks17gwater), which ioq3 maps to
                            // GLS_DEPTHMASK_TRUE. Without honoring this
                            // bit, blended water/grate floors that author
                            // depthwrite to occlude correctly leak the
                            // chamber below through the surface.
                            // Pick the depth-write-ON state for blended
                            // stages with depthWrite=1; depth-read-only
                            // (additiveDepthStencilState) otherwise.
                            let blendedDepthState = (stage.useLightmap == 0 && stage.depthWrite != 0)
                                ? depthStencilState
                                : additiveDepthStencilState
                            if drawPass == 4, let worldAdditiveFullPipelineState {
                                /* GL_ONE/GL_ONE — distinct pipeline from
                                 * alpha-modulated additive. */
                                setWorldPipelineStateCached(worldAdditiveFullPipelineState)
                                setWorldDepthStencilStateCached(ensuredDepthStencilState(additiveDepthStencilState, device: view.device))
                            } else if drawPass == 3, let worldAdditivePipelineState {
                                setWorldPipelineStateCached(worldAdditivePipelineState)
                                setWorldDepthStencilStateCached(ensuredDepthStencilState(additiveDepthStencilState, device: view.device))
                            } else if drawPass == 2, let worldAlphaPipelineState {
                                setWorldPipelineStateCached(worldAlphaPipelineState)
                                setWorldDepthStencilStateCached(ensuredDepthStencilState(blendedDepthState, device: view.device))
                            } else if drawPass == 1, let worldFilterPipelineState {
                                setWorldPipelineStateCached(worldFilterPipelineState)
                                setWorldDepthStencilStateCached(ensuredDepthStencilState(blendedDepthState, device: view.device))
                            } else {
                                setWorldPipelineStateCached(worldPipelineState)
                                setWorldDepthStencilStateCached(ensuredDepthStencilState(depthStencilState, device: view.device))
                            }
                            // STEP 6: per-stage cull mode. Replaces the
                            // previous hard-coded setCullMode(.none) which
                            // forced every world surface to two-sided.
                            setWorldCullModeCached(Self.metalCullMode(for: stage.cullMode))
                            setWorldSamplerStateCached(clamp: stage.wrapClampMode != 0, encoder: encoder,
                                                       lastWasClamp: &lastWorldSamplerWasClamp)
                            let alphaTest = Self.alphaTestThreshold(for: stage.alphaFunc)
                            // RING-DIAG (cached/batched path): one-shot per
                            // (handle, drawPass) for any stage whose texture
                            // name contains "center2trn". Mirror of the
                            // non-cached site so we can tell which world draw
                            // path actually emits the overlay stages.
                            do {
                                let h = stage.textureHandle
                                let key = (UInt64(h) << 8) | UInt64(drawPass & 0xFF)
                                if !loggedRingDiagKeys.contains(key),
                                   let cName = Q3MetalRenderer_GetTextureName(h) {
                                    let name = String(cString: cName)
                                    if name.contains("center2trn") {
                                        loggedRingDiagKeys.insert(key)
                                        let pipeChosen: String
                                        if drawPass == 2 && worldAlphaPipelineState != nil { pipeChosen = "alpha" }
                                        else if drawPass == 2 { pipeChosen = "OPAQUE-FALLBACK(alphaNil)" }
                                        else if drawPass == 1 && worldFilterPipelineState != nil { pipeChosen = "filter" }
                                        else { pipeChosen = "other(\(drawPass))" }
                                        pbrLog("[RING-DIAG] center2trn cached pass=\(drawPass) blendMode=\(blendMode) useLightmap=\(stage.useLightmap) depthWrite=\(stage.depthWrite) alphaFunc=\(stage.alphaFunc) alphaTest=\(alphaTest) tcModCount=\(stage.tcModCount) pipelineChosen=\(pipeChosen) handle=\(h) name='\(name)'")
                                    }
                                }
                            }
                            let chain = worldTcModChain(for: stage, drawFlags: draw.flags)
                            // Fog lookup. draw.fogIndex is Q3_METAL_NO_FOG
                            // (0xFFFFFFFF) for surfaces outside any fog
                            // volume; on q3dm6 this is every surface. The
                            // MSL shader skips the fog mix when .w == 0.
                            let (tv0, tv1) = Self.tcGenVectors(stage)
                            var drawUniforms = WorldDrawUniforms(
                                /* tcGen=4 (TCGEN_LIGHTMAP) routes the
                                 * world fragment to sample colorTexture
                                 * using in.lightmapTexCoord. For
                                 * lightmap stages the bound colorTexture
                                 * IS the lightmap. Mirrors ioq3 TCGEN_LIGHTMAP. */
                                tcGen: stage.useLightmap != 0 ? Float(4) : Float(stage.tcGen),
                                tcModCount: chain.count,
                                rgbGen: Float(stage.rgbGen),
                                alphaGen: Float(stage.alphaGen),
                                blendMode: Float(blendMode),
                                timeSeconds: timeSeconds,
                                rgbWaveFunc: stage.rgbWaveFunc,
                                alphaWaveFunc: stage.alphaWaveFunc,
                                tcModType: chain.types,
                                tcModParams0: chain.p0,
                                tcModParams1: chain.p1,
                                tcModParams2: chain.p2,
                                tcModParams3: chain.p3,
                                rgbWaveParams: SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp, stage.rgbWavePhase, stage.rgbWaveFreq),
                                alphaWaveParams: SIMD4(stage.alphaWaveBase, stage.alphaWaveAmp, stage.alphaWavePhase, stage.alphaWaveFreq),
                                /* Q3MetalWorldStage DOES carry these (parser
                                 * fills identity unless rgbGen/alphaGen are
                                 * const) — pass through, mirroring the
                                 * non-batched site. */
                                rgbConstColor: SIMD4(stage.rgbConstColor.0,
                                                     stage.rgbConstColor.1,
                                                     stage.rgbConstColor.2,
                                                     stage.alphaConst),
                                /* World draws don't bind a refEntity. */
                                entityColor: SIMD4(1, 1, 1, 1),
                                fogColorDistance: fogCD,
                                fogParams: fogParams,
                                fogSurface: fogSurface,
                                tcGenVec0: tv0,
                                tcGenVec1: tv1,
                                deformWaveFunc: stage.deformWaveFunc,
                                deformWaveDiv: stage.deformWaveDiv != 0
                                    ? stage.deformWaveDiv : 1.0,
                                deformWaveBase: stage.deformWaveBase,
                                deformWaveAmp: stage.deformWaveAmp,
                                deformWavePhase: stage.deformWavePhase,
                                deformWaveFreq: stage.deformWaveFreq,
                                deformMoveFunc: stage.deformMoveFunc,
                                deformMoveVector: SIMD3(stage.deformMoveVector.0,
                                                        stage.deformMoveVector.1,
                                                        stage.deformMoveVector.2),
                                deformMoveBase: stage.deformMoveBase,
                                deformMoveAmp: stage.deformMoveAmp,
                                deformMovePhase: stage.deformMovePhase,
                                deformMoveFreq: stage.deformMoveFreq,
                                deformBulgeWidth: stage.deformBulgeWidth,
                                deformBulgeHeight: stage.deformBulgeHeight,
                                deformBulgeSpeed: stage.deformBulgeSpeed,
                                autospriteMode: stage.autospriteMode,
                                // r_world_debug_mode cvar: 0=normal, 1=base, 2=lightmap, 3=UV1, 4=vertex color.
                                // Replaces compile-time `Coordinator.worldDebugMode` constant.
                                debugMode: Float(Q3_WorldDebugMode()),
                                /* forceWhiteVertColor no longer consumed
                                 * by the fragment shader. Field retained
                                 * for ABI; always 0. */
                                forceWhiteVertColor: 0,
                                alphaTestThreshold: alphaTest,
                                fogOnly: 0,
                                stageUsesLightmap: stage.useLightmap != 0 ? 1.0 : 0.0,
                                drawHasLightmapStage: drawHasLightmapStage ? 1.0 : 0.0,
                                pbrRoughness: stage.pbrRoughness,
                                pbrMetallic: stage.pbrMetallic,
                                _pad0: (draw.flags & combinedLightmapBit) != 0 ? 1.0 : 0.0
                            )
                            // Use authored PBR albedo for normal world color stages.
                            // The non-batched path was still binding the vanilla Q3
                            // base texture here, so most world geometry looked stock
                            // unless it happened to route through encodeNormalWorldDraw().
                            let materialHandle = worldOwnerMaterialHandle(for: draw, stageIndex: stageIndex, stage: stage)
                            let classicRelief = isClassicReliefStage(stage, drawFlags: draw.flags)
                            let worldSelection = (stage.useLightmap == 0 && (draw.flags & (UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS) | UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS))) == 0)
                                ? worldTextureSelectionForPBRDebug(handle: stage.textureHandle, fallback: baseTexture, stage: stage, materialHandle: materialHandle)
                                : WorldTextureSelection(texture: baseTexture, useWorldPBR: false, classicFX: false, atlasParams: nil, materialHandle: stage.textureHandle)
                            setWorldFragmentTextureCached(worldSelection.texture, index: 0)
                            setWorldFragmentTextureCached(lightmapTexture, index: 1)
                            // Match encodeNormalWorldDraw(): bind the
                            // selected material maps, not the old global
                            // generic normal. The non-batched path is used by
                            // many q3dm4/q3dm17 surfaces, so leaving the global
                            // normal here made the world look flat/noisy and
                            // ignored authored roughness/metallic maps.
                            let worldNormalTex = (worldSelection.useWorldPBR || classicRelief) ? pbrNormalTexture(for: worldSelection.materialHandle, allowGenericFallback: false) : nil
                            setWorldFragmentTextureCached(worldNormalTex, index: 2)
                            drawUniforms.normalDecodeParams.x = normalDecodeMode(worldNormalTex)
                            if worldSelection.useWorldPBR && Q3_PBRIBLEnabled() != 0 && Q3_PBRWorldEnabled() != 0 {
                                setWorldFragmentTextureCached(ensurePBREnvCube(), index: 3)
                                encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
                                setWorldFragmentTextureCached(pbrRoughnessTexture(for: worldSelection.materialHandle), index: 4)
                                setWorldFragmentTextureCached(pbrMetallicTexture(for: worldSelection.materialHandle), index: 5)
                            } else {
                                setWorldFragmentTextureCached(nil, index: 3)
                                setWorldFragmentTextureCached(nil, index: 4)
                                setWorldFragmentTextureCached(nil, index: 5)
                            }
                            // Emissive @ 6 — same fallback chain as the
                            // primary non-batched site. Material-specific
                            // emissive when present, zero default otherwise.
                            setWorldFragmentTextureCached(pbrEmissiveTexture(for: worldSelection.materialHandle) ?? pbrEmissiveDefault(), index: 6)
                            // Height/parallax @ 7 — mirror of the primary site.
                            let heightTex = (worldSelection.useWorldPBR || classicRelief) ? pbrHeightTexture(for: worldSelection.materialHandle) : nil
                            let parallaxScale: Float = (heightTex == nil) ? 0.0 : Q3_PBRParallaxScale()
                            let parallaxTint: Float = (heightTex == nil || Q3_PBRParallaxTint() == 0) ? 0.0 : 1.0
                            logParallaxBind(handle: worldSelection.materialHandle,
                                            stage: stage,
                                            selection: worldSelection,
                                            heightTex: heightTex,
                                            scale: parallaxScale,
                                            site: "cached")
                            if let heightTex {
                                setWorldFragmentTextureCached(heightTex, index: 7)
                                drawUniforms.parallaxParams = SIMD4<Float>(parallaxScale, 0, 0, parallaxTint)
                            } else {
                                setWorldFragmentTextureCached(pbrEmissiveDefault(), index: 7)
                                drawUniforms.parallaxParams = SIMD4<Float>(0, 0, 0, 0)
                            }
                            var pbrWorldParams = SIMD4<Float>(
                                (worldSelection.useWorldPBR && Q3_PBRWorldEnabled() != 0) ? 1.0 : 0.0,
                                Q3_PBRWorldAmbientBoost(),
                                Q3_PBRWorldSpecBoost(),
                                Q3_PBRWorldClassMatchEnabled() != 0 ? 1.0 : 0.0)
                            encoder.setFragmentBytes(&pbrWorldParams, length: 16, index: 3)
                            // Phase 2 atlas wiring (mirror of the primary
                            // draw site — see comment above the other copy).
                            drawUniforms.spriteAtlasParams = worldSelection.atlasParams
                                ?? (worldSelection.useWorldPBR ? pbrSpriteAtlasParams(for: worldSelection.materialHandle, atlasTime: atlasTimeSeconds) : SIMD4<Float>(0, 0, 0, 0))
                            drawUniforms.emissiveParams = (draw.flags & (UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS) | UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS))) == 0 ? emissiveParamsForPBRMaterial(handle: worldSelection.materialHandle) : SIMD4<Float>(repeating: 0)
                            bindClassicMaskedAdditive(draw, stage: stage, device: view.device,
                                                      encoder: encoder, uniforms: &drawUniforms)
                            encoder.setFragmentBytes(&drawUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 0)
                            // Vertex shader reads deformWave + timeSeconds
                            // from WorldDrawUniforms. Bound at vertex
                            // buffer index 2 (0 = vertex buffer,
                            // 1 = WorldUniforms).
                            encoder.setVertexBytes(&drawUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 2)

                            var mergedIndexCount = Int(draw.indexCount)
                            var nextEntryCursor = entryCursor + 1
                            while nextEntryCursor < passEntries.count {
                                let nextEntry = passEntries[nextEntryCursor]
                                guard nextEntry.stageIndex >= 0 else { break }
                                let nextDraw = worldDraws[nextEntry.drawIndex]
                                guard nextEntry.stageIndex < min(Int(nextDraw.stageCount), Int(Q3_METAL_MAX_STAGES)) else { break }
                                let nextStage = Self.worldStage(nextDraw, nextEntry.stageIndex)
                                guard Self.worldDrawsCanMerge(draw,
                                                              stage: stage,
                                                              nextDraw: nextDraw,
                                                              nextStage: nextStage,
                                                              pass: worldPass,
                                                              mergedIndexCount: mergedIndexCount) else {
                                    break
                                }
                                mergedIndexCount += Int(nextDraw.indexCount)
                                nextEntryCursor += 1
                            }

                            encoder.drawIndexedPrimitives(
                                type: .triangle,
                                indexCount: mergedIndexCount,
                                indexType: .uint32,
                                indexBuffer: worldIndexBuffer,
                                indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride
                            )
                            worldEncodedDrawCalls += 1
                            worldEncodedDrawCallsByPass[worldPass] += 1
                            entryCursor = nextEntryCursor
                    }
                        if useCWorldBatchesForPass, let batchIndexBuffer = cWorldBatchIndexBuffer {
                            for batch in cWorldBatches where Int(batch.renderPass) == worldPass && batch.indexCount > 0 {
                                if portalRenderActive && (batch.draw.flags & portalBit) != 0 && batch.draw.firstIndex == activePortalSurface?.firstIndex {
                                    continue
                                }
                                let stageIndex = Int(batch.stageIndex)
                                guard stageIndex >= 0 && stageIndex < min(Int(batch.draw.stageCount), Int(Q3_METAL_MAX_STAGES)) else {
                                    continue
                                }
                                let stage = Self.worldStage(batch.draw, stageIndex)
                                if encodeNormalWorldDraw(batch.draw,
                                                         stage,
                                                         stageIndex,
                                                         worldPass,
                                                         batchIndexBuffer,
                                                         Int(batch.firstIndex) * MemoryLayout<UInt32>.stride,
                                                         Int(batch.indexCount)) {
                                    worldEncodedDrawCalls += 1
                                    worldEncodedDrawCallsByPass[worldPass] += 1
                                }
                            }
                        }
                    } // end worldPass loop
                    worldEncodeMs = (CACurrentMediaTime() - worldEncodeStart) * 1000.0
                }

                debugFrameCounter &+= 1
                if debugFrameCounter % 60 == 0 {
                    let now = CACurrentMediaTime()
                    let frameDelta = debugFrameCounter &- lastPerfLogFrame
                    let dt = max(now - lastPerfLogTime, 0.0001)
                    let avgFps = Double(frameDelta) / dt
                    let avgMs = 1000.0 / max(avgFps, 0.0001)
                    lastPerfLogFrame = debugFrameCounter
                    lastPerfLogTime = now
                    let axis0 = SIMD3<Float>(sceneView.viewAxis.0, sceneView.viewAxis.1, sceneView.viewAxis.2)
                    let axis1 = SIMD3<Float>(sceneView.viewAxis.3, sceneView.viewAxis.4, sceneView.viewAxis.5)
                    let axis2 = SIMD3<Float>(sceneView.viewAxis.6, sceneView.viewAxis.7, sceneView.viewAxis.8)
                    let fovX = String(format: "%.2f", sceneView.fovX)
                    let fovY = String(format: "%.2f", sceneView.fovY)
                    let frameCpuMs = (CACurrentMediaTime() - drawFrameStart) * 1000.0
                    print(
                        "[Metal] world frame \(debugFrameCounter) " +
                        "vieworg=(\(sceneView.viewOrigin.0), \(sceneView.viewOrigin.1), \(sceneView.viewOrigin.2)) " +
                        "axis0=\(formatVector(axis0)) axis1=\(formatVector(axis1)) axis2=\(formatVector(axis2)) " +
                        "fov=(\(fovX), \(fovY)) " +
                        String(format: "fps=%.1f ms=%.2f q3Ms=%.2f drawableMs=%.2f frameCpuMs=%.2f ", avgFps, avgMs, q3FrameMs, drawableAcquireMs, frameCpuMs) +
                        "draws=\(snapshot.worldCommandCount) entries=\(worldPassEntryCount) encoded=\(worldEncodedDrawCalls) " +
                        "passEntries=\(worldPassEntryCounts) passEncoded=\(worldEncodedDrawCallsByPass) " +
                        String(format: "batchMs=%.2f copyMs=%.2f encodeMs=%.2f ", worldBatchBuildMs, worldBatchCopyMs, worldEncodeMs) +
                        "batchGroups=\(worldBatchGroupCounts) " +
                        "verts=\(snapshot.worldVertexCount) indices=\(snapshot.worldIndexCount)"
                    )
                    print("[Metal] world MVP \(formatMatrix(viewProjection))")
                }
            }

            let autoExposureActive = Q3_PostprocessEnabled() != 0 && Q3_PostprocessAutoExposure() != 0
            /* Stage39 default path: when RT is composited before the
             * preserved raster entity layer, run the world postprocess before
             * those entities so exposure meters the RT world/fog image only.
             * Upscale resolves the world first, then draws entities at the
             * drawable size; frame generation keeps its existing path. */
            let rtWorldPostBeforeEntitiesActive =
                autoExposureActive &&
                Q3_RTMix() > 0 &&
                Q3_RTPreserveEntities() != 0 &&
                Q3MetalRenderer_IsWorldLoaded() != 0 &&
                fiCurrentSceneTexture == nil
            var rtWorldPostprocessEncodedBeforeEntities = false
            var entityRenderW = renderW
            var entityRenderH = renderH

            /* RT world composite must happen before raster entities/HUD.
             * The trace replaces/blends only the already-rendered world color;
             * subsequent entity, flare, sub-scene, and UI passes draw over it.
             * This keeps r_rt_mix=1 usable as "RT world + raster weapon/HUD"
             * instead of the old after-everything overlay that hid the weapon
             * and HUD. */
            if let device = view.device,
               Q3MetalRenderer_IsWorldLoaded() != 0,
               let sceneView = Q3MetalRenderer_GetSceneView()?.pointee {
                if (!worldASBuilt || worldASGeneration != snapshot.worldGeneration),
                   worldVertexBuffer != nil, worldIndexBuffer != nil {
                    worldAccelerationStructure = buildWorldAccelerationStructure(device: device)
                    worldASBuilt = (worldAccelerationStructure != nil)
                    worldASGeneration = worldASBuilt ? cachedWorldGeneration : 0
                }
                let rtTargetTexture = fiCurrentSceneTexture ?? ((upscaleActive ? upscaleColorTarget : drawable.texture) ?? drawable.texture)
                // P0.2 (docs/2026-06-10-rt-gap-analysis-vs-rtx-remix.md):
                // r_rt_preserve_entities 1 (default) keeps this composite-
                // before-entities ordering — the raster entity/viewmodel/
                // HUD passes below draw on top of the traced world, so the
                // gun is never overwritten by RT. 0 = legacy A/B mode: the
                // composite is deferred to after the main entity pass (see
                // the Q3.render.postRT.legacy block below), reproducing
                // the old "RT world overwrites the gun" artifact.
                if Q3_RTMix() > 0 && Q3_RTPreserveEntities() != 0 {
                    if !rtPreserveEntitiesLogged {
                        rtPreserveEntitiesLogged = true
                        // Mirror through pbrLog so it lands in q3_diag.log
                        // (the file the pull scripts collect) — print() only
                        // reaches stdout.
                        print("[RT] preserve entities mask active size=\(renderW)x\(renderH) (composite-before-entities)")
                        pbrLog("[RT] preserve entities mask active size=\(renderW)x\(renderH) (composite-before-entities)")
                    }
                    let entityASMaintenanceRequested = Q3_RTEntities() != 0 || Q3_RTEntityReflections() != 0 || Q3_RTEntityShadows() != 0
                    let entityASMaintenanceSuspended = entityASMaintenanceRequested && entityASDemandMaintenanceSuspended()
                    if !entityASMaintenanceRequested {
                        /* Stage61 delta: default RT has neither primary RT
                         * entities nor secondary entity reflections enabled.
                         * The AS builder's own cvar guard bails before encoding,
                         * but this call site used to upload the full entity
                         * vertex/index stream first. Match the demand-suspended
                         * path: keep preserved raster entities untouched and
                         * skip only the RT entity-AS maintenance prepass. */
                        resetEntityASCache()
                        rtEntityPrimitiveMaterialBuffer = nil
                        rtPerfFrame?.cpuEntityUploadMs = 0
                    } else if entityASMaintenanceSuspended {
                        rtPerfFrame?.cpuEntityUploadMs = 0
                        rtPerfFrame?.entityASDemandSuspended = true
                    } else {
                        let entityUploadCPUStart = CACurrentMediaTime()
                        _ = uploadEntityBuffers(device: device, slot: frameSlot)
                        rtPerfFrame?.cpuEntityUploadMs = (CACurrentMediaTime() - entityUploadCPUStart) * 1000.0
                    }
                    encoder.endEncoding()
                    encodeRTPerfPoint(commandBuffer: commandBuffer, frame: rtPerfFrame, sample: .entityASBuildStart)
                    if entityASMaintenanceRequested && !entityASMaintenanceSuspended {
                        _ = encodeEntityAccelerationStructureBuild(device: device, commandBuffer: commandBuffer, slot: frameSlot, perfFrame: rtPerfFrame)
                    }
                    encodeRTPerfPoint(commandBuffer: commandBuffer, frame: rtPerfFrame, sample: .entityASBuildEnd)
                    _ = encodeRTOverlay(commandBuffer: commandBuffer,
                                        rasterTexture: rtTargetTexture,
                                        outputDrawableTexture: rtTargetTexture,
                                        device: device,
                                        sceneView: sceneView,
                                        worldGeneration: snapshot.worldGeneration,
                                        renderW: renderW,
                                        renderH: renderH,
                                        perfFrame: rtPerfFrame)
                    let postRTPass = makeLoadedRenderPassDescriptor(colorTexture: rtTargetTexture,
                                                                    depthTexture: descriptor.depthAttachment.texture)
                    if !rtWorldPostBeforeEntitiesActive {
                        attachRTPerfSamples(to: postRTPass, frame: rtPerfFrame, start: .entityStart, end: .entityEnd)
                    }
                    guard let postRTEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postRTPass) else {
                        return
                    }
                    encoder = postRTEncoder
                    encoder.label = "Q3.render.postRT"
                    encoder.setViewport(MTLViewport(originX: 0, originY: 0,
                                                    width: Double(renderW),
                                                    height: Double(renderH),
                                                    znear: 0.0,
                                                    zfar: 1.0))
                    encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                           width: renderW,
                                                           height: renderH))
                    _ = encodeLateWorldFogOverlayPass(postRTEncoder, sceneView: sceneView)
                }
            }

            if portalRenderActive,
               let portalTexture = activePortalTexture,
               let portalSurface = activePortalSurface,
               let device = view.device,
               let sceneView = Q3MetalRenderer_GetSceneView()?.pointee,
               let worldVertexBuffer,
               let worldIndexBuffer {
                _ = encodePortalSurfaceOverlay(encoder: encoder,
                                               device: device,
                                               snapshot: snapshot,
                                               sceneView: sceneView,
                                               portalTexture: portalTexture,
                                               portalSurface: portalSurface,
                                               worldVertexBuffer: worldVertexBuffer,
                                               worldIndexBuffer: worldIndexBuffer,
                                               renderW: renderW,
                                               renderH: renderH,
                                               sunShadowTexture: currentSunShadowTexture,
                                               sunShadowMatrix: currentSunShadowMatrix)
            }

            let mainSceneViewForLatePasses = Q3MetalRenderer_GetSceneView()?.pointee
            var mainFlaresDrawnBeforeFog = false

            if rtWorldPostBeforeEntitiesActive {
                if wantsFogRayBox, let sceneView = mainSceneViewForLatePasses {
                    mainFlaresDrawnBeforeFog = encodeMainFlarePass(
                        encoder: encoder,
                        sceneView: sceneView,
                        snapshot: snapshot,
                        device: view.device)
                } else if let sceneView = mainSceneViewForLatePasses, let device = view.device {
                    mainFlaresDrawnBeforeFog = encodeMainFlarePass(
                        encoder: encoder,
                        sceneView: sceneView,
                        snapshot: snapshot,
                        device: device)
                }

                if let sceneView = mainSceneViewForLatePasses,
                   let device = view.device,
                   let sceneDepth,
                   wantsFogRayBox {
                    encoder.endEncoding()
                    let fogColorTex = (upscaleActive ? upscaleColorTarget : drawable.texture) ?? drawable.texture
                    encodeFogVolumeRayBox(commandBuffer: commandBuffer,
                                          colorTexture: fogColorTex,
                                          depthTexture: sceneDepth,
                                          device: device,
                                          sceneView: sceneView)
                    let postFogPass = makeLoadedRenderPassDescriptor(colorTexture: fogColorTex,
                                                                     depthTexture: sceneDepth)
                    guard let postFogEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postFogPass) else {
                        return
                    }
                    encoder = postFogEncoder
                    encoder.label = "Q3.render.postFog.preEntityPost"
                    encoder.setViewport(MTLViewport(originX: 0,
                                                    originY: 0,
                                                    width: Double(renderW),
                                                    height: Double(renderH),
                                                    znear: 0.0,
                                                    zfar: 1.0))
                    encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                           width: renderW,
                                                           height: renderH))
                }

                encoder.endEncoding()
                let entityColorTexture: MTLTexture
                let entityDepthTexture: MTLTexture?
                if upscaleActive,
                   let colorRT = (rtCompositeForUpscale ?? upscaleColorTarget),
                   let resolveRT = upscaleResolvedColorTarget {
                    encodeUpscaleAndPostprocess(commandBuffer: commandBuffer,
                                                source: colorRT,
                                                resolved: resolveRT,
                                                output: drawable.texture)
                    entityColorTexture = drawable.texture
                    entityDepthTexture = view.device.flatMap {
                        ensureSceneDepthTexture(device: $0,
                                                width: outputW,
                                                height: outputH)
                    }
                    entityRenderW = outputW
                    entityRenderH = outputH
                } else {
                    encodePostprocess(commandBuffer: commandBuffer,
                                      sourceTexture: drawable.texture,
                                      outputTexture: drawable.texture)
                    entityColorTexture = drawable.texture
                    entityDepthTexture = descriptor.depthAttachment.texture
                }
                logEntityPostOrderIfNeeded(commandBuffer: commandBuffer,
                                           targetTexture: entityColorTexture,
                                           renderW: entityRenderW,
                                           renderH: entityRenderH)

                let postWorldPass = makeLoadedRenderPassDescriptor(colorTexture: entityColorTexture,
                                                                   depthTexture: entityDepthTexture)
                if upscaleActive, entityDepthTexture != nil {
                    postWorldPass.depthAttachment.loadAction = .clear
                    postWorldPass.depthAttachment.storeAction = .store
                    postWorldPass.depthAttachment.clearDepth = 1.0
                }
                guard let postWorldEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postWorldPass) else {
                    return
                }
                encoder = postWorldEncoder
                encoder.label = "Q3.render.entities.afterWorldPost"
                encoder.setViewport(MTLViewport(originX: 0, originY: 0,
                                                width: Double(entityRenderW),
                                                height: Double(entityRenderH),
                                                znear: 0.0,
                                                zfar: 1.0))
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                       width: entityRenderW,
                                                       height: entityRenderH))
                rtWorldPostprocessEncodedBeforeEntities = true
            }

            if snapshot.entityCommandCount > 0,
               let device = view.device,
               let sceneView = Q3MetalRenderer_GetSceneView()?.pointee {
                var mainEntityFirst = 0
                var mainEntityCount = Int(snapshot.entityCommandCount)
                if snapshot.sceneCount > 0, let scenesPtr = Q3MetalRenderer_GetSceneSnapshots() {
                    let mainScene = UnsafeBufferPointer(start: scenesPtr, count: 1)[0]
                    mainEntityFirst = Int(mainScene.entityCommandFirst)
                    mainEntityCount = Int(mainScene.entityCommandCount)
                }
                let entityViewProjection = makeWorldViewProjection(sceneView)
                let cameraPos = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
                let cameraForward = SIMD3<Float>(sceneView.viewAxis.0, sceneView.viewAxis.1, sceneView.viewAxis.2)
                encodeEntityDrawRange(encoder: encoder,
                                      device: device,
                                      snapshot: snapshot,
                                      frameSlot: frameSlot,
                                      entityDrawFirst: mainEntityFirst,
                                      entityDrawCount: mainEntityCount,
                                      viewProjection: entityViewProjection,
                                      cameraPos: cameraPos,
                                      cameraForward: cameraForward,
                                      renderW: entityRenderW,
                                      renderH: entityRenderH,
                                      skipThirdPerson: true,
                                      allowDepthHack: true)
            }

            if !rtWorldPostprocessEncodedBeforeEntities,
               rtPerfFrame != nil, Q3_RTMix() > 0, Q3_RTPreserveEntities() != 0 {
                encoder.endEncoding()
                let rtTargetTexture = fiCurrentSceneTexture ?? ((upscaleActive ? upscaleColorTarget : drawable.texture) ?? drawable.texture)
                let postEntityPass = makeLoadedRenderPassDescriptor(colorTexture: rtTargetTexture,
                                                                    depthTexture: descriptor.depthAttachment.texture)
                attachRTPerfSamples(to: postEntityPass, frame: rtPerfFrame, start: .uiStart, end: .uiEnd)
                guard let postEntityEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postEntityPass) else {
                    return
                }
                encoder = postEntityEncoder
                encoder.label = "Q3.render.postEntityPerf"
                encoder.setViewport(MTLViewport(originX: 0, originY: 0,
                                                width: Double(renderW),
                                                height: Double(renderH),
                                                znear: 0.0,
                                                zfar: 1.0))
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                       width: renderW,
                                                       height: renderH))
            }

            /* P0.2 legacy A/B path — r_rt_preserve_entities 0: composite
             * the RT world AFTER the main entity pass. The RT primary ray
             * hits the world behind the viewmodel/pickups with alpha=1 and
             * blendRT overwrites them — this is the pre-2026-06-07
             * ordering, kept ONLY for comparison captures of the artifact.
             * Default path (cvar=1) composited before the entity pass
             * above and skips this block entirely. */
            if Q3_RTMix() > 0, Q3_RTPreserveEntities() == 0,
               let device = view.device,
               Q3MetalRenderer_IsWorldLoaded() != 0,
               let sceneView = Q3MetalRenderer_GetSceneView()?.pointee {
                if !rtPreserveEntitiesLogged {
                    rtPreserveEntitiesLogged = true
                    print("[RT] preserve entities OFF — legacy composite-after-entities size=\(renderW)x\(renderH)")
                    pbrLog("[RT] preserve entities OFF — legacy composite-after-entities size=\(renderW)x\(renderH)")
                }
                let rtTargetTexture = fiCurrentSceneTexture ?? ((upscaleActive ? upscaleColorTarget : drawable.texture) ?? drawable.texture)
                // Parity with the preserve path: ensure entity buffers are
                // valid even when the entity pass above was skipped
                // (entityCommandCount == 0) and r_rt_entities is enabled.
                let entityASMaintenanceRequested = Q3_RTEntities() != 0 || Q3_RTEntityReflections() != 0 || Q3_RTEntityShadows() != 0
                let entityASMaintenanceSuspended = entityASMaintenanceRequested && entityASDemandMaintenanceSuspended()
                if !entityASMaintenanceRequested {
                    resetEntityASCache()
                    rtEntityPrimitiveMaterialBuffer = nil
                    rtPerfFrame?.cpuEntityUploadMs = 0
                } else if entityASMaintenanceSuspended {
                    rtPerfFrame?.cpuEntityUploadMs = 0
                    rtPerfFrame?.entityASDemandSuspended = true
                } else {
                    let entityUploadCPUStart = CACurrentMediaTime()
                    _ = uploadEntityBuffers(device: device, slot: frameSlot)
                    rtPerfFrame?.cpuEntityUploadMs = (CACurrentMediaTime() - entityUploadCPUStart) * 1000.0
                }
                encoder.endEncoding()
                encodeRTPerfPoint(commandBuffer: commandBuffer, frame: rtPerfFrame, sample: .entityASBuildStart)
                if entityASMaintenanceRequested && !entityASMaintenanceSuspended {
                    _ = encodeEntityAccelerationStructureBuild(device: device, commandBuffer: commandBuffer, slot: frameSlot, perfFrame: rtPerfFrame)
                }
                encodeRTPerfPoint(commandBuffer: commandBuffer, frame: rtPerfFrame, sample: .entityASBuildEnd)
                _ = encodeRTOverlay(commandBuffer: commandBuffer,
                                    rasterTexture: rtTargetTexture,
                                    outputDrawableTexture: rtTargetTexture,
                                    device: device,
                                    sceneView: sceneView,
                                    worldGeneration: snapshot.worldGeneration,
                                    renderW: renderW,
                                    renderH: renderH,
                                    perfFrame: rtPerfFrame)
                let postRTPass = makeLoadedRenderPassDescriptor(colorTexture: rtTargetTexture,
                                                                depthTexture: descriptor.depthAttachment.texture)
                attachRTPerfSamples(to: postRTPass, frame: rtPerfFrame, start: .entityStart, end: .entityEnd)
                guard let postRTEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postRTPass) else {
                    return
                }
                encoder = postRTEncoder
                encoder.label = "Q3.render.postRT.legacy"
                encoder.setViewport(MTLViewport(originX: 0, originY: 0,
                                                width: Double(renderW),
                                                height: Double(renderH),
                                                znear: 0.0,
                                                zfar: 1.0))
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                       width: renderW,
                                                       height: renderH))
                _ = encodeLateWorldFogOverlayPass(postRTEncoder, sceneView: sceneView)
            }

            if !rtWorldPostprocessEncodedBeforeEntities,
               wantsFogRayBox, let sceneView = mainSceneViewForLatePasses {
                /* Draw BSP flare billboards before the depth-limited fog
                 * volume pass so fog attenuates light sprites just like the
                 * already-encoded world/entities. Keeping flares in the
                 * postFog encoder made Q3.entity.additive appear as an
                 * unfogged light artifact, and that persisted into Q3.ui
                 * because UI is simply later in the same framebuffer. */
                mainFlaresDrawnBeforeFog = encodeMainFlarePass(
                    encoder: encoder,
                    sceneView: sceneView,
                    snapshot: snapshot,
                    device: view.device)
            }

            if !rtWorldPostprocessEncodedBeforeEntities,
               let sceneView = mainSceneViewForLatePasses,
               let device = view.device,
               let sceneDepth,
               wantsFogRayBox {
                encoder.endEncoding()
                // Substitute upscale RT for drawable when MetalFX is
                // active — fog must read/write the same texture the main
                // render targeted, otherwise we'd lose the world geometry.
                let fogColorTex = fiCurrentSceneTexture ?? ((upscaleActive ? upscaleColorTarget : drawable.texture) ?? drawable.texture)
                encodeFogVolumeRayBox(commandBuffer: commandBuffer,
                                      colorTexture: fogColorTex,
                                      depthTexture: sceneDepth,
                                      device: device,
                                      sceneView: sceneView)
                let postFogPass = makeLoadedRenderPassDescriptor(colorTexture: fogColorTex,
                                                                 depthTexture: sceneDepth)
                guard let postFogEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: postFogPass) else {
                    return
                }
                encoder = postFogEncoder
                encoder.label = "Q3.render.postFog"
                encoder.setViewport(MTLViewport(originX: 0,
                                                originY: 0,
                                                width: Double(renderW),
                                                height: Double(renderH),
                                                znear: 0.0,
                                                zfar: 1.0))
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                       width: renderW,
                                                       height: renderH))
            }

            if let fiSceneTexture = fiCurrentSceneTexture,
               let fiSceneSlot = fiCurrentSceneSlot,
               let device = view.device {
                encoder.endEncoding()
                let fiNow = CACurrentMediaTime()
                let realFrameDelta = fiLastRealFrameWallTime.map { fiNow - $0 } ?? (1.0 / 40.0)
                let interpolatedTexture = encodeFrameInterpolation(commandBuffer: commandBuffer,
                                                                   device: device,
                                                                   currentSceneTexture: fiSceneTexture,
                                                                   sceneView: mainSceneViewForLatePasses,
                                                                   renderW: renderW,
                                                                   renderH: renderH,
                                                                   realFrameDelta: realFrameDelta)
                let sceneForThisPresentation = interpolatedTexture ?? fiSceneTexture
                if interpolatedTexture != nil {
                    fiPendingDisplayTexture = fiSceneTexture
                    fiPendingDisplaySlot = fiSceneSlot
                } else {
                    fiPendingDisplayTexture = nil
                    fiPendingDisplaySlot = nil
                }
                fiPreviousSceneSlot = fiSceneSlot
                fiLastRealFrameWallTime = fiNow
                copyFrameInterpolationScene(sceneForThisPresentation,
                                            to: drawable.texture,
                                            commandBuffer: commandBuffer)

                let uiPass = makeLoadedRenderPassDescriptor(colorTexture: drawable.texture,
                                                            depthTexture: descriptor.depthAttachment.texture)
                guard let fiUIEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: uiPass) else {
                    return
                }
                encoder = fiUIEncoder
                encoder.label = interpolatedTexture == nil ? "Q3.FI.ui.passThrough" : "Q3.FI.ui.interpolated"
                encoder.setViewport(MTLViewport(originX: 0,
                                                originY: 0,
                                                width: Double(renderW),
                                                height: Double(renderH),
                                                znear: 0.0,
                                                zfar: 1.0))
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                       width: renderW,
                                                       height: renderH))
            }

            if autoExposureActive {
                // Auto-exposure measures and tone-maps the 3D scene before HUD/UI.
                // Main-scene flares are part of the lit 3D scene, so keep them
                // before q3_postprocess; HUD sub-scenes and 2D overlays are drawn
                // after q3_postprocess and therefore do not pump exposure.
                if !rtWorldPostprocessEncodedBeforeEntities,
                   !mainFlaresDrawnBeforeFog, let sceneView = mainSceneViewForLatePasses, let device = view.device {
                    _ = encodeMainFlarePass(encoder: encoder,
                                            sceneView: sceneView,
                                            snapshot: snapshot,
                                            device: device)
                }
            } else if let device = view.device {
                encodeHUDAndUIPasses(encoder: encoder,
                                     snapshot: snapshot,
                                     device: device,
                                     frameSlot: frameSlot,
                                     renderW: renderW,
                                     renderH: renderH,
                                     mainSceneViewForLatePasses: mainSceneViewForLatePasses,
                                     mainFlaresDrawnBeforeFog: mainFlaresDrawnBeforeFog)
            }

            encoder.endEncoding()
            if !rtWorldPostprocessEncodedBeforeEntities {
                encodeRTPerfPoint(commandBuffer: commandBuffer, frame: rtPerfFrame, sample: .postStart)

                if upscaleActive,
                   let colorRT = (rtCompositeForUpscale ?? upscaleColorTarget),
                   let resolveRT = upscaleResolvedColorTarget {
                    encodeUpscaleAndPostprocess(commandBuffer: commandBuffer,
                                                source: colorRT,
                                                resolved: resolveRT,
                                                output: drawable.texture)
                } else if upscaleActive {
                    encodePostprocess(commandBuffer: commandBuffer,
                                      sourceTexture: drawable.texture,
                                      outputTexture: drawable.texture)
                } else {
                    encodePostprocess(commandBuffer: commandBuffer,
                                      sourceTexture: drawable.texture,
                                      outputTexture: drawable.texture)
                }
                encodeRTPerfPoint(commandBuffer: commandBuffer, frame: rtPerfFrame, sample: .postEnd)
            }

            if autoExposureActive, let device = view.device {
                let uiDepth = ensureSceneDepthTexture(device: device,
                                                     width: outputW,
                                                     height: outputH)
                let uiPass = makeLoadedRenderPassDescriptor(colorTexture: drawable.texture,
                                                            depthTexture: uiDepth)
                if uiDepth != nil {
                    uiPass.depthAttachment.loadAction = .clear
                    uiPass.depthAttachment.storeAction = .store
                    uiPass.depthAttachment.clearDepth = 1.0
                }
                guard let uiEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: uiPass) else {
                    return
                }
                uiEncoder.label = "Q3.render.ui.afterPostprocess"
                uiEncoder.setViewport(MTLViewport(originX: 0, originY: 0,
                                                  width: Double(outputW),
                                                  height: Double(outputH),
                                                  znear: 0.0,
                                                  zfar: 1.0))
                uiEncoder.setScissorRect(MTLScissorRect(x: 0, y: 0,
                                                        width: outputW,
                                                        height: outputH))
                encodeHUDAndUIPasses(encoder: uiEncoder,
                                     snapshot: snapshot,
                                     device: device,
                                     frameSlot: frameSlot,
                                     renderW: outputW,
                                     renderH: outputH,
                                     mainSceneViewForLatePasses: mainSceneViewForLatePasses,
                                     mainFlaresDrawnBeforeFog: true)
                uiEncoder.endEncoding()
            }

            attachRTPerfCompletion(commandBuffer: commandBuffer, frame: rtPerfFrame)
            // Cache drawable.texture BEFORE present(). Reading
            // drawable.texture after commandBuffer.present(drawable)
            // logs "[CAMetalLayerDrawable texture] should not be called
            // after already presenting this drawable." The MTLTexture
            // reference itself stays valid post-present — only the
            // drawable.texture accessor complains.
            let tex = drawable.texture
            let frameSemaphore = frameInflightSemaphore
            let frameDiagRecord: FrameSpikeDiagRecord?
            if frameDiagEnabled {
                let submission = frameSpikeDiagBeginSubmission()
                let commitWallTime = CACurrentMediaTime()
                frameDiagRecord = FrameSpikeDiagRecord(
                    flags: frameDiagFlags,
                    serial: submission.serial,
                    frameCounter: debugFrameCounter,
                    frameSlot: frameSlot,
                    inFlightBeforeWait: frameDiagInFlightBeforeWait,
                    inFlightAfterSubmit: submission.inFlightAfterSubmit,
                    drawableAcquireMs: drawableAcquireMs,
                    semaphoreWaitMs: frameDiagSemaphoreWaitMs,
                    q3FrameMs: q3FrameMs,
                    frameCpuCommitMs: (commitWallTime - drawFrameStart) * 1000.0,
                    worldDraws: snapshot.worldCommandCount,
                    entityDraws: snapshot.entityCommandCount,
                    rtMix: Q3_RTMix(),
                    liveEnvFace: frameDiagLiveEnvFace ?? -1,
                    commitWallTime: commitWallTime)
            } else {
                frameDiagRecord = nil
            }
            commandBuffer.addCompletedHandler { cb in
                if let frameDiagRecord {
                    let inFlightAfterComplete = self.frameSpikeDiagFinishSubmission()
                    frameSemaphore.signal()
                    self.frameSpikeDiagLogIfNeeded(record: frameDiagRecord,
                                                   commandBuffer: cb,
                                                   inFlightAfterComplete: inFlightAfterComplete)
                } else {
                    frameSemaphore.signal()
                }
            }
            frameSemaphoreNeedsSignal = false
            noteFrameInterpolationPresented(renderedRealFrame: true)
            commandBuffer.present(drawable)
            commandBuffer.commit()
            if auditCaptureActive {
                commandBuffer.waitUntilCompleted()
                if let path = auditEnv["Q3_GPU_TRACE_PATH"] { auditSceneInputs(snapshot: snapshot, path: path) }
                print("[Q3-GPU-CAPTURE-STATUS] frame=\(debugFrameCounter) status=\(commandBuffer.status.rawValue) error=\(String(describing: commandBuffer.error))")
            }

            if offlineActive {
                commandBuffer.waitUntilCompleted()
                guard commandBuffer.status == .completed, offlineDidTrace else {
                    finishOffline(status: "failed", message: "GPU/RT failure: \(String(describing: commandBuffer.error))", code: 1)
                }
                completeOfflineSample(texture: tex, snapshot: snapshot)
            }

            // Video/debug capture: when the engine is recording an AVI, read
            // the just-rendered drawable back to CPU and stash the BGRA
            // bytes in a shared buffer. The engine's per-frame
            // CL_TakeVideoFrame → RE_TakeVideoFrame hook (in
            // metal_renderer_stub.c) pulls from that buffer and converts
            // to the packed RGB layout the AVI muxer expects. Gated by
            // CL_VideoRecording() / Q3_CAPTURE_FRAMES so idle runs incur no
            // readback cost.
            let debugCaptureFrame = nextDebugFrameCaptureNumber()
            if CL_VideoRecording() != 0 || debugCaptureFrame != nil {
                commandBuffer.waitUntilCompleted()
                let w = tex.width
                let h = tex.height
                let bytesPerRow = w * 4
                let byteCount = bytesPerRow * h
                if videoReadbackBuffer == nil || videoReadbackBuffer!.count < byteCount {
                    videoReadbackBuffer = [UInt8](repeating: 0, count: byteCount)
                }
                videoReadbackBuffer!.withUnsafeMutableBufferPointer { ptr in
                    tex.getBytes(ptr.baseAddress!,
                                 bytesPerRow: bytesPerRow,
                                 from: MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0),
                                                 size: MTLSize(width: w, height: h, depth: 1)),
                                 mipmapLevel: 0)
                    if CL_VideoRecording() != 0 {
                        Q3MetalRenderer_StoreVideoFrame(ptr.baseAddress, Int32(w), Int32(h))
                    }
                    if let debugCaptureFrame {
                        writeDebugFrameCapture(ptr.baseAddress,
                                               width: w,
                                               height: h,
                                               byteCount: byteCount,
                                               frame: debugCaptureFrame)
                        #if DEBUG
                        writeDebugFrameMetadata(snapshot: snapshot,
                                                frame: debugCaptureFrame,
                                                gpuStatus: Int(commandBuffer.status.rawValue))
                        #endif
                    }
                }
            }
        }
        // Offline export is opt-in. A sub-sample never advances game state;
        // only a successfully written output frame releases the next tick.
        private let offlineDirectory = ProcessInfo.processInfo.environment["Q3_OFFLINE_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        private let offlineFPS = Int(ProcessInfo.processInfo.environment["Q3_OFFLINE_FPS"] ?? "60") ?? 0
        let offlineSamples = Int(ProcessInfo.processInfo.environment["Q3_OFFLINE_SAMPLES"] ?? "32") ?? 0
        private let offlineFrameLimit = Int(ProcessInfo.processInfo.environment["Q3_OFFLINE_LIMIT"] ?? "0") ?? 0
        var offlineFrame = 0
        var offlineSample = 0
        var offlineActive = false
        private var offlineConfigured = false
        private var offlineStartupFrames = 0
        var offlineSceneTime: Float = 0
        private var offlineServerTime: Int32 = 0
        private var offlineStartServerTime: Int32 = 0
        private var offlineStartedAt = CACurrentMediaTime()
        var offlineDidTrace = false
        var sceneAnimationClock: Float {
            offlineActive ? offlineSceneTime : Float(CACurrentMediaTime() - frameTimeOrigin)
        }

        private func writeOfflineStatus(_ status: String, message: String = "") throws {
            guard let dir = offlineDirectory else { return }
            let data: [String: Any] = [
                "status": status, "message": message, "frames": offlineFrame,
                "fps": offlineFPS, "samplesPerFrame": offlineSamples,
                "width": ProcessInfo.processInfo.environment["Q3_OFFLINE_WIDTH"] ?? "",
                "height": ProcessInfo.processInfo.environment["Q3_OFFLINE_HEIGHT"] ?? "",
                "demo": ProcessInfo.processInfo.environment["Q3_OFFLINE_DEMO"] ?? "",
                "map": String(cString: Q3_OfflineDemoMap()),
                "serverTime": offlineServerTime, "startServerTime": offlineStartServerTime,
                "videoSeconds": Double(offlineFrame) / Double(max(1, offlineFPS)),
                "wallSeconds": CACurrentMediaTime() - offlineStartedAt,
                "format": "PNG BGRA8 final composite; same-instant shaded RT sample mean"
            ]
            try JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys])
                .write(to: dir.appendingPathComponent("capture.json"), options: .atomic)
        }

        private func finishOffline(status: String, message: String, code: Int32) -> Never {
            do { try writeOfflineStatus(status, message: message) }
            catch { print("[Q3-OFFLINE] status write failed: \(error)") }
            print("[Q3-OFFLINE] \(status) frames=\(offlineFrame) reason=\(message)")
            fflush(stdout)
            exit(code)
        }

        private func prepareOfflineFrame(view: MTKView) {
            if !offlineConfigured {
                offlineConfigured = true
                guard (1...1000).contains(offlineFPS), (1...1024).contains(offlineSamples),
                      offlineFrameLimit >= 0, upscaleQuality == .native,
                      frameInterpolation == .off, let dir = offlineDirectory else {
                    finishOffline(status: "failed", message: "Invalid offline settings (require native/RT1/trace1/TAA1/denoise0/FIoff)", code: 1)
                }
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                    guard !files.contains(where: { $0.hasPrefix("frame_") || $0 == "capture.json" }) else {
                        print("[Q3-OFFLINE] refusing to overwrite an existing capture")
                        fflush(stdout); exit(1)
                    }
                    try writeOfflineStatus("loading")
                } catch { finishOffline(status: "failed", message: "Output directory: \(error)", code: 1) }
            }
            guard offlineSample == 0 else { return }
            if offlineActive && Q3_OfflineDemoState() == 0 {
                finishOffline(status: "complete", message: "demo ended", code: 0)
            }
            // Integer millisecond engine, rational frame schedule: 16/17/17
            // at 60 fps. No cumulative drift from fixedtime 16 or 17.
            let step = offlineFrame == 0 ? max(1, 1000 / offlineFPS)
                : offlineFrame * 1000 / offlineFPS - (offlineFrame - 1) * 1000 / offlineFPS
            Q3_OfflineAdvance(Int32(step))
            if offlineActive && Q3_OfflineDemoState() == 0 {
                finishOffline(status: "complete", message: "demo ended", code: 0)
            }
            guard Q3_OfflineDemoState() == 2, Q3MetalRenderer_IsWorldLoaded() != 0,
                  let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee else {
                offlineStartupFrames += 1
                if offlineStartupFrames > 600 {
                    finishOffline(status: "failed", message: "Demo never became active", code: 1)
                }
                return
            }
            guard Q3_RTDenoise() == 0, Q3_RTTAA() > 0.5,
                  Q3_RTMix() == 1, Q3_RTTraceScale() == 1 else {
                finishOffline(status: "failed", message: "Require RT1/trace1/TAA1/denoise0", code: 1)
            }
            let map = String(cString: Q3_OfflineDemoMap())
            if let expected = ProcessInfo.processInfo.environment["Q3_OFFLINE_EXPECT_MAP"],
               map != expected && map != "maps/\(expected).bsp" {
                finishOffline(status: "failed", message: "Expected \(expected), demo plays \(map)", code: 1)
            }
            if !offlineActive {
                offlineStartedAt = CACurrentMediaTime()
                offlineStartServerTime = Q3_OfflineDemoTime()
                print("[Q3-OFFLINE] begin map=\(map) fps=\(offlineFPS) spp=\(offlineSamples) pixels=\(view.drawableSize)")
            }
            offlineActive = true
            offlineServerTime = Q3_OfflineDemoTime()
            offlineSceneTime = snapshot.shaderTime
            rtHistoryValid = false
            rtJitterFrame = 0
        }

        private func completeOfflineSample(texture: MTLTexture, snapshot: Q3MetalFrameSnapshot) {
            guard Q3_OfflineDemoTime() == offlineServerTime,
                  snapshot.shaderTime == offlineSceneTime else {
                finishOffline(status: "failed", message: "Scene advanced between samples", code: 1)
            }
            offlineSample += 1
            guard offlineSample == offlineSamples else { return }
            guard let dir = offlineDirectory else { return }
            let width = texture.width, height = texture.height
            let stride = width * 4
            var pixels = Data(count: stride * height)
            pixels.withUnsafeMutableBytes { ptr in
                texture.getBytes(ptr.baseAddress!, bytesPerRow: stride,
                                 from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                                      bitsPerPixel: 32, bytesPerRow: stride,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
                finishOffline(status: "failed", message: "PNG image creation failed", code: 1)
            }
            let encoded = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil) else {
                finishOffline(status: "failed", message: "PNG encoder unavailable", code: 1)
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                finishOffline(status: "failed", message: "PNG encoding failed", code: 1)
            }
            do {
                let name = String(format: "frame_%06d", offlineFrame)
                try (encoded as Data).write(to: dir.appendingPathComponent(name + ".png"), options: .atomic)
                let meta: [String: Any] = ["frame": offlineFrame, "serverTime": offlineServerTime,
                    "shaderTime": offlineSceneTime, "engineFrame": snapshot.frameNumber,
                    "samples": offlineSample, "width": width, "height": height, "gpuStatus": 4]
                try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])
                    .write(to: dir.appendingPathComponent(name + ".json"), options: .atomic)
                offlineFrame += 1
                offlineSample = 0
                try writeOfflineStatus("rendering")
                print("[Q3-OFFLINE] saved frame=\(offlineFrame - 1) time=\(offlineServerTime) samples=\(offlineSamples)")
                fflush(stdout)
                if offlineFrameLimit > 0 && offlineFrame >= offlineFrameLimit {
                    finishOffline(status: "preview-complete", message: "requested preview limit", code: 0)
                }
            } catch { finishOffline(status: "failed", message: "Frame write failed: \(error)", code: 1) }
        }

        /* Reusable BGRA readback buffer sized on first recorded frame. */
        private var videoReadbackBuffer: [UInt8]?
        private var debugCaptureConfigured = false
        private var debugCaptureDir: URL?
        private var debugCaptureToStdout = false
        private var debugCaptureRemaining = 0
        private var debugCaptureStartFrame: UInt32 = 120
        private var debugCaptureStride: UInt32 = 60
        private var debugCaptureLastFrame: UInt32?

        private func configureDebugFrameCaptureIfNeeded() {
            guard !debugCaptureConfigured else { return }
            debugCaptureConfigured = true
            let env = ProcessInfo.processInfo.environment
            let dir = env["Q3_CAPTURE_FRAME_DIR"] ?? ""
            debugCaptureToStdout = env["Q3_CAPTURE_STDOUT"] == "1"
            guard debugCaptureToStdout || !dir.isEmpty else { return }
            let requested = Int(env["Q3_CAPTURE_FRAMES"] ?? "0") ?? 0
            guard requested > 0 else { return }
            debugCaptureRemaining = requested
            debugCaptureStartFrame = UInt32(max(0, Int(env["Q3_CAPTURE_START_FRAME"] ?? "120") ?? 120))
            debugCaptureStride = UInt32(max(1, Int(env["Q3_CAPTURE_STRIDE"] ?? "60") ?? 60))
            if debugCaptureToStdout {
                print("[Q3-CAPTURE] enabled stdout frames=\(requested) start=\(debugCaptureStartFrame) stride=\(debugCaptureStride)")
                return
            }
            debugCaptureDir = URL(fileURLWithPath: dir, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: debugCaptureDir!,
                                                        withIntermediateDirectories: true)
                print("[Q3-CAPTURE] enabled dir=\(dir) frames=\(requested) start=\(debugCaptureStartFrame) stride=\(debugCaptureStride)")
            } catch {
                print("[Q3-CAPTURE] failed to create dir \(dir): \(error)")
                debugCaptureDir = nil
                debugCaptureRemaining = 0
            }
        }

        private func nextDebugFrameCaptureNumber() -> UInt32? {
            configureDebugFrameCaptureIfNeeded()
            guard debugCaptureRemaining > 0,
                  (debugCaptureDir != nil || debugCaptureToStdout),
                  debugFrameCounter >= debugCaptureStartFrame else { return nil }
            if let last = debugCaptureLastFrame,
               debugFrameCounter &- last < debugCaptureStride {
                return nil
            }
            debugCaptureRemaining -= 1
            debugCaptureLastFrame = debugFrameCounter
            return debugFrameCounter
        }

        private func writeDebugFrameCapture(_ bgra: UnsafeRawPointer?,
                                            width: Int,
                                            height: Int,
                                            byteCount: Int,
                                            frame: UInt32) {
            guard let bgra else { return }
            guard width > 0, height > 0, width <= 65535, height <= 65535 else { return }
            var header = [UInt8](repeating: 0, count: 18)
            header[2] = 2               // uncompressed true-colour TGA
            header[12] = UInt8(width & 0xff)
            header[13] = UInt8((width >> 8) & 0xff)
            header[14] = UInt8(height & 0xff)
            header[15] = UInt8((height >> 8) & 0xff)
            header[16] = 32             // BGRA8
            header[17] = 0x28           // 8 alpha bits, top-left origin
            var data = Data(header)
            data.append(bgra.assumingMemoryBound(to: UInt8.self), count: byteCount)
            if debugCaptureToStdout {
                // Opt-in debug transport: the host writes the console stream
                // to its chosen volume, with no device/container file mutation.
                // Indexed chunks and exact byte count let the receiver reject
                // interrupted or interleaved captures rather than reuse a frame.
                let chunkBytes = 3072
                let chunks = (data.count + chunkBytes - 1) / chunkBytes
                for index in 0..<chunks {
                    let start = index * chunkBytes
                    let payload = data.subdata(in: start..<min(start + chunkBytes, data.count)).base64EncodedString()
                    print("[Q3-CAPTURE-DATA] frame=\(frame) chunk=\(index)/\(chunks) \(payload)")
                }
                print("[Q3-CAPTURE-END] frame=\(frame) bytes=\(data.count) width=\(width) height=\(height)")
                return
            }
            guard let dir = debugCaptureDir else { return }
            let url = dir.appendingPathComponent(String(format: "frame_%06u.tga", frame))
            do {
                try data.write(to: url, options: .atomic)
                print("[Q3-CAPTURE] wrote \(url.path) \(width)x\(height)")
            } catch {
                print("[Q3-CAPTURE] write failed \(url.path): \(error)")
            }
        }

        #if DEBUG
        // Pair each readback with its actual encoded scene clock. Capture
        // numbers alone are not phase identities across independent launches.
        private func writeDebugFrameMetadata(snapshot: Q3MetalFrameSnapshot,
                                              frame: UInt32,
                                              gpuStatus: Int) {
            var meta: [String: Any] = [
                "captureFrame": Int(frame), "engineFrame": Int(snapshot.frameNumber),
                "shaderTime": Double(snapshot.shaderTime), "gpuStatus": gpuStatus,
                "worldGeneration": Int(snapshot.worldGeneration),
                "animatedMaterialGeneration": Int(Q3MetalRenderer_GetAnimatedMaterialGeneration()),
                "rtMaterialGeneration": Int(rtLastAnimatedMaterialGeneration),
                "rtMaterialSignature": String(rtLastMaterialSignature, radix: 16),
                "rtMix": Q3_RTMix(), "rtTAA": Q3_RTTAA(),
                "rtTAAAlpha": Q3_RTTAAAlpha(), "rtDenoiseRequested": Q3_RTDenoise(),
                "note": "CPU scene/material metadata paired with final drawable readback; GPU status is not visual verification"
            ]
            var stages: [[String: Any]] = []
            let count = Int(Q3MetalRenderer_GetWorldAllDrawCommandCount())
            if let ptr = Q3MetalRenderer_GetWorldAllDrawCommands() {
                for draw in UnsafeBufferPointer(start: ptr, count: count)
                    where (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS)) != 0 {
                    for stageIndex in 0..<min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES)) {
                        let stage = Self.worldStage(draw, stageIndex)
                        let name = Q3MetalRenderer_GetTextureName(stage.textureHandle).map { String(cString: $0) } ?? "unknown"
                        stages.append(["firstIndex": Int(draw.firstIndex), "stageIndex": stageIndex,
                                       "handle": Int(stage.textureHandle), "name": name,
                                       "rgbGen": Int(stage.rgbGen), "rgbWaveFunc": Int(stage.rgbWaveFunc),
                                       "rgbWave": [stage.rgbWaveBase, stage.rgbWaveAmp, stage.rgbWavePhase, stage.rgbWaveFreq]])
                    }
                }
            }
            meta["classicAnimatedStages"] = stages
            guard let data = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]) else { return }
            if let dir = debugCaptureDir {
                let url = dir.appendingPathComponent(String(format: "frame_%06u.json", frame))
                do { try data.write(to: url, options: .atomic) }
                catch { print("[Q3-CAPTURE-META] write failed frame=\(frame): \(error)") }
            }
            print("[Q3-CAPTURE-META] frame=\(frame) engineFrame=\(snapshot.frameNumber) shaderTime=\(snapshot.shaderTime) generation=\(Q3MetalRenderer_GetAnimatedMaterialGeneration()) gpuStatus=\(gpuStatus)")
        }
        #endif

        /* MTLBinaryArchive PSO cache. Strictly a compile-time accelerator:
         * every render/compute pipeline is still described by exactly the same
         * descriptor as before, the archive only lets Metal reuse already
         * compiled GPU code across launches instead of recompiling on the first
         * frame. Archives are attached via descriptor.binaryArchives; on any
         * archive error we clear it and compile the identical descriptor
         * normally, so a stale archive (OS / GPU / pixel-format change) can
         * never break rendering. */
        private static let psoBinaryArchiveName = "Q3_PSO.metallib-archive"
        private var psoBinaryArchive: (any MTLBinaryArchive)?
        private var psoBinaryArchiveURL: URL?
        private var psoBinaryArchiveDirty = false
        private var psoBinaryArchiveDisabled = false
        private var psoBinaryArchiveLogged = false

        @MainActor
        private func disablePSOBinaryArchive(_ reason: String, _ error: Error?) {
            psoBinaryArchive = nil
            psoBinaryArchiveDirty = false
            if psoBinaryArchiveDisabled { return }
            psoBinaryArchiveDisabled = true
            if let error {
                print("[Metal] PSO binary archive disabled (\(reason): \(error)); using normal pipeline compilation")
            } else {
                print("[Metal] PSO binary archive disabled (\(reason)); using normal pipeline compilation")
            }
        }

        /* The archive has to live somewhere writable - the app bundle is
         * read-only on device. A bundled Products/Q3_PSO.metallib-archive, if
         * one is shipped, seeds the writable copy on first run; otherwise the
         * store file is generated at the end of the first pipeline build. */
        private func psoBinaryArchiveStoreURL() -> URL? {
            let fm = FileManager.default
            let directory = (try? fm.url(for: .cachesDirectory,
                                         in: .userDomainMask,
                                         appropriateFor: nil,
                                         create: true))
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return directory.appendingPathComponent(Self.psoBinaryArchiveName)
        }

        private func psoBinaryArchiveSeedURL() -> URL? {
            let name = (Self.psoBinaryArchiveName as NSString).deletingPathExtension
            let ext = (Self.psoBinaryArchiveName as NSString).pathExtension
            if let bundled = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Products") {
                return bundled
            }
            return Bundle.main.url(forResource: name, withExtension: ext)
        }

        @MainActor
        private func ensurePSOBinaryArchive(device: MTLDevice) -> (any MTLBinaryArchive)? {
            if psoBinaryArchiveDisabled { return nil }
            let env = ProcessInfo.processInfo.environment
            // On the current SDK, adding instrumented render pipelines to a
            // binary archive crashes in MTLMetalScriptBuilder. Compile normally
            // for shader validation; leave the user's existing cache intact.
            if env["MTL_SHADER_VALIDATION"] == "1" || env["Q3_DISABLE_PSO_ARCHIVE"] == "1" {
                disablePSOBinaryArchive("diagnostic compilation", nil)
                return nil
            }
            if let psoBinaryArchive { return psoBinaryArchive }
            let storeURL = psoBinaryArchiveStoreURL()
            psoBinaryArchiveURL = storeURL
            let fm = FileManager.default
            if let storeURL, let seedURL = psoBinaryArchiveSeedURL(),
               !fm.fileExists(atPath: storeURL.path) {
                do {
                    try fm.copyItem(at: seedURL, to: storeURL)
                } catch {
                    print("[Metal] PSO binary archive seed copy failed (\(error))")
                }
            }
            let archiveDesc = MTLBinaryArchiveDescriptor()
            /* url == nil asks for an empty archive, which is exactly the
             * first-run case where no store file exists yet. */
            if let storeURL, fm.fileExists(atPath: storeURL.path) {
                archiveDesc.url = storeURL
            }
            do {
                psoBinaryArchive = try device.makeBinaryArchive(descriptor: archiveDesc)
                return psoBinaryArchive
            } catch {
                disablePSOBinaryArchive("open", error)
                return nil
            }
        }

        /* Persist everything added so far. Guarded by the dirty flag and only
         * called once per pipeline-creation group. */
        @MainActor
        func flushPSOBinaryArchive() {
            guard psoBinaryArchiveDirty, !psoBinaryArchiveDisabled,
                  let archive = psoBinaryArchive,
                  let storeURL = psoBinaryArchiveURL else { return }
            psoBinaryArchiveDirty = false
            do {
                try archive.serialize(to: storeURL)
                if !psoBinaryArchiveLogged {
                    psoBinaryArchiveLogged = true
                    print("[Metal] PSO binary archive cached at \(storeURL.path)")
                }
            } catch {
                disablePSOBinaryArchive("serialize", error)
            }
        }

        @MainActor
        private func makeRenderPipelineState(device: MTLDevice,
                                             descriptor: MTLRenderPipelineDescriptor) throws -> MTLRenderPipelineState {
            guard let archive = ensurePSOBinaryArchive(device: device) else {
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            do {
                try archive.addRenderPipelineFunctions(descriptor: descriptor)
                psoBinaryArchiveDirty = true
            } catch {
                disablePSOBinaryArchive("addRenderPipelineFunctions", error)
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            descriptor.binaryArchives = [archive]
            do {
                return try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                /* Stale archive vs. the current device/pixel formats is the
                 * usual cause. Same descriptor, compiled without the archive. */
                descriptor.binaryArchives = nil
                disablePSOBinaryArchive("render PSO cache miss", error)
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
        }

        @MainActor
        /* maxThreads: when non-nil, pins MTLComputePipelineDescriptor's
         * maxTotalThreadsPerThreadgroup. Left unspecified the backend must budget
         * registers for the 1024-thread worst case; the RT kernels are only ever
         * dispatched at 16x16 = 256 (see the tg MTLSize in the RT overlay path), and
         * on iPhone 18 / AGXMetalG19P the unconstrained build kills the shader
         * compiler XPC service outright:
         *   "Compilation failed due to an interrupted connection:
         *    XPC_ERROR_CONNECTION_INTERRUPTED ... after multiple retries."
         * NOTE every fallback below MUST keep the cap, hence makeCapped() rather
         * than the bare makeComputePipelineState(function:) entry point - that one
         * silently discards the constraint. */
        func makeComputePipelineState(device: MTLDevice,
                                              function: MTLFunction,
                                              maxThreads: Int? = nil) throws -> MTLComputePipelineState {
            func makeCapped() throws -> MTLComputePipelineState {
                guard let cap = maxThreads else {
                    return try device.makeComputePipelineState(function: function)
                }
                let bare = MTLComputePipelineDescriptor()
                bare.computeFunction = function
                bare.maxTotalThreadsPerThreadgroup = cap
                let (pso, _) = try device.makeComputePipelineState(descriptor: bare, options: [])
                return pso
            }
            guard let archive = ensurePSOBinaryArchive(device: device) else {
                return try makeCapped()
            }
            /* Only computeFunction (and optionally the thread cap) is set, so this
             * descriptor is equivalent to the plain entry point. */
            let descriptor = MTLComputePipelineDescriptor()
            descriptor.computeFunction = function
            if let cap = maxThreads { descriptor.maxTotalThreadsPerThreadgroup = cap }
            do {
                try archive.addComputePipelineFunctions(descriptor: descriptor)
                psoBinaryArchiveDirty = true
            } catch {
                disablePSOBinaryArchive("addComputePipelineFunctions", error)
                return try makeCapped()
            }
            descriptor.binaryArchives = [archive]
            do {
                let (pso, _) = try device.makeComputePipelineState(descriptor: descriptor, options: [])
                return pso
            } catch {
                descriptor.binaryArchives = nil
                disablePSOBinaryArchive("compute PSO cache miss", error)
                return try makeCapped()
            }
        }

        @MainActor
        private func configureRenderer(for view: MTKView) {
            guard let device = view.device else { return }

            // LOCK RESOLUTION (Quake reference) — temporary troubleshooting
            // patch. MUST live here (one-shot setup) rather than inside
            // drawableSizeWillChange, because assigning drawableSize from
            // within the delegate recursively triggers the delegate again
            // and blows the stack.
            view.autoResizeDrawable = false
            view.contentScaleFactor = 1.0
            if ProcessInfo.processInfo.environment["Q3_MATCH_PROFILE"] == "native_ipad_25" {
                view.drawableSize = Q3MetalOutputTargetSize(screen: view.window?.screen ?? UIScreen.main)
            } else {
                view.drawableSize = Q3MetalOutputTargetSize(screen: view.window?.screen ?? UIScreen.main)
            }
            // Allow CPU readback of the drawable texture for the `video`
            // command capture path (RE_TakeVideoFrame). MTKView defaults
            // to framebufferOnly = true which blocks getBytes().
            view.framebufferOnly = false

            commandQueue = device.makeCommandQueue()

            let library: MTLLibrary
            do {
                library = try device.makeLibrary(source: shaderSource, options: nil)
            } catch {
                print("[Metal] Failed to compile shaders: \(error)")
                return
            }

            let pipelineDescriptor = MTLRenderPipelineDescriptor()
            pipelineDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            pipelineDescriptor.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            pipelineDescriptor.vertexFunction = library.makeFunction(name: "q3_ui_vertex")
            pipelineDescriptor.fragmentFunction = library.makeFunction(name: "q3_ui_fragment")
            pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true
            pipelineDescriptor.colorAttachments[0].rgbBlendOperation = .add
            pipelineDescriptor.colorAttachments[0].alphaBlendOperation = .add
            pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
            pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

            pipelineDescriptor.label = "Q3.ui"
            do {
                uiPipelineState = try makeRenderPipelineState(device: device, descriptor: pipelineDescriptor)
            } catch {
                print("[Metal] Failed to create UI pipeline: \(error)")
            }

            // Per-blend-mode variants of the UI pipeline. Each Q3MetalDrawCmd
            // carries a blendMode propagated from its shader's resolved blend,
            // so 2D stages like the loading-screen `levelShotDetail` overlay
            // multiply against the levelshot (filter) instead of washing the
            // screen out as plain source-over alpha.
            let uiOpaqueDesc = MTLRenderPipelineDescriptor()
            uiOpaqueDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            uiOpaqueDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            uiOpaqueDesc.vertexFunction = library.makeFunction(name: "q3_ui_vertex")
            uiOpaqueDesc.fragmentFunction = library.makeFunction(name: "q3_ui_fragment")
            uiOpaqueDesc.colorAttachments[0].isBlendingEnabled = false
            uiOpaqueDesc.label = "Q3.ui.opaque"
            do {
                uiOpaquePipelineState = try makeRenderPipelineState(device: device, descriptor: uiOpaqueDesc)
            } catch {
                print("[Metal] Failed to create UI opaque pipeline: \(error)")
            }

            let uiAdditiveDesc = MTLRenderPipelineDescriptor()
            uiAdditiveDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            uiAdditiveDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            uiAdditiveDesc.vertexFunction = library.makeFunction(name: "q3_ui_vertex")
            uiAdditiveDesc.fragmentFunction = library.makeFunction(name: "q3_ui_fragment")
            uiAdditiveDesc.colorAttachments[0].isBlendingEnabled = true
            uiAdditiveDesc.colorAttachments[0].rgbBlendOperation = .add
            uiAdditiveDesc.colorAttachments[0].alphaBlendOperation = .add
            uiAdditiveDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            uiAdditiveDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            uiAdditiveDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            uiAdditiveDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            uiAdditiveDesc.label = "Q3.ui.additive"
            do {
                uiAdditivePipelineState = try makeRenderPipelineState(device: device, descriptor: uiAdditiveDesc)
            } catch {
                print("[Metal] Failed to create UI additive pipeline: \(error)")
            }

            /* UI alpha-modulated additive (GL_SRC_ALPHA/GL_ONE) — blendMode=1.
             * Strictly distinct from the full-additive pipeline above per
             * blend-split rule: GL_ONE/GL_ONE MUST NEVER use a pipeline
             * with sourceAlpha, and GL_SRC_ALPHA/GL_ONE MUST NEVER use
             * one/one. */
            let uiAdditiveAlphaDesc = MTLRenderPipelineDescriptor()
            uiAdditiveAlphaDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            uiAdditiveAlphaDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            uiAdditiveAlphaDesc.vertexFunction = library.makeFunction(name: "q3_ui_vertex")
            uiAdditiveAlphaDesc.fragmentFunction = library.makeFunction(name: "q3_ui_fragment")
            uiAdditiveAlphaDesc.colorAttachments[0].isBlendingEnabled = true
            uiAdditiveAlphaDesc.colorAttachments[0].writeMask = .all
            uiAdditiveAlphaDesc.colorAttachments[0].rgbBlendOperation = .add
            uiAdditiveAlphaDesc.colorAttachments[0].alphaBlendOperation = .add
            uiAdditiveAlphaDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            uiAdditiveAlphaDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            uiAdditiveAlphaDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            uiAdditiveAlphaDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            uiAdditiveAlphaDesc.label = "Q3.ui.additiveAlpha"
            do {
                uiAdditiveAlphaPipelineState = try makeRenderPipelineState(device: device, descriptor: uiAdditiveAlphaDesc)
            } catch {
                print("[Metal] Failed to create UI additive-alpha pipeline: \(error)")
            }

            let uiFilterDesc = MTLRenderPipelineDescriptor()
            uiFilterDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            uiFilterDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            uiFilterDesc.vertexFunction = library.makeFunction(name: "q3_ui_vertex")
            uiFilterDesc.fragmentFunction = library.makeFunction(name: "q3_ui_fragment")
            uiFilterDesc.colorAttachments[0].isBlendingEnabled = true
            uiFilterDesc.colorAttachments[0].rgbBlendOperation = .add
            uiFilterDesc.colorAttachments[0].alphaBlendOperation = .add
            uiFilterDesc.colorAttachments[0].sourceRGBBlendFactor = .destinationColor
            uiFilterDesc.colorAttachments[0].sourceAlphaBlendFactor = .destinationAlpha
            uiFilterDesc.colorAttachments[0].destinationRGBBlendFactor = .zero
            uiFilterDesc.colorAttachments[0].destinationAlphaBlendFactor = .zero
            uiFilterDesc.label = "Q3.ui.filter"
            do {
                uiFilterPipelineState = try makeRenderPipelineState(device: device, descriptor: uiFilterDesc)
            } catch {
                print("[Metal] Failed to create UI filter pipeline: \(error)")
            }

            let worldPipelineDescriptor = MTLRenderPipelineDescriptor()
            worldPipelineDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            worldPipelineDescriptor.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            worldPipelineDescriptor.vertexFunction = library.makeFunction(name: "q3_world_vertex")
            worldPipelineDescriptor.fragmentFunction = library.makeFunction(name: "q3_world_fragment")

            worldPipelineDescriptor.label = "Q3.world.lit"
            do {
                worldPipelineState = try makeRenderPipelineState(device: device, descriptor: worldPipelineDescriptor)
            } catch {
                print("[Metal] Failed to create world pipeline: \(error)")
            }

            let sunShadowPipelineDescriptor = MTLRenderPipelineDescriptor()
            sunShadowPipelineDescriptor.label = "Q3.world.sunShadowDepth"
            sunShadowPipelineDescriptor.vertexFunction = library.makeFunction(name: "q3_world_vertex")
            sunShadowPipelineDescriptor.fragmentFunction = nil
            sunShadowPipelineDescriptor.colorAttachments[0].pixelFormat = .invalid
            sunShadowPipelineDescriptor.depthAttachmentPixelFormat = .depth32Float
            do {
                sunShadowPipelineState = try makeRenderPipelineState(device: device, descriptor: sunShadowPipelineDescriptor)
            } catch {
                print("[Metal] Failed to create sun shadow pipeline: \(error)")
            }

            let worldFilterPipelineDescriptor = worldPipelineDescriptor.copy() as! MTLRenderPipelineDescriptor
            Self.configureBlend(worldFilterPipelineDescriptor.colorAttachments[0],
                                src: Q3GLBlendFactor.dstColor.rawValue,
                                dst: Q3GLBlendFactor.zero.rawValue)
            worldFilterPipelineDescriptor.label = "Q3.world.filter"
            do {
                worldFilterPipelineState = try makeRenderPipelineState(device: device, descriptor: worldFilterPipelineDescriptor)
            } catch {
                print("[Metal] Failed to create filter world pipeline: \(error)")
            }

            let worldAlphaPipelineDescriptor = worldPipelineDescriptor.copy() as! MTLRenderPipelineDescriptor
            Self.configureBlend(worldAlphaPipelineDescriptor.colorAttachments[0],
                                src: Q3GLBlendFactor.srcAlpha.rawValue,
                                dst: Q3GLBlendFactor.oneMinusSrcAlpha.rawValue)
            // Fog and translucent world layers use source-over coverage,
            // independent of their RGB source-alpha weighting. Squaring the
            // source alpha punched the opaque scene down to 0.75 coverage.
            worldAlphaPipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            worldAlphaPipelineDescriptor.label = "Q3.world.alpha"
            do {
                worldAlphaPipelineState = try makeRenderPipelineState(device: device, descriptor: worldAlphaPipelineDescriptor)
            } catch {
                print("[Metal] Failed to create alpha world pipeline: \(error)")
            }

            let fogVolumePipelineDescriptor = MTLRenderPipelineDescriptor()
            fogVolumePipelineDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            /* The ray-box fog pass samples the scene depth texture but does
             * not bind a depth attachment.  Leaving a depth pixel format here
             * trips Metal validation on Simulator/debug devices:
             * "renderPipelineState pixelFormat must be Invalid, as no
             * texture is set." */
            fogVolumePipelineDescriptor.depthAttachmentPixelFormat = .invalid
            fogVolumePipelineDescriptor.vertexFunction = library.makeFunction(name: "q3_fog_volume_vertex")
            fogVolumePipelineDescriptor.fragmentFunction = library.makeFunction(name: "q3_fog_volume_fragment")
            fogVolumePipelineDescriptor.colorAttachments[0].isBlendingEnabled = true
            fogVolumePipelineDescriptor.colorAttachments[0].rgbBlendOperation = .add
            fogVolumePipelineDescriptor.colorAttachments[0].alphaBlendOperation = .add
            fogVolumePipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            fogVolumePipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            fogVolumePipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            fogVolumePipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            fogVolumePipelineDescriptor.label = "Q3.fog.depthLimitedRayBox"
            do {
                fogVolumePipelineState = try makeRenderPipelineState(device: device, descriptor: fogVolumePipelineDescriptor)
            } catch {
                print("[Metal] Failed to create fog-volume pipeline: \(error)")
            }

            /* Alpha-modulated additive (blendMode=1): GL_SRC_ALPHA/GL_ONE. */
            let worldAdditivePipelineDescriptor = worldPipelineDescriptor.copy() as! MTLRenderPipelineDescriptor
            Self.configureBlend(worldAdditivePipelineDescriptor.colorAttachments[0],
                                src: Q3GLBlendFactor.srcAlpha.rawValue,
                                dst: Q3GLBlendFactor.one.rawValue)
            worldAdditivePipelineDescriptor.label = "Q3.world.additive"
            do {
                worldAdditivePipelineState = try makeRenderPipelineState(device: device, descriptor: worldAdditivePipelineDescriptor)
            } catch {
                print("[Metal] Failed to create additive world pipeline: \(error)")
            }

            /* Full-intensity additive (blendMode=5): GL_ONE/GL_ONE. Distinct
             * pipeline from worldAdditivePipelineState per strict spec. */
            let worldAdditiveFullDescriptor = worldPipelineDescriptor.copy() as! MTLRenderPipelineDescriptor
            Self.configureBlend(worldAdditiveFullDescriptor.colorAttachments[0],
                                src: Q3GLBlendFactor.one.rawValue,
                                dst: Q3GLBlendFactor.one.rawValue)
            worldAdditiveFullDescriptor.label = "Q3.world.additiveFull"
            do {
                worldAdditiveFullPipelineState = try makeRenderPipelineState(device: device, descriptor: worldAdditiveFullDescriptor)
            } catch {
                print("[Metal] Failed to create additive-full world pipeline: \(error)")
            }

            // Sky pipeline: view-direction spherical projection. No blending,
            // no depth write (depth test still uses lessEqual so if anything
            // draws over sky it occludes correctly — but sky vertex shader
            // pushes z=w so sky is always at the far plane).
            let skyPipelineDescriptor = MTLRenderPipelineDescriptor()
            skyPipelineDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            skyPipelineDescriptor.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            skyPipelineDescriptor.vertexFunction = library.makeFunction(name: "q3_sky_vertex")
            skyPipelineDescriptor.fragmentFunction = library.makeFunction(name: "q3_sky_fragment")
            skyPipelineDescriptor.label = "Q3.sky"
            do {
                skyPipelineState = try makeRenderPipelineState(device: device, descriptor: skyPipelineDescriptor)
            } catch {
                print("[Metal] Failed to create sky pipeline: \(error)")
            }

            /* Full-intensity additive sky stage (blendMode=5, GL_ONE/GL_ONE).
             * Stock Q3 cloud overlays (killsky_2 over killsky_1). */
            let skyAdditiveDescriptor = skyPipelineDescriptor.copy() as! MTLRenderPipelineDescriptor
            Self.configureBlend(skyAdditiveDescriptor.colorAttachments[0],
                                src: Q3GLBlendFactor.one.rawValue,
                                dst: Q3GLBlendFactor.one.rawValue)
            skyAdditiveDescriptor.label = "Q3.sky.additive"
            do {
                skyAdditivePipelineState = try makeRenderPipelineState(device: device, descriptor: skyAdditiveDescriptor)
            } catch {
                print("[Metal] Failed to create additive sky pipeline: \(error)")
            }

            /* Alpha-modulated additive sky stage (blendMode=1, GL_SRC_ALPHA/GL_ONE).
             * Distinct pipeline — NEVER shared with skyAdditivePipelineState. */
            let skyAdditiveAlphaDesc = skyPipelineDescriptor.copy() as! MTLRenderPipelineDescriptor
            Self.configureBlend(skyAdditiveAlphaDesc.colorAttachments[0],
                                src: Q3GLBlendFactor.srcAlpha.rawValue,
                                dst: Q3GLBlendFactor.one.rawValue)
            skyAdditiveAlphaDesc.label = "Q3.sky.additiveAlpha"
            do {
                skyAdditiveAlphaPipelineState = try makeRenderPipelineState(device: device, descriptor: skyAdditiveAlphaDesc)
            } catch {
                print("[Metal] Failed to create additive-alpha sky pipeline: \(error)")
            }

            let skyDepthDescriptor = MTLDepthStencilDescriptor()
            skyDepthDescriptor.depthCompareFunction = .lessEqual
            skyDepthDescriptor.isDepthWriteEnabled = false
            skyDepthStencilState = device.makeDepthStencilState(descriptor: skyDepthDescriptor)

            let entityPipelineDescriptor = MTLRenderPipelineDescriptor()
            entityPipelineDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            entityPipelineDescriptor.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            entityPipelineDescriptor.vertexFunction = library.makeFunction(name: "q3_entity_vertex")
            entityPipelineDescriptor.fragmentFunction = library.makeFunction(name: "q3_entity_fragment")

            entityPipelineDescriptor.label = "Q3.entity"
            do {
                entityPipelineState = try makeRenderPipelineState(device: device, descriptor: entityPipelineDescriptor)
            } catch {
                print("[Metal] Failed to create entity pipeline: \(error)")
            }

            /* Alpha-modulated additive (blendMode=1): GL_SRC_ALPHA/GL_ONE.
             * Particles, flame, muzzle-flash fringes. Source alpha
             * attenuates the added colour so transparent texels don't
             * brighten the framebuffer. */
            let entityAdditiveDesc = MTLRenderPipelineDescriptor()
            entityAdditiveDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            entityAdditiveDesc.colorAttachments[0].isBlendingEnabled = true
            entityAdditiveDesc.colorAttachments[0].writeMask = .all
            entityAdditiveDesc.colorAttachments[0].rgbBlendOperation = .add
            entityAdditiveDesc.colorAttachments[0].alphaBlendOperation = .add
            entityAdditiveDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            entityAdditiveDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            entityAdditiveDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            entityAdditiveDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            entityAdditiveDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            entityAdditiveDesc.vertexFunction = library.makeFunction(name: "q3_entity_vertex")
            entityAdditiveDesc.fragmentFunction = library.makeFunction(name: "q3_entity_fragment")
            entityAdditiveDesc.label = "Q3.entity.additive"
            do {
                entityAdditivePipelineState = try makeRenderPipelineState(device: device, descriptor: entityAdditiveDesc)
            } catch {
                print("[Metal] Failed to create additive entity pipeline: \(error)")
            }

            /* Full-intensity additive (blendMode=5): GL_ONE/GL_ONE.
             * Explosion cores, rail cores, high-energy effects. Source
             * alpha is IGNORED — whatever the fragment outputs is added
             * verbatim to the framebuffer. Kept strictly separate from
             * the alpha-modulated additive pipeline above per task spec:
             * "NO FALLBACK / NO MERGE / NO SHARING". */
            let entityAdditiveFullDesc = MTLRenderPipelineDescriptor()
            entityAdditiveFullDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            entityAdditiveFullDesc.colorAttachments[0].isBlendingEnabled = true
            entityAdditiveFullDesc.colorAttachments[0].writeMask = .all
            entityAdditiveFullDesc.colorAttachments[0].rgbBlendOperation = .add
            entityAdditiveFullDesc.colorAttachments[0].alphaBlendOperation = .add
            entityAdditiveFullDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            entityAdditiveFullDesc.colorAttachments[0].destinationRGBBlendFactor = .one
            entityAdditiveFullDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            entityAdditiveFullDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            entityAdditiveFullDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            entityAdditiveFullDesc.vertexFunction = library.makeFunction(name: "q3_entity_vertex")
            entityAdditiveFullDesc.fragmentFunction = library.makeFunction(name: "q3_entity_fragment")
            entityAdditiveFullDesc.label = "Q3.entity.additiveFull"
            do {
                entityAdditiveFullPipelineState = try makeRenderPipelineState(device: device, descriptor: entityAdditiveFullDesc)
            } catch {
                print("[Metal] Failed to create additive-full entity pipeline: \(error)")
            }

            let entityAlphaDesc = MTLRenderPipelineDescriptor()
            entityAlphaDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            entityAlphaDesc.colorAttachments[0].isBlendingEnabled = true
            entityAlphaDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            entityAlphaDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            entityAlphaDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            entityAlphaDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            entityAlphaDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            entityAlphaDesc.vertexFunction = library.makeFunction(name: "q3_entity_vertex")
            entityAlphaDesc.fragmentFunction = library.makeFunction(name: "q3_entity_fragment")
            entityAlphaDesc.label = "Q3.entity.alpha"
            do {
                entityAlphaPipelineState = try makeRenderPipelineState(device: device, descriptor: entityAlphaDesc)
            } catch {
                print("[Metal] Failed to create alpha entity pipeline: \(error)")
            }

            let entityFilterDesc = MTLRenderPipelineDescriptor()
            entityFilterDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            entityFilterDesc.colorAttachments[0].isBlendingEnabled = true
            entityFilterDesc.colorAttachments[0].writeMask = .all
            entityFilterDesc.colorAttachments[0].rgbBlendOperation = .add
            entityFilterDesc.colorAttachments[0].alphaBlendOperation = .add
            entityFilterDesc.colorAttachments[0].sourceRGBBlendFactor = .destinationColor
            entityFilterDesc.colorAttachments[0].destinationRGBBlendFactor = .zero
            entityFilterDesc.colorAttachments[0].sourceAlphaBlendFactor = .zero
            entityFilterDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            entityFilterDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            entityFilterDesc.vertexFunction = library.makeFunction(name: "q3_entity_vertex")
            entityFilterDesc.fragmentFunction = library.makeFunction(name: "q3_entity_fragment")
            entityFilterDesc.label = "Q3.entity.filter"
            do {
                entityFilterPipelineState = try makeRenderPipelineState(device: device, descriptor: entityFilterDesc)
            } catch {
                print("[Metal] Failed to create filter entity pipeline: \(error)")
            }

            // Subtract (GL_ZERO / GL_ONE_MINUS_SRC_COLOR) — out = dst * (1 - src).
            // Used by blood marks, bullet marks, burn marks, markShadow.
            // Dark-valued source bytes darken the destination without
            // replacing it. Without this pipeline, those decals were
            // falling through to additive which made them invisible
            // against lit stone/metal surfaces.
            let entitySubtractDesc = MTLRenderPipelineDescriptor()
            entitySubtractDesc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            entitySubtractDesc.colorAttachments[0].isBlendingEnabled = true
            entitySubtractDesc.colorAttachments[0].writeMask = .all
            entitySubtractDesc.colorAttachments[0].rgbBlendOperation = .add
            entitySubtractDesc.colorAttachments[0].alphaBlendOperation = .add
            entitySubtractDesc.colorAttachments[0].sourceRGBBlendFactor = .zero
            entitySubtractDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceColor
            // These decals modify scene RGB, not its coverage. Preserve
            // destination alpha so transparent padding cannot punch holes
            // in postprocessing, MetalFX inputs, or exported frames.
            entitySubtractDesc.colorAttachments[0].sourceAlphaBlendFactor = .zero
            entitySubtractDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
            entitySubtractDesc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
            entitySubtractDesc.vertexFunction = library.makeFunction(name: "q3_entity_vertex")
            entitySubtractDesc.fragmentFunction = library.makeFunction(name: "q3_entity_fragment")
            entitySubtractDesc.label = "Q3.entity.subtract"
            do {
                entitySubtractPipelineState = try makeRenderPipelineState(device: device, descriptor: entitySubtractDesc)
            } catch {
                print("[Metal] Failed to create subtract entity pipeline: \(error)")
            }

            // Depth state for additive entities — read but no write
            let additiveEntityDepthDesc = MTLDepthStencilDescriptor()
            additiveEntityDepthDesc.depthCompareFunction = .lessEqual
            additiveEntityDepthDesc.isDepthWriteEnabled = false
            additiveEntityDepthStencilState = device.makeDepthStencilState(descriptor: additiveEntityDepthDesc)

            // Always-pass depth for multi-scene HUD sub-scenes
            let alwaysPassDesc = MTLDepthStencilDescriptor()
            alwaysPassDesc.depthCompareFunction = .always
            alwaysPassDesc.isDepthWriteEnabled = false
            alwaysPassDepthStencilState = device.makeDepthStencilState(descriptor: alwaysPassDesc)

            let uiSamplerDescriptor = MTLSamplerDescriptor()
            uiSamplerDescriptor.minFilter = .linear
            uiSamplerDescriptor.magFilter = .linear
            uiSamplerDescriptor.sAddressMode = .clampToEdge
            uiSamplerDescriptor.tAddressMode = .clampToEdge
            uiSamplerState = device.makeSamplerState(descriptor: uiSamplerDescriptor)

            let worldSamplerDescriptor = MTLSamplerDescriptor()
            worldSamplerDescriptor.minFilter = .linear
            worldSamplerDescriptor.magFilter = .linear
            worldSamplerDescriptor.sAddressMode = .repeat
            worldSamplerDescriptor.tAddressMode = .repeat
            worldSamplerState = device.makeSamplerState(descriptor: worldSamplerDescriptor)

            let depthDescriptor = MTLDepthStencilDescriptor()
            depthDescriptor.isDepthWriteEnabled = true
            depthDescriptor.depthCompareFunction = .lessEqual
            depthStencilState = device.makeDepthStencilState(descriptor: depthDescriptor)

            let sunShadowDepthDescriptor = MTLDepthStencilDescriptor()
            sunShadowDepthDescriptor.isDepthWriteEnabled = true
            sunShadowDepthDescriptor.depthCompareFunction = .lessEqual
            sunShadowDepthStencilState = device.makeDepthStencilState(descriptor: sunShadowDepthDescriptor)

            let additiveDepthDescriptor = MTLDepthStencilDescriptor()
            additiveDepthDescriptor.isDepthWriteEnabled = false
            additiveDepthDescriptor.depthCompareFunction = .lessEqual
            additiveDepthStencilState = device.makeDepthStencilState(descriptor: additiveDepthDescriptor)

            let fogEqualDepthDescriptor = MTLDepthStencilDescriptor()
            fogEqualDepthDescriptor.isDepthWriteEnabled = false
            fogEqualDepthDescriptor.depthCompareFunction = .equal
            fogEqualDepthStencilState = device.makeDepthStencilState(descriptor: fogEqualDepthDescriptor)

            let additiveLessDepthDescriptor = MTLDepthStencilDescriptor()
            additiveLessDepthDescriptor.isDepthWriteEnabled = false
            /* WAS .less — caused the powerups/quadWeapon chrome shell (and
             * all other shell-shader entities: powerups/quad, regen,
             * battlesuit, battleWeapon) to fail the depth test against
             * the underlying model. Sequence: (1) gun renders with depth
             * write → writes depth Z at gun surface; (2) chrome shell
             * renders with deformWave +0.5 unit offset → vertex shader
             * pushes shell verts toward camera; (3) under RF_DEPTHHACK
             * (which compresses the viewmodel's depth range to a tiny
             * near-z slice via viewport zRange / depth bias), the
             * 0.5-world-unit deform offset projects to *the same NDC
             * depth* as the gun surface; (4) `.less` requires strictly
             * less → equal-z FAILS → chrome rejected, invisible.
             * PC Q3 uses GL_LEQUAL for blend passes (ioq3 default
             * GLS_DEPTHFUNC_LEQUAL) so equal-z passes through. Matching
             * that fixes the chrome-shell invisibility while still
             * preventing additive effects from drawing through closer
             * solid geometry. Diff confirmed via /tmp/metalshader.log
             * QUAD-EMIT trace: chrome shell IS emitted every frame with
             * blendMode=5 ADDITIVE_FULL, tcGenEnv=1, deformWaveFunc=1
             * — all flags correct, only depth compare was rejecting it. */
            additiveLessDepthDescriptor.depthCompareFunction = .lessEqual
            additiveLessDepthStencilState = device.makeDepthStencilState(descriptor: additiveLessDepthDescriptor)

            // Depth-hack state for first-person viewmodel (STEP 8).
            // Q3's depth-hack trick compresses the weapon's depth range so
            // the gun isn't clipped by walls. Depth TEST still runs with
            // .lessEqual so the model's OWN parts occlude each other
            // correctly; the previous .always disabled the test entirely,
            // which broke self-occlusion inside the weapon mesh (e.g.
            // barrel showing through the gun body).
            let depthHackDescriptor = MTLDepthStencilDescriptor()
            depthHackDescriptor.isDepthWriteEnabled = true
            depthHackDescriptor.depthCompareFunction = .lessEqual
            depthHackDepthStencilState = device.makeDepthStencilState(descriptor: depthHackDescriptor)

            /* Every render pipeline has now been described; persist the
             * archive so the next launch loads compiled GPU code. */
            flushPSOBinaryArchive()
        }

        private func uploadVertices(_ vertices: UnsafeBufferPointer<Q3MetalVertex>, device: MTLDevice?, slot: Int) -> MTLBuffer? {
            guard let device else { return nil }

            let clampedSlot = max(0, min(slot, Self.maxInflightFrames - 1))
            let requiredLength = vertices.count * MemoryLayout<GPUVertex>.stride
            if requiredLength == 0 {
                return nil
            }

            if vertexBuffers[clampedSlot] == nil || requiredLength > vertexBufferCapacities[clampedSlot] {
                let nextCapacity = max(requiredLength, max(vertexBufferCapacities[clampedSlot] * 2, 4096))
                vertexBuffers[clampedSlot] = device.makeBuffer(length: nextCapacity, options: .storageModeShared)
                vertexBuffers[clampedSlot]?.label = "Q3.vb.ui.slot\(clampedSlot)"
                vertexBufferCapacities[clampedSlot] = nextCapacity
            }

            guard let vertexBuffer = vertexBuffers[clampedSlot],
                  let rawPointer = vertexBuffer.contents().bindMemory(to: GPUVertex.self, capacity: vertices.count) as UnsafeMutablePointer<GPUVertex>? else {
                return nil
            }

            for i in 0..<vertices.count {
                let vertex = vertices[i]
                rawPointer[i] = GPUVertex(
                    position: SIMD2<Float>(vertex.position.0, vertex.position.1),
                    texCoord: SIMD2<Float>(vertex.texCoord.0, vertex.texCoord.1),
                    color: SIMD4<Float>(vertex.color.0, vertex.color.1, vertex.color.2, vertex.color.3)
                )
            }

            return vertexBuffer
        }

        func uploadWorldBuffers(device: MTLDevice?, generation: UInt32) -> MTLBuffer? {
            guard let device,
                  let verticesPointer = Q3MetalRenderer_GetWorldVertices(),
                  let indicesPointer = Q3MetalRenderer_GetWorldIndices(),
                  let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee
            else { return nil }

            if cachedWorldGeneration == generation, let worldVertexBuffer {
                let neededIndexBytes = Int(snapshot.worldIndexCount) * MemoryLayout<UInt32>.stride
                if worldIndexBuffer?.length ?? 0 >= neededIndexBytes {
                    return worldVertexBuffer
                }
                // Buffer too small for current map (e.g. nv15 needs 3MB, q3dm1 only 200KB).
                // Fall through to re-allocate.
            }

            let vertexCount = Int(snapshot.worldVertexCount)
            let indexCount = Int(snapshot.worldIndexCount)
            guard vertexCount > 0, indexCount > 0 else { return nil }

            let sourceVertices = UnsafeBufferPointer(start: verticesPointer, count: vertexCount)
            var gpuVertices = [GPUWorldVertex]()
            gpuVertices.reserveCapacity(vertexCount)
            for vertex in sourceVertices {
                    gpuVertices.append(
                        GPUWorldVertex(
                            position: SIMD3<Float>(vertex.position.0, vertex.position.1, vertex.position.2),
                            texCoord: SIMD2<Float>(vertex.texCoord.0, vertex.texCoord.1),
                            lightmapTexCoord: SIMD2<Float>(vertex.lightmapTexCoord.0, vertex.lightmapTexCoord.1),
                            normal: SIMD3<Float>(vertex.normal.0, vertex.normal.1, vertex.normal.2),
                            color: SIMD4<Float>(vertex.color.0, vertex.color.1, vertex.color.2, vertex.color.3),
                            autospriteCenter: SIMD4<Float>(
                                vertex.autospriteCenter.0,
                                vertex.autospriteCenter.1,
                                vertex.autospriteCenter.2,
                                vertex.autospriteCenter.3),
                            autospriteLongAxis: SIMD4<Float>(
                                vertex.autospriteLongAxis.0,
                                vertex.autospriteLongAxis.1,
                                vertex.autospriteLongAxis.2,
                                vertex.autospriteLongAxis.3),
                            lightingDiffuse: SIMD3<Float>(
                                vertex.lightingDiffuse.0,
                                vertex.lightingDiffuse.1,
                                vertex.lightingDiffuse.2)
                        )
                    )
                }

            let sourceIndices = UnsafeBufferPointer(start: indicesPointer, count: indexCount)
            guard let sourceIndexBase = sourceIndices.baseAddress else {
                return nil
            }
            worldVertexBuffer = device.makeBuffer(
                bytes: gpuVertices,
                length: gpuVertices.count * MemoryLayout<GPUWorldVertex>.stride,
                options: .storageModeShared
            )
            worldVertexBuffer?.label = "Q3.vb.world"
            worldIndexBuffer = device.makeBuffer(
                bytes: sourceIndexBase,
                length: sourceIndices.count * MemoryLayout<UInt32>.stride,
                options: .storageModeShared
            )
            worldIndexBuffer?.label = "Q3.ib.world"
            cachedWorldGeneration = generation
            worldAccelerationStructure = nil
            worldASBuilt = false
            worldASGeneration = 0
            // Purge PBR texture caches on map change — the previous map's
            // 3840x3840 PBR textures consume ~2.2 GB alone; without this,
            // switching maps accumulates textures until iOS kills the app
            // at its ~3.3 GB memory limit (EXC_RESOURCE MEMORY).
            resetPBRTextureMemoryAccounting(reason: "world-generation-\(generation)")
            pbrAlbedoCache.removeAll(keepingCapacity: false)
            pbrNormalCache.removeAll(keepingCapacity: false)
            pbrRoughnessCache.removeAll(keepingCapacity: false)
            pbrMetallicCache.removeAll(keepingCapacity: false)
            pbrRoughnessAuthoredLoaded.removeAll(keepingCapacity: false)
            pbrMetallicAuthoredLoaded.removeAll(keepingCapacity: false)
            pbrEmissiveCache.removeAll(keepingCapacity: false)
            pbrHeightCache.removeAll(keepingCapacity: false)
            pbrTriedAndMissed.removeAll(keepingCapacity: false)
            pbrNormalTried.removeAll(keepingCapacity: false)
            pbrRoughnessTried.removeAll(keepingCapacity: false)
            pbrMetallicTried.removeAll(keepingCapacity: false)
            entityAtlasAlbedoCache.removeAll(keepingCapacity: false)
            entityAtlasIsCaptureCache.removeAll(keepingCapacity: false)
            entityAtlasAlbedoMissed.removeAll(keepingCapacity: false)
            pbrEmissiveTried.removeAll(keepingCapacity: false)
            pbrHeightTried.removeAll(keepingCapacity: false)
            loggedParallaxHandles.removeAll(keepingCapacity: false)
            textureCache.removeAll(keepingCapacity: false)
            rtASVertexBuffer = nil
            rtPreviousWorldVertexBuffer = nil
            rtWorldGeometryTime = nil
            rtWorldBulges.removeAll(keepingCapacity: true)
            rtWaterWaves.removeAll(keepingCapacity: true)
            rtASPositionBuffer = nil
            rtASIndexBuffer = nil
            entityASDemandSuspended = false
            entityASDemandLowFrames = 0
            entityASDemandLastGatePass = 0
            entityASDemandLastCandidates = 0
            return worldVertexBuffer
        }

        private func cachedWorldBuffersForPortal(snapshot: Q3MetalFrameSnapshot,
                                                 generation: UInt32) -> (vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer)? {
            // Portal pre-pass must be RT-invisible: never call
            // uploadWorldBuffers here, because its miss path invalidates
            // world AS state and PBR/material caches for real map changes.
            guard cachedWorldGeneration == generation,
                  let vertexBuffer = worldVertexBuffer,
                  let indexBuffer = worldIndexBuffer else {
                return nil
            }
            let neededIndexBytes = Int(snapshot.worldIndexCount) * MemoryLayout<UInt32>.stride
            guard indexBuffer.length >= neededIndexBytes else {
                return nil
            }
            return (vertexBuffer, indexBuffer)
        }

        private func uploadEntityBuffers(device: MTLDevice?, slot: Int) -> (vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer)? {
            guard let device,
                  let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee,
                  let verticesPointer = Q3MetalRenderer_GetEntityVertices(),
                  let indicesPointer = Q3MetalRenderer_GetEntityIndices()
            else { return nil }

            let clampedSlot = max(0, min(slot, Self.maxInflightFrames - 1))
            let vertexCount = Int(snapshot.entityVertexCount)
            let indexCount = Int(snapshot.entityIndexCount)
            guard vertexCount > 0, indexCount > 0 else { return nil }

            let vertexLength = vertexCount * MemoryLayout<GPUEntityVertex>.stride
            if entityVertexBuffers[clampedSlot] == nil || vertexLength > entityVertexBufferCapacities[clampedSlot] {
                let nextCapacity = max(vertexLength, max(entityVertexBufferCapacities[clampedSlot] * 2, 4096))
                entityVertexBuffers[clampedSlot] = device.makeBuffer(length: nextCapacity, options: .storageModeShared)
                entityVertexBuffers[clampedSlot]?.label = "Q3.vb.entity.slot\(clampedSlot)"
                entityVertexBufferCapacities[clampedSlot] = nextCapacity
            }

            guard let entityVertexBuffer = entityVertexBuffers[clampedSlot],
                  let rawVertexPointer = entityVertexBuffer.contents().bindMemory(to: GPUEntityVertex.self, capacity: vertexCount) as UnsafeMutablePointer<GPUEntityVertex>?
            else {
                return nil
            }

            let sourceVertices = UnsafeBufferPointer(start: verticesPointer, count: vertexCount)
            for i in 0..<vertexCount {
                let vertex = sourceVertices[i]
                rawVertexPointer[i] = GPUEntityVertex(
                    position: SIMD3<Float>(vertex.position.0, vertex.position.1, vertex.position.2),
                    texCoord: SIMD2<Float>(vertex.texCoord.0, vertex.texCoord.1),
                    color: SIMD4<Float>(vertex.color.0, vertex.color.1, vertex.color.2, vertex.color.3),
                    normal: SIMD3<Float>(vertex.normal.0, vertex.normal.1, vertex.normal.2),
                    lightmapTexCoord: SIMD2<Float>(vertex.lightmapTexCoord.0, vertex.lightmapTexCoord.1)
                )
            }

            let indexLength = indexCount * MemoryLayout<UInt32>.stride
            if entityIndexBuffers[clampedSlot] == nil || indexLength > entityIndexBufferCapacities[clampedSlot] {
                let nextCapacity = max(indexLength, max(entityIndexBufferCapacities[clampedSlot] * 2, 4096))
                entityIndexBuffers[clampedSlot] = device.makeBuffer(length: nextCapacity, options: .storageModeShared)
                entityIndexBuffers[clampedSlot]?.label = "Q3.ib.entity.slot\(clampedSlot)"
                entityIndexBufferCapacities[clampedSlot] = nextCapacity
            }

            guard let entityIndexBuffer = entityIndexBuffers[clampedSlot],
                  let rawIndexPointer = entityIndexBuffer.contents().bindMemory(to: UInt32.self, capacity: indexCount) as UnsafeMutablePointer<UInt32>?
            else {
                return nil
            }

            let sourceIndices = UnsafeBufferPointer(start: indicesPointer, count: indexCount)
            for i in 0..<indexCount {
                rawIndexPointer[i] = sourceIndices[i]
            }

            return (entityVertexBuffer, entityIndexBuffer)
        }

        func texture(for handle: UInt32, device: MTLDevice?) -> MTLTexture? {
            guard let device else { return nil }

            var info = Q3MetalTextureInfo()
            guard Q3MetalRenderer_GetTextureInfo(handle, &info) != 0,
                  let rgbaBytes = info.rgbaBytes
            else {
                return nil
            }

            guard info.width > 0, info.height > 0 else {
                return nil
            }

            if let cached = textureCache[handle], cached.generation == info.generation {
                return cached.texture
            }

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: Int(info.width),
                height: Int(info.height),
                mipmapped: false
            )
            descriptor.usage = .shaderRead
            /* Populated with replace(region:...), so the texture has to be
             * CPU-writable. Leaving storageMode unset inherits the platform
             * default (.managed on Mac Catalyst), which carries a second
             * GPU-side copy the renderer never reads and inflates the
             * residency shown in GPU traces. */
            descriptor.storageMode = .shared

            guard let texture = device.makeTexture(descriptor: descriptor) else {
                return nil
            }
            if let namePtr = Q3MetalRenderer_GetTextureName(handle) {
                let name = String(cString: namePtr)
                texture.label = name.isEmpty ? "Q3.tex.\(handle)" : "Q3.tex.\(handle):\(name)"
            } else {
                texture.label = "Q3.tex.\(handle)"
            }

            let bytesPerRow = Int(info.width) * 4
            texture.replace(
                region: MTLRegionMake2D(0, 0, Int(info.width), Int(info.height)),
                mipmapLevel: 0,
                withBytes: rgbaBytes,
                bytesPerRow: bytesPerRow
            )

            textureCache[handle] = (generation: info.generation, texture: texture)
            return texture
        }

        private func makeOrthoProjection(width: Float, height: Float) -> simd_float4x4 {
            simd_float4x4(columns: (
                SIMD4<Float>(2.0 / width, 0, 0, 0),
                SIMD4<Float>(0, -2.0 / height, 0, 0),
                SIMD4<Float>(0, 0, 1, 0),
                SIMD4<Float>(-1, 1, 0, 1)
            ))
        }

        private func makeSunShadowOrtho(width: Float, height: Float, near: Float, far: Float) -> simd_float4x4 {
            let depth = max(far - near, 1.0)
            return simd_float4x4(columns: (
                SIMD4<Float>(2.0 / max(width, 1.0), 0, 0, 0),
                SIMD4<Float>(0, 2.0 / max(height, 1.0), 0, 0),
                SIMD4<Float>(0, 0, 1.0 / depth, 0),
                SIMD4<Float>(0, 0, -near / depth, 1)
            ))
        }

        private func makeSunShadowViewProjection(center: SIMD3<Float>, sunDir rawSunDir: SIMD3<Float>) -> simd_float4x4 {
            let sunDirLen = simd_length(rawSunDir)
            let sunDir = sunDirLen > 1e-4 ? rawSunDir / sunDirLen : SIMD3<Float>(0.3, 0.5, 0.7)
            let forward = -sunDir
            let upHint: SIMD3<Float> = abs(simd_dot(forward, SIMD3<Float>(0, 0, 1))) > 0.92
                ? SIMD3<Float>(0, 1, 0)
                : SIMD3<Float>(0, 0, 1)
            let right = simd_normalize(simd_cross(upHint, forward))
            let up = simd_normalize(simd_cross(forward, right))
            let span: Float = 4096.0
            let depth: Float = 8192.0
            let eye = center + sunDir * (depth * 0.5)
            let view = simd_float4x4(columns: (
                SIMD4<Float>(right.x, up.x, forward.x, 0),
                SIMD4<Float>(right.y, up.y, forward.y, 0),
                SIMD4<Float>(right.z, up.z, forward.z, 0),
                SIMD4<Float>(-simd_dot(eye, right), -simd_dot(eye, up), -simd_dot(eye, forward), 1)
            ))
            return makeSunShadowOrtho(width: span, height: span, near: 1.0, far: depth) * view
        }

        private func ensureSunShadowTexture(device: MTLDevice, size: Int = 512) -> MTLTexture? {
            if let tex = sunShadowTexture,
               sunShadowTextureSize.width == size,
               sunShadowTextureSize.height == size {
                return tex
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                width: size,
                                                                height: size,
                                                                mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = "Q3.sun.shadow.depth"
            sunShadowTexture = tex
            sunShadowTextureSize = MTLSize(width: size, height: size, depth: 1)
            return tex
        }

        private func encodeSunShadowMap(commandBuffer: MTLCommandBuffer,
                                        device: MTLDevice,
                                        snapshot: Q3MetalFrameSnapshot,
                                        sceneView: Q3MetalSceneView) -> (texture: MTLTexture, matrix: simd_float4x4)? {
            guard Q3_PBRSunShadows() != 0,
                  snapshot.worldCommandCount > 0,
                  let pipeline = sunShadowPipelineState,
                  let depthState = sunShadowDepthStencilState,
                  let shadowTexture = ensureSunShadowTexture(device: device),
                  let worldVertexBuffer = uploadWorldBuffers(device: device, generation: snapshot.worldGeneration),
                  let worldIndexBuffer,
                  let drawsPtr = Q3MetalRenderer_GetWorldDrawCommands() else {
                return nil
            }
            _ = ensureRTLightBuffer(device: device)
            guard rtLightCount > 0,
                  let sun = rtLightsCPU.first,
                  sun.dirType.w == 0 else {
                return nil
            }
            let center = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
            let sunDir = SIMD3<Float>(sun.dirType.x, sun.dirType.y, sun.dirType.z)
            let shadowMatrix = makeSunShadowViewProjection(center: center, sunDir: sunDir)
            let pass = MTLRenderPassDescriptor()
            pass.depthAttachment.texture = shadowTexture
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 1.0
            guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            enc.label = "Q3.sun.shadow"
            enc.setViewport(MTLViewport(originX: 0, originY: 0,
                                        width: Double(shadowTexture.width),
                                        height: Double(shadowTexture.height),
                                        znear: 0, zfar: 1))
            enc.setRenderPipelineState(pipeline)
            enc.setDepthStencilState(depthState)
            enc.setFrontFacing(.clockwise)
            enc.setVertexBuffer(worldVertexBuffer, offset: 0, index: 0)
            var shadowUniforms = WorldUniforms(viewProjection: shadowMatrix,
                                               cameraPos: center,
                                               cameraRight: SIMD3<Float>(1, 0, 0),
                                               cameraUp: SIMD3<Float>(0, 0, 1))
            shadowUniforms.sunDir = sunDir
            shadowUniforms.sunIntensity = sun.colorIntensity.w
            shadowUniforms.sunColor = SIMD4<Float>(sun.colorIntensity.x, sun.colorIntensity.y, sun.colorIntensity.z, 1)
            enc.setVertexBytes(&shadowUniforms, length: MemoryLayout<WorldUniforms>.stride, index: 1)

            let draws = UnsafeBufferPointer(start: drawsPtr, count: Int(snapshot.worldCommandCount))
            let skyFlagBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_SKY)
            let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
            var castDraws = 0
            for draw in draws {
                if draw.indexCount == 0 || (draw.flags & skyFlagBit) != 0 || (draw.flags & fogOnlyBit) != 0 { continue }
                let stageCount = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
                if stageCount <= 0 { continue }
                var castStage: Q3MetalWorldStage? = nil
                for i in 0..<stageCount {
                    let st = Self.worldStage(draw, i)
                    if st.useLightmap == 0 && Self.worldRenderPass(for: st) == 0 {
                        castStage = st
                        break
                    }
                }
                guard let stage = castStage else { continue }
                let (tv0, tv1) = Self.tcGenVectors(stage)
                var drawUniforms = WorldDrawUniforms(
                    tcGen: Float(stage.tcGen),
                    tcModCount: 0,
                    rgbGen: Float(stage.rgbGen),
                    alphaGen: Float(stage.alphaGen),
                    blendMode: 0,
                    timeSeconds: snapshot.shaderTime,
                    rgbWaveFunc: stage.rgbWaveFunc,
                    alphaWaveFunc: stage.alphaWaveFunc,
                    tcModType: SIMD4<Float>(0, 0, 0, 0),
                    tcModParams0: SIMD4<Float>(0, 0, 0, 0),
                    tcModParams1: SIMD4<Float>(0, 0, 0, 0),
                    tcModParams2: SIMD4<Float>(0, 0, 0, 0),
                    tcModParams3: SIMD4<Float>(0, 0, 0, 0),
                    rgbWaveParams: SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp, stage.rgbWavePhase, stage.rgbWaveFreq),
                    alphaWaveParams: SIMD4(stage.alphaWaveBase, stage.alphaWaveAmp, stage.alphaWavePhase, stage.alphaWaveFreq),
                    rgbConstColor: SIMD4(stage.rgbConstColor.0, stage.rgbConstColor.1, stage.rgbConstColor.2, stage.alphaConst),
                    entityColor: SIMD4(1, 1, 1, 1),
                    fogColorDistance: SIMD4<Float>(0, 0, 0, 0),
                    tcGenVec0: tv0,
                    tcGenVec1: tv1,
                    deformWaveFunc: stage.deformWaveFunc,
                    deformWaveDiv: stage.deformWaveDiv != 0 ? stage.deformWaveDiv : 1.0,
                    deformWaveBase: stage.deformWaveBase,
                    deformWaveAmp: stage.deformWaveAmp,
                    deformWavePhase: stage.deformWavePhase,
                    deformWaveFreq: stage.deformWaveFreq,
                    deformMoveFunc: stage.deformMoveFunc,
                    deformMoveVector: SIMD3(stage.deformMoveVector.0, stage.deformMoveVector.1, stage.deformMoveVector.2),
                    deformMoveBase: stage.deformMoveBase,
                    deformMoveAmp: stage.deformMoveAmp,
                    deformMovePhase: stage.deformMovePhase,
                    deformMoveFreq: stage.deformMoveFreq,
                    deformBulgeWidth: stage.deformBulgeWidth,
                    deformBulgeHeight: stage.deformBulgeHeight,
                    deformBulgeSpeed: stage.deformBulgeSpeed,
                    autospriteMode: 0,
                    debugMode: 0,
                    forceWhiteVertColor: 0,
                    alphaTestThreshold: 0,
                    fogOnly: 0,
                    stageUsesLightmap: 0,
                    drawHasLightmapStage: 0,
                    pbrRoughness: stage.pbrRoughness,
                    pbrMetallic: stage.pbrMetallic,
                    _pad0: 0)
                enc.setCullMode(Self.metalCullMode(for: stage.cullMode))
                enc.setVertexBytes(&drawUniforms, length: MemoryLayout<WorldDrawUniforms>.stride, index: 2)
                enc.drawIndexedPrimitives(type: .triangle,
                                          indexCount: Int(draw.indexCount),
                                          indexType: .uint32,
                                          indexBuffer: worldIndexBuffer,
                                          indexBufferOffset: Int(draw.firstIndex) * MemoryLayout<UInt32>.stride)
                castDraws += 1
            }
            enc.endEncoding()
            let mapKey = rtLightMapName.isEmpty ? "<unknown>" : rtLightMapName
            if sunShadowLoggedMaps.insert(mapKey).inserted {
                pbrLog("[Q3-SUNSHADOW] map='\(mapKey)' size=\(shadowTexture.width)x\(shadowTexture.height) casters=\(castDraws) sunDir=(\(sunDir.x),\(sunDir.y),\(sunDir.z))")
            }
            return (shadowTexture, shadowMatrix)
        }

        /* Encodes the main scene's camera-facing additive flare billboards.
         * Returns true only when a flare draw was actually encoded. When the
         * depth-limited fog ray-box is active this must run before that fog
         * pass so the fog attenuates light sprites instead of letting them
         * punch bright Q3.entity.additive artifacts through the final Q3.ui
         * framebuffer state. */
        @discardableResult
        private func encodeMainFlarePass(encoder: MTLRenderCommandEncoder,
                                         sceneView: Q3MetalSceneView,
                                         snapshot: Q3MetalFrameSnapshot,
                                         device: MTLDevice?) -> Bool {
            guard Q3MetalRenderer_GetFlareCount() > 0,
                  Q3MetalRenderer_GetFlareTextureHandle() != 0,
                  let flarePipeline = entityAdditivePipelineState,
                  let flareDepth = additiveLessDepthStencilState ?? additiveEntityDepthStencilState,
                  let flareTexture = texture(for: Q3MetalRenderer_GetFlareTextureHandle(), device: device) else {
                return false
            }

            let flareViewProjection = makeWorldViewProjection(sceneView)
            var flareUniforms = EntityUniforms(viewProjection: flareViewProjection)
            flareUniforms.cameraPos = SIMD3<Float>(sceneView.viewOrigin.0,
                                                   sceneView.viewOrigin.1,
                                                   sceneView.viewOrigin.2)
            flareUniforms.suppressDlights = 1

            encoder.setRenderPipelineState(flarePipeline)
            encoder.setDepthStencilState(flareDepth)
            encoder.setCullMode(.none)
            // Flare disc texture (Q3 tr.flareShader image) must clampToEdge
            // — with .repeat the falloff disc tiles across the framebuffer
            // and the rings persist through the fog volume into Q3.ui (see
            // fog-fix comment at encodeMainFlarePass call site). uiSampler
            // is the existing clampToEdge sampler created at line ~4031.
            encoder.setFragmentSamplerState(uiSamplerState, index: 0)
            encoder.setFragmentTexture(flareTexture, index: 0)
            // q3_entity_fragment is shared with full entity PBR draws. Flares
            // are classic additive billboards, but Metal API validation still
            // requires every declared fragment resource that the function may
            // read to be bound. Mirror the sub-scene/entity default no-op
            // bindings so q3dm4 flare-heavy maps do not assert under
            // MTL_DEBUG_LAYER.
            encoder.setFragmentTexture(pbrFlatNormalDefault(), index: 1)
            encoder.setFragmentTexture(pbrRoughnessDefault(), index: 2)
            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 7)
            encoder.setFragmentTexture(pbrRoughnessDefault(), index: 3)
            encoder.setFragmentTexture(pbrMetallicDefault(), index: 4)
            encoder.setFragmentTexture(ensurePBREnvCube(), index: 5)
            encoder.setFragmentTexture(pbrEmissiveDefault(), index: 6)
            encoder.setFragmentSamplerState(ensurePBREnvSampler(), index: 1)
            var pbrNormalScaleFlare: Float = -1.0
            encoder.setFragmentBytes(&pbrNormalScaleFlare, length: 4, index: 3)
            var pbrRimParamsFlare = SIMD2<Float>(0.0, Q3_PBRRimFalloff())
            encoder.setFragmentBytes(&pbrRimParamsFlare, length: 8, index: 4)
            // q3_entity_fragment declares the dlight block at buffer(2).
            // It is suppressed for flares, but binding defensively keeps
            // capture/validation state consistent with other entity draws.
            Self.bindDlightBlock(snapshot: snapshot, encoder: encoder, device: device, index: 2, extra: currentBakedDlights())

            drawFlarePass(encoder: encoder,
                          sceneView: sceneView,
                          uniforms: &flareUniforms,
                          device: device)
            return true
        }

        /* Build and draw camera-facing additive billboards for each BSP flare.
         * Called inside an already-configured render pass: caller bound
         * pipeline, depth-stencil, sampler, flare texture, and dlight block.
         * We allocate a transient per-frame vertex buffer sized to the flare
         * count × 4 corners. Flare size is fixed at 16 world units — the Q3
         * behavior of world-space billboards that shrink with distance is
         * visually acceptable for phase-one. */
        private func drawFlarePass(encoder: MTLRenderCommandEncoder,
                                   sceneView: Q3MetalSceneView,
                                   uniforms: inout EntityUniforms,
                                   device: MTLDevice?) {
            guard let device,
                  let flaresPointer = Q3MetalRenderer_GetFlares() else { return }
            let flareCount = Int(Q3MetalRenderer_GetFlareCount())
            guard flareCount > 0 else { return }

            // Q3 axis convention: axis0=forward, axis1=left, axis2=up.
            // Billboard plane spans (-axis1, axis2) — rotating left into
            // "right" flips axis1 so +X on the quad is visually rightward.
            let axis1 = SIMD3<Float>(sceneView.viewAxis.3, sceneView.viewAxis.4, sceneView.viewAxis.5)
            let axis2 = SIMD3<Float>(sceneView.viewAxis.6, sceneView.viewAxis.7, sceneView.viewAxis.8)
            let right = -axis1
            let up = axis2
            let halfSize: Float = 16.0

            let corners: [(SIMD2<Float>, SIMD2<Float>)] = [
                (SIMD2(-1, -1), SIMD2(0, 1)),
                (SIMD2( 1, -1), SIMD2(1, 1)),
                (SIMD2( 1,  1), SIMD2(1, 0)),
                (SIMD2(-1,  1), SIMD2(0, 0)),
            ]

            // q3_entity_vertex reads EntityVertexIn, the aligned GPU layout.
            // Uploading the packed C bridge type here makes vertex indexing
            // step past this buffer and interpret adjacent allocations as color.
            var vertices = [GPUEntityVertex]()
            vertices.reserveCapacity(flareCount * 4)
            var indices = [UInt32]()
            indices.reserveCapacity(flareCount * 6)

            let flares = UnsafeBufferPointer(start: flaresPointer, count: flareCount)
            for (i, flare) in flares.enumerated() {
                let origin = SIMD3<Float>(flare.origin.0, flare.origin.1, flare.origin.2)
                let color = SIMD3<Float>(flare.color.0, flare.color.1, flare.color.2)
                let base = UInt32(i * 4)
                for (corner, uv) in corners {
                    let p = origin + right * (corner.x * halfSize) + up * (corner.y * halfSize)
                    let vert = GPUEntityVertex(
                        position: p,
                        texCoord: uv,
                        color: SIMD4(color.x, color.y, color.z, 1.0),
                        normal: SIMD3(0, 0, 0)
                    )
                    vertices.append(vert)
                }
                indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
            }

            let vertStride = MemoryLayout<GPUEntityVertex>.stride
            guard let vertexBuffer = device.makeBuffer(
                bytes: vertices,
                length: vertices.count * vertStride,
                options: .storageModeShared
            ),
            let indexBuffer = device.makeBuffer(
                bytes: indices,
                length: indices.count * MemoryLayout<UInt32>.stride,
                options: .storageModeShared
            ) else { return }

            vertexBuffer.label = "Q3.vb.flares"
            indexBuffer.label = "Q3.ib.flares"
            encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<EntityUniforms>.stride, index: 1)
            encoder.drawIndexedPrimitives(
                type: .triangle,
                indexCount: indices.count,
                indexType: .uint32,
                indexBuffer: indexBuffer,
                indexBufferOffset: 0
            )
        }

        func makeWorldViewProjection(_ sceneView: Q3MetalSceneView) -> simd_float4x4 {
            let origin = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
            let axis0 = SIMD3<Float>(sceneView.viewAxis.0, sceneView.viewAxis.1, sceneView.viewAxis.2)
            let axis1 = SIMD3<Float>(sceneView.viewAxis.3, sceneView.viewAxis.4, sceneView.viewAxis.5)
            let axis2 = SIMD3<Float>(sceneView.viewAxis.6, sceneView.viewAxis.7, sceneView.viewAxis.8)
            return makeWorldViewProjection(origin: origin,
                                           axis0: axis0,
                                           axis1: axis1,
                                           axis2: axis2,
                                           fovX: sceneView.fovX,
                                           fovY: sceneView.fovY)
        }

        func makeWorldViewProjection(origin: SIMD3<Float>,
                                             axis0: SIMD3<Float>,
                                             axis1: SIMD3<Float>,
                                             axis2: SIMD3<Float>,
                                             fovX: Float,
                                             fovY: Float,
                                             clipPlane: SIMD4<Float>? = nil) -> simd_float4x4 {
            let viewer = simd_float4x4(columns: (
                SIMD4<Float>(axis0.x, axis1.x, axis2.x, 0),
                SIMD4<Float>(axis0.y, axis1.y, axis2.y, 0),
                SIMD4<Float>(axis0.z, axis1.z, axis2.z, 0),
                SIMD4<Float>(-simd_dot(origin, axis0), -simd_dot(origin, axis1), -simd_dot(origin, axis2), 1)
            ))

            let flip = simd_float4x4(columns: (
                SIMD4<Float>(0, 0, -1, 0),
                SIMD4<Float>(-1, 0, 0, 0),
                SIMD4<Float>(0, 1, 0, 0),
                SIMD4<Float>(0, 0, 0, 1)
            ))

            let zNear: Float = 4.0
            let zFar: Float = 8192.0
            let xScale = 1.0 / tan(fovX * .pi / 360.0)
            let yScale = 1.0 / tan(fovY * .pi / 360.0)
            let depth = zFar - zNear
            var quakeProjection = simd_float4x4(columns: (
                SIMD4<Float>(xScale, 0, 0, 0),
                SIMD4<Float>(0, yScale, 0, 0),
                SIMD4<Float>(0, 0, -(zFar + zNear) / depth, -1),
                SIMD4<Float>(0, 0, -(2 * zFar * zNear) / depth, 0)
            ))

            if let clipPlane {
                // Match renderervk/tr_main.c R_SetupProjectionZ's OpenGL branch,
                // then perform the existing OpenGL-to-Metal depth conversion.
                // Clipping in the projection also covers portal-view entities.
                let n = SIMD3<Float>(clipPlane.x, clipPlane.y, clipPlane.z)
                let plane = SIMD4<Float>(-simd_dot(axis1, n), simd_dot(axis2, n),
                                         -simd_dot(axis0, n), simd_dot(n, origin) - clipPlane.w)
                let q = SIMD4<Float>((plane.x < 0 ? -1 : 1) / xScale,
                                     (plane.y < 0 ? -1 : 1) / yScale,
                                     -1,
                                     (1 + quakeProjection.columns.2.z) / quakeProjection.columns.3.z)
                let denominator = simd_dot(plane, q)
                if denominator.isFinite && abs(denominator) > 1e-6 {
                    let c = plane * (2 / denominator)
                    quakeProjection.columns.0.z = c.x
                    quakeProjection.columns.1.z = c.y
                    quakeProjection.columns.2.z = c.z + 1
                    quakeProjection.columns.3.z = c.w
                }
            }

            // Quake's legacy projection targets OpenGL clip space. Metal keeps the
            // same XY clip rules but uses a 0...1 depth range instead of -1...1.
            let openGLToMetalClip = simd_float4x4(columns: (
                SIMD4<Float>(1, 0, 0, 0),
                SIMD4<Float>(0, 1, 0, 0),
                SIMD4<Float>(0, 0, 0.5, 0),
                SIMD4<Float>(0, 0, 0.5, 1)
            ))

            return openGLToMetalClip * quakeProjection * flip * viewer
        }

        private func formatVector(_ vector: SIMD3<Float>) -> String {
            String(format: "(%.3f, %.3f, %.3f)", vector.x, vector.y, vector.z)
        }

        private func formatMatrix(_ matrix: simd_float4x4) -> String {
            let c0 = matrix.columns.0
            let c1 = matrix.columns.1
            let c2 = matrix.columns.2
            let c3 = matrix.columns.3
            return String(
                format: "[[%.3f, %.3f, %.3f, %.3f], [%.3f, %.3f, %.3f, %.3f], [%.3f, %.3f, %.3f, %.3f], [%.3f, %.3f, %.3f, %.3f]]",
                c0.x, c0.y, c0.z, c0.w,
                c1.x, c1.y, c1.z, c1.w,
                c2.x, c2.y, c2.z, c2.w,
                c3.x, c3.y, c3.z, c3.w
            )
        }
    }
}

@MainActor
final class GameControllerBridge {
    static let shared = GameControllerBridge()

    private struct State {
        var leftX: Float = 0
        var leftY: Float = 0
        var rightX: Float = 0
        var rightY: Float = 0
        var firePressed: Int32 = 0
        var jumpPressed: Int32 = 0
        var crouchPressed: Int32 = 0
        var buttonMask: UInt32 = 0
    }

    /* Mirror of code/ios/ios_local.h Q3_PAD_* bits. */
    private struct PadBit {
        static let a:              UInt32 = 1 << 0
        static let b:              UInt32 = 1 << 1
        static let x:              UInt32 = 1 << 2
        static let y:              UInt32 = 1 << 3
        static let leftShoulder:   UInt32 = 1 << 4
        static let rightShoulder:  UInt32 = 1 << 5
        static let leftTrigger:    UInt32 = 1 << 6
        static let rightTrigger:   UInt32 = 1 << 7
        static let dpadUp:         UInt32 = 1 << 8
        static let dpadDown:       UInt32 = 1 << 9
        static let dpadLeft:       UInt32 = 1 << 10
        static let dpadRight:      UInt32 = 1 << 11
        static let menu:           UInt32 = 1 << 12
        static let options:        UInt32 = 1 << 13
        static let leftThumb:      UInt32 = 1 << 14
        static let rightThumb:     UInt32 = 1 << 15
    }

    private var started = false
    private var activeController: GCController?
    private var activeMouse: GCMouse?
    private var state = State()
    private var lastLoggedState: State?

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        print("[GCController] start")

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidConnect(_:)),
            name: .GCControllerDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidDisconnect(_:)),
            name: .GCControllerDidDisconnect,
            object: nil
        )
        if #available(iOS 14.0, *) {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(mouseDidConnect(_:)),
                name: .GCMouseDidConnect,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(mouseDidDisconnect(_:)),
                name: .GCMouseDidDisconnect,
                object: nil
            )
        }

        print("[GCController] existing controllers: \(GCController.controllers().count)")
        for controller in GCController.controllers() {
            print("[GCController] existing \(describe(controller))")
        }

        GCController.startWirelessControllerDiscovery { [weak self] in
            print("[GCController] wireless discovery completed")
            Task { @MainActor in
                self?.pickActiveController()
            }
        }
        pickActiveController()
        if #available(iOS 14.0, *) {
            pickActiveMouse()
        }
    }

    @objc private func controllerDidConnect(_ notification: Notification) {
        if let controller = notification.object as? GCController {
            print("[GCController] connected \(describe(controller))")
        } else {
            print("[GCController] connected unknown controller")
        }
        pickActiveController(preferred: notification.object as? GCController)
    }

    @objc private func controllerDidDisconnect(_ notification: Notification) {
        let disconnected = notification.object as? GCController
        if activeController === disconnected {
            activeController = nil
            state = State()
            lastLoggedState = nil
            pushState()
        }
        if let disconnected {
            print("[GCController] disconnected \(describe(disconnected))")
        } else {
            print("[GCController] disconnected unknown controller")
        }
        pickActiveController()
    }

    private func pickActiveController(preferred: GCController? = nil) {
        let nextController = [preferred, activeController]
            .compactMap { $0 }
            .first { $0.extendedGamepad != nil }
            ?? GCController.controllers().first { $0.extendedGamepad != nil }

        guard activeController !== nextController else {
            return
        }

        activeController?.extendedGamepad?.valueChangedHandler = nil
        activeController = nextController
        state = State()
        lastLoggedState = nil
        pushState()

        guard let controller = nextController, let gamepad = controller.extendedGamepad else {
            print("[GCController] no extended gamepad controller selected")
            return
        }

        controller.playerIndex = .index1
        controller.handlerQueue = .main
        gamepad.valueChangedHandler = { [weak self] gamepad, element in
            self?.ingest(gamepad: gamepad, source: element)
        }
        ingest(gamepad: gamepad, source: nil)
        print("[GCController] using \(describe(controller))")
    }

    @available(iOS 14.0, *)
    @objc private func mouseDidConnect(_ notification: Notification) {
        if let mouse = notification.object as? GCMouse {
            print("[GCMouse] connected \(mouse.vendorName ?? "unknown")")
            pickActiveMouse(preferred: mouse)
        } else {
            print("[GCMouse] connected unknown mouse")
            pickActiveMouse()
        }
    }

    @available(iOS 14.0, *)
    @objc private func mouseDidDisconnect(_ notification: Notification) {
        let mouse = notification.object as? GCMouse
        if activeMouse === mouse {
            activeMouse?.mouseInput?.mouseMovedHandler = nil
            activeMouse?.mouseInput?.leftButton.pressedChangedHandler = nil
            activeMouse?.mouseInput?.rightButton?.pressedChangedHandler = nil
            activeMouse?.mouseInput?.middleButton?.pressedChangedHandler = nil
            activeMouse = nil
        }
        if let mouse {
            print("[GCMouse] disconnected \(mouse.vendorName ?? "unknown")")
        }
        pickActiveMouse()
    }

    @available(iOS 14.0, *)
    private func pickActiveMouse(preferred: GCMouse? = nil) {
        let nextMouse = preferred ?? activeMouse ?? GCMouse.mice().first
        guard activeMouse !== nextMouse else { return }

        activeMouse?.mouseInput?.mouseMovedHandler = nil
        activeMouse?.mouseInput?.leftButton.pressedChangedHandler = nil
        activeMouse?.mouseInput?.rightButton?.pressedChangedHandler = nil
        activeMouse?.mouseInput?.middleButton?.pressedChangedHandler = nil
        activeMouse = nextMouse

        guard let mouse = nextMouse, let input = mouse.mouseInput else {
            print("[GCMouse] no mouse/trackpad selected")
            return
        }

        input.mouseMovedHandler = { _, deltaX, deltaY in
            let scale: Float = 1.35
            let dx = Int32((deltaX * scale).rounded())
            let dy = Int32((-deltaY * scale).rounded())
            if dx != 0 || dy != 0 {
                Q3Sys_MouseMove(dx, dy)
            }
        }
        input.leftButton.pressedChangedHandler = { _, _, pressed in
            Q3Sys_KeyEvent(178, pressed ? 1 : 0) // K_MOUSE1
        }
        input.rightButton?.pressedChangedHandler = { _, _, pressed in
            Q3Sys_KeyEvent(179, pressed ? 1 : 0) // K_MOUSE2
        }
        input.middleButton?.pressedChangedHandler = { _, _, pressed in
            Q3Sys_KeyEvent(180, pressed ? 1 : 0) // K_MOUSE3
        }
        print("[GCMouse] using \(mouse.vendorName ?? "unknown")")
    }

    private func ingest(gamepad: GCExtendedGamepad, source: GCControllerElement?) {
        state.leftX = gamepad.leftThumbstick.xAxis.value
        state.leftY = gamepad.leftThumbstick.yAxis.value
        state.rightX = gamepad.rightThumbstick.xAxis.value
        state.rightY = gamepad.rightThumbstick.yAxis.value
        state.firePressed = gamepad.rightTrigger.isPressed ? 1 : 0
        state.jumpPressed = gamepad.buttonA.isPressed ? 1 : 0
        state.crouchPressed = gamepad.buttonB.isPressed ? 1 : 0

        var mask: UInt32 = 0
        if gamepad.buttonA.isPressed             { mask |= PadBit.a }
        if gamepad.buttonB.isPressed             { mask |= PadBit.b }
        if gamepad.buttonX.isPressed             { mask |= PadBit.x }
        if gamepad.buttonY.isPressed             { mask |= PadBit.y }
        if gamepad.leftShoulder.isPressed        { mask |= PadBit.leftShoulder }
        if gamepad.rightShoulder.isPressed       { mask |= PadBit.rightShoulder }
        if gamepad.leftTrigger.isPressed         { mask |= PadBit.leftTrigger }
        if gamepad.rightTrigger.isPressed        { mask |= PadBit.rightTrigger }
        if gamepad.dpad.up.isPressed             { mask |= PadBit.dpadUp }
        if gamepad.dpad.down.isPressed           { mask |= PadBit.dpadDown }
        if gamepad.dpad.left.isPressed           { mask |= PadBit.dpadLeft }
        if gamepad.dpad.right.isPressed          { mask |= PadBit.dpadRight }
        if gamepad.buttonMenu.isPressed          { mask |= PadBit.menu }
        if gamepad.buttonOptions?.isPressed == true { mask |= PadBit.options }
        if gamepad.leftThumbstickButton?.isPressed == true  { mask |= PadBit.leftThumb }
        if gamepad.rightThumbstickButton?.isPressed == true { mask |= PadBit.rightThumb }
        state.buttonMask = mask

        logStateChange(source: source)
        pushState()
    }

    private func pushState() {
        // Feed the engine continuously from the latest controller sample.
        Q3Gamepad_SetState(
            state.leftX,
            state.leftY,
            state.rightX,
            state.rightY,
            state.firePressed,
            state.jumpPressed,
            state.crouchPressed
        )
        Q3Gamepad_SetButtons(state.buttonMask)
    }

    private func logStateChange(source: GCControllerElement?) {
        let shouldLog: Bool
        if let lastLoggedState {
            shouldLog =
                abs(state.leftX - lastLoggedState.leftX) >= 0.05 ||
                abs(state.leftY - lastLoggedState.leftY) >= 0.05 ||
                abs(state.rightX - lastLoggedState.rightX) >= 0.05 ||
                abs(state.rightY - lastLoggedState.rightY) >= 0.05 ||
                state.firePressed != lastLoggedState.firePressed ||
                state.jumpPressed != lastLoggedState.jumpPressed ||
                state.crouchPressed != lastLoggedState.crouchPressed ||
                state.buttonMask != lastLoggedState.buttonMask
        } else {
            shouldLog = true
        }

        guard shouldLog else { return }
        lastLoggedState = state

        let sourceName = source.map { String(describing: type(of: $0)) } ?? "initial"
        let maskHex = String(format: "0x%04X", state.buttonMask)
        var btns: [String] = []
        if state.buttonMask & PadBit.a != 0             { btns.append("A") }
        if state.buttonMask & PadBit.b != 0             { btns.append("B") }
        if state.buttonMask & PadBit.x != 0             { btns.append("X") }
        if state.buttonMask & PadBit.y != 0             { btns.append("Y") }
        if state.buttonMask & PadBit.leftShoulder != 0  { btns.append("LB") }
        if state.buttonMask & PadBit.rightShoulder != 0 { btns.append("RB") }
        if state.buttonMask & PadBit.leftTrigger != 0   { btns.append("LT") }
        if state.buttonMask & PadBit.rightTrigger != 0  { btns.append("RT") }
        if state.buttonMask & PadBit.dpadUp != 0        { btns.append("dU") }
        if state.buttonMask & PadBit.dpadDown != 0      { btns.append("dD") }
        if state.buttonMask & PadBit.dpadLeft != 0      { btns.append("dL") }
        if state.buttonMask & PadBit.dpadRight != 0     { btns.append("dR") }
        if state.buttonMask & PadBit.menu != 0          { btns.append("MENU") }
        if state.buttonMask & PadBit.options != 0       { btns.append("OPT") }
        if state.buttonMask & PadBit.leftThumb != 0     { btns.append("L3") }
        if state.buttonMask & PadBit.rightThumb != 0    { btns.append("R3") }
        let btnStr = btns.isEmpty ? "-" : btns.joined(separator: "+")
        print(
            String(
                format: "[GCController] input %@ left=(%.2f, %.2f) right=(%.2f, %.2f) fire=%d jump=%d crouch=%d buttons=%@ mask=%@",
                sourceName,
                state.leftX,
                state.leftY,
                state.rightX,
                state.rightY,
                state.firePressed,
                state.jumpPressed,
                state.crouchPressed,
                btnStr,
                maskHex
            )
        )
    }

    private func describe(_ controller: GCController) -> String {
        let name = controller.vendorName ?? "Unknown"
        let profile = controller.extendedGamepad != nil ? "extended" : "non-extended"
        return "\(name) profile=\(profile)"
    }
}

/// MTKView subclass that adds hardware-keyboard + trackpad input on
/// iPad's Magic Keyboard (and any BT keyboard/mouse on iPhone). Bridges
/// to Q3 via Q3Sys_KeyEvent / Q3Sys_MouseMove (declared in the bridging
/// header).
///
/// - Keyboard: `pressesBegan/Ended` → maps `UIKey.keyCode` to Q3 keycodes
///   (defined in code/client/keycodes.h: ASCII for letters/digits, K_*
///   constants for arrows/modifiers/F-keys).
/// - Trackpad: `UIPanGestureRecognizer` with `.allowedScrollTypesMask =
///   .all` captures both two-finger trackpad pan AND mouse drag deltas.
///   Translation is fed as raw mouse delta (drag-to-look).
/// - Trackpad click: `UITapGestureRecognizer` with `allowedTouchTypes =
///   [.indirectPointer]` fires K_MOUSE1 (a standard click — bound by
///   default.cfg to `+attack`). Direct touch is excluded so on-screen
///   touches (HUD/joystick zones) don't double-fire.
///
/// Coexists cleanly with `GameControllerBridge`: both push events into
/// the same Q3 event queue (Sys_QueEvent), and Q3's bind system dispatches
/// based on the keycode regardless of source device. Whichever input
/// the user prefers (controller, keyboard, trackpad) just works.
final class Q3InputView: MTKView {
    override var canBecomeFirstResponder: Bool { true }

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        setupInput()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        setupInput()
    }

    private func setupInput() {
        isUserInteractionEnabled = true

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        if #available(iOS 13.4, *) {
            pan.allowedScrollTypesMask = .all
        }
        addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        if #available(iOS 13.4, *) {
            tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        }
        addGestureRecognizer(tap)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        _ = becomeFirstResponder()
        super.touchesBegan(touches, with: event)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Become first responder once SwiftUI has finished mounting.
        // Direct call during view installation is sometimes ignored
        // mid-layout; deferring one runloop tick is reliable.
        if window != nil {
            DispatchQueue.main.async { [weak self] in
                _ = self?.becomeFirstResponder()
            }
        }
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            let t = g.translation(in: self)
            let dx = Int32(t.x.rounded())
            let dy = Int32(t.y.rounded())
            if dx != 0 || dy != 0 {
                Q3Sys_MouseMove(dx, dy)
                // Reset translation so each call is a fresh delta
                // rather than cumulative.
                g.setTranslation(.zero, in: self)
            }
        default:
            break
        }
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .recognized else { return }
        // K_MOUSE1 = 178 (code/client/keycodes.h). Q3 binds run on
        // key-down; pulse down→up so the bind fires once per click.
        Q3Sys_KeyEvent(178, 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            Q3Sys_KeyEvent(178, 0)
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if key.keyCode == .keyboardGraveAccentAndTilde {
                // Desktop Q3 uses pseudo-key K_CONSOLE, not ASCII '`'.
                Q3Sys_KeyEvent(275, 1) // K_CONSOLE
                handled = true
                continue
            }
            if key.keyCode == .keyboardDeleteOrBackspace {
                /*
                 * Q3's edit fields handle backspace through SE_CHAR ctrl-H
                 * (0x08), not through the K_BACKSPACE key event. CL_CharEvent
                 * explicitly drops 0x7f and Field_KeyDownEvent only handles
                 * K_DEL as forward-delete. Magic Keyboard's Delete key was
                 * therefore reaching Q3 as a key press but never deleting text
                 * in the console. Emit ctrl-H on key-down, while still sending
                 * K_BACKSPACE below for bind compatibility.
                 */
                Q3Sys_CharEvent(8)
            }
            if let q3 = Q3InputView.q3Keycode(for: key) {
                Q3Sys_KeyEvent(q3, 1)
                handled = true
            }
            // Fire SE_CHAR for printable characters so console / cvar
            // value / player-name fields receive actual text. Use
            // `characters` (NOT charactersIgnoringModifiers) so shift
            // produces capitals and shifted symbols ("A", "!", "@", …).
            //
            // CRITICAL: only single-character keys produce text. Arrow keys,
            // F-keys, etc. report a MULTI-CHARACTER marker string in
            // `key.characters` (e.g. up-arrow = "UIInputUpArrow") whose letters
            // all pass the printable bounds check — so without the count==1
            // guard, pressing Up typed "UIInputUpArrow" into the console and
            // swallowed K_UPARROW history recall (forcing manual delete spam).
            // Single-char guard lets real text through while the navigation key
            // event above (e.g. K_UPARROW=132) drives console history.
            if key.characters.count == 1 {
                for ch in key.characters.unicodeScalars {
                    let v = ch.value
                    if v >= 32 && v < 127 {
                        Q3Sys_CharEvent(Int32(v))
                    }
                }
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, key.keyCode == .keyboardGraveAccentAndTilde {
                Q3Sys_KeyEvent(275, 0) // K_CONSOLE
                handled = true
            } else if let key = press.key, let q3 = Q3InputView.q3Keycode(for: key) {
                Q3Sys_KeyEvent(q3, 0)
                handled = true
            }
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }

    /// Map iOS `UIKey` to a Q3 keycode. Values mirror
    /// `code/client/keycodes.h`:
    /// - ASCII for letters/digits/punctuation (Q3's K_A..K_Z = 'a'..'z')
    /// - 9 K_TAB, 13 K_ENTER, 27 K_ESCAPE, 32 K_SPACE
    /// - 127 K_BACKSPACE
    /// - 132–135 arrow keys, 136 K_ALT, 137 K_CTRL, 138 K_SHIFT
    /// - 145–156 K_F1..K_F12
    static func q3Keycode(for key: UIKey) -> Int32? {
        switch key.keyCode {
        case .keyboardEscape: return 27
        case .keyboardReturnOrEnter, .keypadEnter: return 13
        case .keyboardSpacebar: return 32
        case .keyboardTab: return 9
        case .keyboardDeleteOrBackspace: return 127
        // iPad Magic Keyboard's only "delete" key is keyboardDeleteOrBackspace
        // above. Some external keyboards / Fn-Delete combos report
        // keyboardDeleteForward — Q3's Field_KeyDownEvent handles that as
        // K_DEL (forward delete), not K_BACKSPACE.
        case .keyboardDeleteForward: return 140
        case .keyboardLeftArrow: return 134
        case .keyboardRightArrow: return 135
        case .keyboardUpArrow: return 132
        case .keyboardDownArrow: return 133
        case .keyboardLeftShift, .keyboardRightShift: return 138
        case .keyboardLeftControl, .keyboardRightControl: return 137
        case .keyboardLeftAlt, .keyboardRightAlt: return 136
        case .keyboardF1: return 145
        case .keyboardF2: return 146
        case .keyboardF3: return 147
        case .keyboardF4: return 148
        case .keyboardF5: return 149
        case .keyboardF6: return 150
        case .keyboardF7: return 151
        case .keyboardF8: return 152
        case .keyboardF9: return 153
        case .keyboardF10: return 154
        case .keyboardF11: return 155
        case .keyboardF12: return 156
        case .keyboardGraveAccentAndTilde: return 96
        default:
            // Fallback: trust the produced character. Some keyboard
            // layouts route DEL/BS through a keyCode that doesn't
            // match `.keyboardDeleteOrBackspace` — catch the actual
            // 0x7F (DEL) or 0x08 (BS) character and route both to
            // K_BACKSPACE.
            if let ch = key.charactersIgnoringModifiers.first,
               let asc = ch.asciiValue {
                if asc == 0x7F || asc == 0x08 { return 127 }
                if asc >= 32 && asc < 127 {
                    // Printable ASCII — Q3 uses lowercase for letter keys.
                    if let lower = String(ch).lowercased().first?.asciiValue {
                        return Int32(lower)
                    }
                    return Int32(asc)
                }
            }
            return nil
        }
    }
}
