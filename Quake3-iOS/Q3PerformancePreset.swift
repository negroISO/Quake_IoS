import SwiftUI
import Foundation
import Darwin

/// Performance Lab v2 gaming-profile receiver for Quake 3 RT.
///
/// The local companion app (Performance Lab) sends exactly
/// `q3rt://profile?v=2&preset=<balanced|performance|quality>&awake=<0|1>`.
/// Same contract as the nxnative games, with a unique title-based scheme:
/// unknown or duplicate parameters, credentials, ports, nonempty paths and
/// fragments are all rejected before anything is stored. Links never accept
/// environment-variable names, executable arguments or filesystem paths.
///
/// Only controls the runtime actually implements are exposed:
/// - RT world/graphics pairing (r_rt_mix, r_rt_trace_scale, r_rt_hdr,
///   r_rt_taa, r_rt_gi_bounces, r_rt_denoise) queued after Quake3_Init.
/// - Presentation pacing (CADisplayLink range): balanced 60 Hz,
///   performance up to 120 Hz, quality 60 Hz. Game logic keeps its own
///   frame-rate limits; a 120 Hz request enables finer presentation
///   opportunities, it does not unlock the game to 120 FPS.
/// - Screen-awake preference, applied when Play starts.
///
/// A running game only saves a new profile for its next launch and shows a
/// confirmation; mutating startup-only renderer state mid-session is
/// unsafe. The launch menu re-applies the saved preset each time it is
/// created, and on-screen RT pickers win for the current Play.
enum Q3GamingPreset: String, CaseIterable {
    case balanced
    case performance
    case quality

    var title: String {
        switch self {
        case .balanced: return "Balanced gaming"
        case .performance: return "Performance gaming"
        case .quality: return "Quality gaming"
        }
    }

    var detail: String {
        switch self {
        case .balanced: return "Blended RT at 1/2 trace resolution with TAA, 60 Hz presentation."
        case .performance: return "Blended RT at 1/3 trace resolution, no TAA/denoise, up to 120 Hz presentation."
        case .quality: return "Pure RT at full trace resolution, HDR, TAA and two GI bounces, 60 Hz presentation."
        }
    }

    /// Cvar line queued after Quake3_Init, before the launch command.
    /// Startup-only renderer state; the on-screen RT pickers run after this
    /// and win for the current Play when the user changed them.
    var cvarLine: String {
        switch self {
        case .balanced:
            return "set r_rt_mix 0.5;set r_rt_trace_scale 0.5;set r_rt_hdr 0;set r_rt_taa 1;set r_rt_gi_bounces 1;set r_rt_denoise 0;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 2"
        case .performance:
            return "set r_rt_mix 0.5;set r_rt_trace_scale 0.25;set r_rt_hdr 0;set r_rt_taa 0;set r_rt_ema_alpha 0.5;set r_rt_gi_bounces 1;set r_rt_denoise 0;set r_rt_shadow_budget 0;set r_rt_bloom 0;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 2"
        case .quality:
            return "set r_rt_mix 1;set r_rt_trace_scale 1;set r_rt_hdr 1;set r_rt_taa 1;set r_rt_gi_bounces 2;set r_rt_denoise 1;set r_rt_emissive_nee 1;set r_rt_emissive_nee_samples 3"
        }
    }

    /// Requested presentation rate for the CADisplayLink range. Separate
    /// from game-logic FPS, which keeps its own limits.
    var presentationFPS: Int {
        self == .performance ? 120 : 60
    }

    static let urlScheme = "q3rt"

    /// Strict v2 parse. Mirrors the nxnative receivers: exactly the three
    /// query parameters v/preset/awake, correct scheme and host, no user,
    /// password, port, path or fragment, no duplicates.
    static func parse(_ url: URL) -> (preset: Q3GamingPreset, keepAwake: Bool)? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == urlScheme,
              parts.host == "profile",
              parts.path.isEmpty,
              parts.user == nil,
              parts.password == nil,
              parts.port == nil,
              parts.fragment == nil,
              let items = parts.queryItems,
              items.count == 3,
              Set(items.map(\.name)).count == 3,
              Set(items.map(\.name)) == Set(["v", "preset", "awake"]) else {
            return nil
        }
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        guard values["v"] == "2",
              let preset = Q3GamingPreset(rawValue: values["preset"] ?? ""),
              ["0", "1"].contains(values["awake"] ?? "") else {
            return nil
        }
        return (preset, values["awake"] == "1")
    }
}

/// Target-owned persistence of the received profile. The preset is
/// startup-only: it is applied at the next Play, never mid-session.
struct Q3PerformancePreset: Equatable {
    var preset: Q3GamingPreset
    var keepAwake = true

    private static let presetKey = "q3.gamingPreset"
    private static let awakeKey = "q3.gamingAwake"

    static var current: Q3PerformancePreset? {
        guard let raw = UserDefaults.standard.string(forKey: presetKey),
              let preset = Q3GamingPreset(rawValue: raw) else { return nil }
        return Q3PerformancePreset(preset: preset,
                                   keepAwake: UserDefaults.standard.object(forKey: awakeKey) as? Bool ?? true)
    }

    var presentationFPS: Int { preset.presentationFPS }

    func save() {
        UserDefaults.standard.set(preset.rawValue, forKey: Self.presetKey)
        UserDefaults.standard.set(keepAwake, forKey: Self.awakeKey)
        NSLog("[Q3-LAB] saved preset=%@ awake=%d (applies at next Play)", preset.rawValue, keepAwake ? 1 : 0)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: presetKey)
        UserDefaults.standard.removeObject(forKey: awakeKey)
        NSLog("[Q3-LAB] preset cleared")
    }

    /// The launch menu re-applies the saved preset each time it is created.
    static func reapplyForLauncher() {
        _ = current
    }
}

enum Q3MemoryReport {
    /// This process's available address-space headroom, in GB. iOS decides
    /// the actual limit; this is a report, not an allocation.
    /// -1 = unknown: on Mac Catalyst the process runs under macOS memory
    /// management with no iOS-style per-process address-space limit, and
    /// os_proc_available_memory() degenerates to 0 there, which would
    /// misreport as "0.0 GB".
    static func headroomGB() -> Double {
#if targetEnvironment(macCatalyst)
        return -1
#else
        Double(os_proc_available_memory()) / 1_073_741_824.0
#endif
    }

    /// Human-readable headroom for the UI caption and logs.
    static func headroomDescription() -> String {
        let gb = headroomGB()
        guard gb >= 0 else {
#if targetEnvironment(macCatalyst)
            return "n/a (no iOS-style per-process limit on Catalyst)"
#else
            return "n/a"
#endif
        }
        return String(format: "%.1f GB", gb)
    }

    /// Whether the running code signature actually carries the Increased
    /// Memory Limit entitlement. nil = could not be determined (e.g. the
    /// main executable could not be read or carries no embedded signature).
    ///
    /// The iOS SDK's Security.framework does not declare SecCode (macOS-
    /// only header), so SecCodeCopySelf is not available on-device. Instead
    /// scan only the main executable's embedded code signature
    /// (LC_CODE_SIGNATURE range): an app bundle's entitlements are
    /// serialized into its main executable's code signature, and this key
    /// appears there only when granted. The scan must not cover the whole
    /// file — this very key's string literal lives in __TEXT, so a
    /// full-file scan self-matches and always reports granted.
    static func increasedMemoryLimit() -> Bool? {
        let key = "com.apple.developer.kernel.increased-memory-limit"
        guard let path = Bundle.main.executablePath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let sigRange = Self.codeSignatureRange(in: data) else {
            return nil
        }
        return data.subdata(in: sigRange).range(of: Data(key.utf8)) != nil
    }

    /// Byte range of the embedded code signature (LC_CODE_SIGNATURE), or
    /// nil for unrecognized layouts or non-embedded signatures. Handles
    /// thin and fat Mach-O, 32/64-bit, either byte order.
    private static func codeSignatureRange(in data: Data) -> Range<Int>? {
        let b = [UInt8](data)
        guard b.count >= 8 else { return nil }
        func be32(_ i: Int) -> UInt32 {
            UInt32(b[i]) | UInt32(b[i+1]) << 8 | UInt32(b[i+2]) << 16 | UInt32(b[i+3]) << 24
        }
        func le32(_ i: Int) -> UInt32 {
            UInt32(b[i+3]) | UInt32(b[i+2]) << 8 | UInt32(b[i+1]) << 16 | UInt32(b[i]) << 24
        }

        // Locate the Mach-O slice (thin or fat container) and its header.
        var slice = 0
        var is64 = true
        var le = true
        switch (le32(0), be32(0)) {
        case (0xfeedfacf, _): is64 = true; le = true
        case (_, 0xfeedfacf): is64 = true; le = false
        case (0xfeedface, _): is64 = false; le = true
        case (_, 0xfeedface): is64 = false; le = false
        case (_, 0xcafebabe):
            let nfat = Int(be32(4))
            guard b.count >= 8 + nfat * 20 else { return nil }
            var chosen: (off: UInt32, cpu: UInt32)?
            for i in 0..<nfat {
                let e = 8 + i * 20
                let cpu = be32(e)
                if cpu == 0x0100000c {          // CPU_TYPE_ARM64
                    chosen = (be32(e + 8), cpu)
                    break
                }
                if chosen == nil { chosen = (be32(e + 8), cpu) }
            }
            guard let c = chosen, b.count > Int(c.off) + 8 else { return nil }
            slice = Int(c.off)
            switch (le32(slice), be32(slice)) {
            case (0xfeedfacf, _): is64 = true; le = true
            case (_, 0xfeedfacf): is64 = true; le = false
            case (0xfeedface, _): is64 = false; le = true
            case (_, 0xfeedface): is64 = false; le = false
            default: return nil
            }
        default:
            return nil
        }

        let h = slice
        let hdr = is64 ? 32 : 28
        guard b.count >= h + hdr + 8 else { return nil }
        let ncmds = Int(le ? le32(h + 16) : be32(h + 16))
        let sizeofcmds = Int(le ? le32(h + 20) : be32(h + 20))
        guard b.count >= h + hdr + sizeofcmds else { return nil }

        var off = h + hdr
        for _ in 0..<ncmds {
            guard off + 8 <= h + hdr + sizeofcmds else { return nil }
            let cmd = le ? le32(off) : be32(off)
            let cmdsize = Int(le ? le32(off + 4) : be32(off + 4))
            if cmd == 0x1d {  // LC_CODE_SIGNATURE: (dataoff, datasize)
                guard b.count >= off + 16, cmdsize >= 16 else { return nil }
                let dataoff = Int(le ? le32(off + 8) : be32(off + 8))
                let datasize = Int(le ? le32(off + 12) : be32(off + 12))
                guard h + dataoff + datasize <= b.count else { return nil }
                return h + dataoff ..< h + dataoff + datasize
            }
            guard cmdsize >= 8, off + cmdsize <= b.count else { return nil }
            off += cmdsize
        }
        return nil
    }
}
