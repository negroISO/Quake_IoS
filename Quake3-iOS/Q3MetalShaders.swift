import Foundation

/// Text MSL resources for the three main shader libraries.
///
/// The sources stay plain text MSL loaded from the app bundle rather
/// than a compiled .air bundle: each library needs its own compile options
/// (the RT library uses an MSL languageVersion + math mode from env, the
/// postprocess library compiles plain), and makeLibrary(source:) is the
/// only API that takes both a string and an options struct.
///
/// The bundle resources carry a .msl extension, not .metal: the build
/// system consumes .metal files in a resources phase with the metal
/// compiler (CompileMetal + LinkMetalLibraries merge them into one
/// .metallib, which fails on helpers shared between the three libraries)
/// and never copies the source text to the bundle. .msl copies through
/// as-is, which is exactly what the runtime text loader needs.
///
/// Extraction from the MetalView.swift inline literals: 2026-11-10.
/// File contents are byte-identical to the former string-literal bodies
/// (Swift multi-line literals dedent by the closing delimiter's indent,
/// which is exactly the column the .msl files start at).
enum Q3MetalShaders {
    /// World + UI library (formerly the `shaderSource` literal).
    static let core: String = load("Q3Core")
    /// Final postprocess / spatial-upscale library.
    static let postProcess: String = load("Q3PostProcess")
    /// Ray-tracing overlay library (compiled with per-launch options).
    static let rayTracing: String = load("Q3RayTracing")

    private static func load(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "msl"),
              let src = try? String(contentsOf: url, encoding: .utf8) else {
            // A missing resource is a packaging bug; fail loud once so the
            // boot log says why every pipeline below returned nil.
            NSLog("[Q3-SHADER] MISSING resource %@.msl — check the Resources build phase", name)
            return ""
        }
        return src
    }
}
