// MetalView.RT.swift — the ray-tracing overlay subsystem, split out of
// MetalView.swift on 2026-11-10 (file-layout stage of the RT work).
//
// Contents: RT library compile (makeRTLibrary + AGXMetalG19P compiler
// probe ladder), the RT/blend/accum compute pipelines, the animated-
// material + primitive-material caches (world and entity), world/entity
// acceleration-structure builds, RT texture allocation, the MetalFX
// temporal-denoise scaler plumbing, and encodeRTOverlay itself (the
// per-frame RT pass).
//
// Zero-behavior change: every function here is byte-identical to its
// former body in MetalView.swift (dedented 4 spaces, wrapped in an
// extension of the same nested Coordinator type). Access modifiers were
// widened where the remaining MetalView.swift code or this file's
// cross-file references require it; Coordinator is a nested final class,
// so "internal" stays effectively Coordinator-scoped.
import Foundation
import Metal
import UIKit
#if canImport(MetalFX)
import MetalFX
#endif
import simd

extension MetalView.Coordinator {
    private func makeRTLibrary(device: MTLDevice) -> MTLLibrary? {
        // MSL: Quake3-iOS/Shaders/Q3RayTracing.msl (extracted from
        // the inline literal on 2026-11-10; compiled with the RT
        // languageVersion / mathMode options below).
        let src = Q3MetalShaders.rayTracing
        let opts = MTLCompileOptions()
        /* MSL version is env-selectable for compiler-bug triage. On iPhone 18
         * (AGXMetalG19P, iOS 27.2) the RT compute PSO build crashes
         * MTLCompilerService with XPC_ERROR_CONNECTION_INTERRUPTED while the
         * IDENTICAL source builds fine under macOS 27.0 (26A428) Catalyst, so
         * the old default (2.4, a 2021 version) on new silicon is a suspect.
         * Q3_RT_MSL_VERSION=2_4|3_0|3_1|3_2|4_0|4_1 ; default keeps 2.4. */
        let mslRequested = ProcessInfo.processInfo.environment["Q3_RT_MSL_VERSION"] ?? "2_4"
        let mslVersion: MTLLanguageVersion
        switch mslRequested {
        case "3_0": mslVersion = .version3_0
        case "3_1": mslVersion = .version3_1
        case "3_2": mslVersion = .version3_2
        case "4_0":
            if #available(iOS 27.0, macCatalyst 27.0, *) { mslVersion = .version4_0 }
            else { mslVersion = .version3_2 }
        case "4_1":
            if #available(iOS 27.0, macCatalyst 27.0, *) { mslVersion = .version4_1 }
            else { mslVersion = .version3_2 }
        default:    mslVersion = .version2_4
        }
        opts.languageVersion = mslVersion
        /* Triage knobs for the AGXMetalG19P rtKernel PSO crash.
         * Q3_RT_OPT=size   -> MTLLibraryOptimizationLevel.size
         * Q3_RT_MATH=safe  -> MTLMathMode.safe   (relaxed|fast also accepted) */
        let envRT = ProcessInfo.processInfo.environment
        if envRT["Q3_RT_OPT"] == "size" { opts.optimizationLevel = .size }
        if let mm = envRT["Q3_RT_MATH"] {
            switch mm {
            case "safe":    opts.mathMode = .safe
            case "relaxed": opts.mathMode = .relaxed
            case "fast":    opts.mathMode = .fast
            default: break
            }
        }
        if !rtMSLVersionLogged {
            rtMSLVersionLogged = true
            print("[RT] MSL languageVersion requested=\(mslRequested) applied=\(mslVersion.rawValue) opt=\(envRT["Q3_RT_OPT"] ?? "default") math=\(envRT["Q3_RT_MATH"] ?? "default")")
        }
        do { return try device.makeLibrary(source: src, options: opts) }
        catch { print("[RT] library compile failed: \(error)"); return nil }
    }


    /* ---- AGXMetalG19P compute-PSO crash triage (Q3_RT_PROBE=1) ----
     * Builds a ladder of compute pipelines in isolation, simplest first and the
     * known-suspect rtKernel LAST, so a compiler-service crash cannot contaminate
     * earlier results. Each probe uses its own tiny MTLLibrary and the plain
     * makeComputePipelineState(function:) entry point - no binary archive, no
     * thread cap - so only the shader content varies.
     * Purpose: produce a MINIMAL REPRODUCER for an Apple Feedback report and
     * tell traversal-codegen-is-broken apart from kernel-too-complex. */
    @MainActor
    private func runRTCompilerProbes(device: MTLDevice) {
        let common = """
        #include <metal_stdlib>
        #include <metal_raytracing>
        using namespace metal;
        using namespace raytracing;
        """
        let trivial = common + """
        kernel void probeTrivial(device uint *out [[buffer(0)]],
                                 uint tid [[thread_position_in_grid]]) {
            out[tid] = tid;
        }
        """
        let atomics = common + """
        kernel void probeAtomic(device atomic_uint *ctr [[buffer(0)]],
                                uint tid [[thread_position_in_grid]]) {
            atomic_fetch_add_explicit(ctr, 1u, memory_order_relaxed);
        }
        """
        let traversal = common + """
        kernel void probeTraversal(acceleration_structure<> accel [[buffer(0)]],
                                   device uint *out [[buffer(1)]],
                                   uint tid [[thread_position_in_grid]]) {
            ray r;
            r.origin = float3(0.0, 0.0, 0.0);
            r.direction = float3(0.0, 0.0, 1.0);
            r.min_distance = 0.0;
            r.max_distance = 1000.0;
            intersector<triangle_data> isect;
            intersection_result<triangle_data> res = isect.intersect(r, accel);
            out[tid] = (res.type == intersection_type::triangle) ? 1u : 0u;
        }
        """
        func probe(_ label: String, _ src: String, _ fnName: String) {
            let opts = MTLCompileOptions()
            opts.languageVersion = .version2_4
            let lib: MTLLibrary
            do { lib = try device.makeLibrary(source: src, options: opts) }
            catch { print("[RT-PROBE] \(label): LIBRARY FAILED \(error)"); return }
            guard let fn = lib.makeFunction(name: fnName) else {
                print("[RT-PROBE] \(label): makeFunction FAILED"); return
            }
            do {
                _ = try device.makeComputePipelineState(function: fn)
                print("[RT-PROBE] \(label): PSO OK")
            } catch {
                print("[RT-PROBE] \(label): PSO FAILED \(error)")
            }
        }
        func probeExisting(_ label: String, _ fnName: String) {
            guard let lib = makeRTLibrary(device: device) else {
                print("[RT-PROBE] \(label): RT LIBRARY FAILED"); return
            }
            guard let fn = lib.makeFunction(name: fnName) else {
                print("[RT-PROBE] \(label): makeFunction FAILED"); return
            }
            do {
                _ = try device.makeComputePipelineState(function: fn)
                print("[RT-PROBE] \(label): PSO OK")
            } catch {
                print("[RT-PROBE] \(label): PSO FAILED \(error)")
            }
        }
        print("[RT-PROBE] ===== begin (simplest first, rtKernel last) =====")
        probe("1-trivial-compute", trivial, "probeTrivial")
        probe("2-atomics", atomics, "probeAtomic")
        probe("3-minimal-traversal", traversal, "probeTraversal")
        probeExisting("4-blendRT", "blendRT")
        probeExisting("5-accumulateRT", "accumulateRT")
        probeExisting("6-rtKernel", "rtKernel")
        print("[RT-PROBE] ===== end =====")
    }

    @MainActor
    private func ensureRTPipeline(device: MTLDevice) -> MTLComputePipelineState? {
        if let rtPipelineState { return rtPipelineState }
        if !rtProbesRun, ProcessInfo.processInfo.environment["Q3_RT_PROBE"] == "1" {
            rtProbesRun = true
            runRTCompilerProbes(device: device)
        }
        if rtPipelineBuildFailed { return nil }
        guard device.supportsRaytracing else {
            if !rtLogPrintedOnce { print("[RT] skipped: device/simulator does not support Metal ray tracing"); rtLogPrintedOnce = true }
            rtPipelineBuildFailed = true
            return nil
        }
        guard let lib = makeRTLibrary(device: device), let fn = lib.makeFunction(name: "rtKernel") else {
            print("[RT] failed to create rtKernel")
            if !rtPipelineBuildFailed {
                rtPipelineBuildFailed = true
                print("[RT] disabling RT for this session after pipeline build failure")
            }
            return nil
        }
        do {
            let pso = try makeComputePipelineState(device: device, function: fn, maxThreads: Self.rtMaxThreadsPerThreadgroup); rtPipelineState = pso
            // Step 2a: build the argument encoder for the RTTexTable at buffer(8).
            rtTexArgEncoder = fn.makeArgumentEncoder(bufferIndex: 8)
            print("[RT] rtKernel pipeline ready (texArgEncoder len=\(rtTexArgEncoder?.encodedLength ?? 0))")
            flushPSOBinaryArchive()
            return pso
        }
        catch {
            print("[RT] pipeline state error: \(error)")
            if !rtPipelineBuildFailed {
                rtPipelineBuildFailed = true
                print("[RT] disabling RT for this session after pipeline build failure")
            }
            return nil
        }
    }

    @MainActor
    private func ensureRTBlendPipeline(device: MTLDevice) -> MTLComputePipelineState? {
        if let rtBlendPipelineState { return rtBlendPipelineState }
        if rtPipelineBuildFailed { return nil }
        guard let lib = makeRTLibrary(device: device), let fn = lib.makeFunction(name: "blendRT") else {
            print("[RT] failed to create blendRT")
            if !rtPipelineBuildFailed {
                rtPipelineBuildFailed = true
                print("[RT] disabling RT for this session after pipeline build failure")
            }
            return nil
        }
        do { let pso = try makeComputePipelineState(device: device, function: fn, maxThreads: Self.rtMaxThreadsPerThreadgroup); rtBlendPipelineState = pso; print("[RT] blendRT pipeline ready"); flushPSOBinaryArchive(); return pso }
        catch {
            print("[RT] blend pipeline state error: \(error)")
            if !rtPipelineBuildFailed {
                rtPipelineBuildFailed = true
                print("[RT] disabling RT for this session after pipeline build failure")
            }
            return nil
        }
    }


    @MainActor
    private func ensureRTAccumPipeline(device: MTLDevice) -> MTLComputePipelineState? {
        if let rtAccumPipelineState { return rtAccumPipelineState }
        if rtPipelineBuildFailed { return nil }
        guard let lib = makeRTLibrary(device: device), let fn = lib.makeFunction(name: "accumulateRT") else {
            print("[RT] failed to create accumulateRT")
            if !rtPipelineBuildFailed {
                rtPipelineBuildFailed = true
                print("[RT] disabling RT for this session after pipeline build failure")
            }
            return nil
        }
        do { let pso = try makeComputePipelineState(device: device, function: fn, maxThreads: Self.rtMaxThreadsPerThreadgroup); rtAccumPipelineState = pso; print("[RT] accumulateRT pipeline ready clamp=3x3-strict"); flushPSOBinaryArchive(); return pso }
        catch {
            print("[RT] accumulate pipeline state error: \(error)")
            if !rtPipelineBuildFailed {
                rtPipelineBuildFailed = true
                print("[RT] disabling RT for this session after pipeline build failure")
            }
            return nil
        }
    }

    private static let rtEmissiveCompressionExponent: Float = 0.45

    private static func mappedRTEmissiveIntensityBase(_ authored: Float, maxEV: Float) -> Float {
        let legacy = min(max(authored, 1.0), 16.0)
        guard authored > 16.0, maxEV > 0.0 else { return legacy }
        let compressed = 16.0 * pow(max(authored, 1.0) / 16.0, rtEmissiveCompressionExponent)
        let ceiling = 16.0 * pow(2.0, max(0.0, min(maxEV, 8.0)))
        return min(max(compressed, legacy), ceiling)
    }

    @MainActor
    func clearRTAnimatedMaterialCache() {
        rtAnimatedMaterialCache.removeAll(keepingCapacity: true)
        rtAnimatedMaterialLRU.removeAll(keepingCapacity: true)
        rtAnimatedMaterialCacheBytes = 0
        rtAnimatedMaterialCacheHits = 0
    }

    @MainActor
    private func cacheRTAnimatedMaterialState(signature: UInt64) {
        let byteLimit = 128 * 1024 * 1024
        guard rtAnimatedMaterialCacheEnabled, rtHasClassicAnimMapMaterials,
              signature != 0, let buffer = rtPrimitiveMaterialBuffer,
              rtAnimatedMaterialCache[signature] == nil else { return }
        var cachedBuffer: MTLBuffer? = buffer
        var records = Data()
        var runs: [Int] = []
        if rtCompactMaterialCacheEnabled && buffer.length > byteLimit / 8 {
            let stride = MemoryLayout<RTPrimitiveMaterial>.stride
            let count = buffer.length / stride
            let bytes = buffer.contents()
            var first = 0
            while first < count {
                var end = first + 1
                while end < count && memcmp(bytes.advanced(by: first * stride), bytes.advanced(by: end * stride), stride) == 0 {
                    end += 1
                }
                records.append(bytes.advanced(by: first * stride).assumingMemoryBound(to: UInt8.self), count: stride)
                runs.append(end - first)
                first = end
            }
            if records.count + runs.count * MemoryLayout<Int>.stride < buffer.length {
                cachedBuffer = nil
            } else {
                records = Data()
                runs = []
            }
        }
        let storedBytes = cachedBuffer?.length ?? (records.count + runs.count * MemoryLayout<Int>.stride)
        guard storedBytes <= byteLimit else { return }
        while rtAnimatedMaterialLRU.count >= 8 || rtAnimatedMaterialCacheBytes + storedBytes > byteLimit {
            let oldest = rtAnimatedMaterialLRU.removeFirst()
            if let removed = rtAnimatedMaterialCache.removeValue(forKey: oldest) {
                rtAnimatedMaterialCacheBytes -= removed.cachedBytes
            }
        }
        rtAnimatedMaterialCache[signature] = RTAnimatedMaterialState(
            buffer: cachedBuffer, recordBytes: records, runLengths: runs, bufferLength: buffer.length,
            albedoHandles: rtAlbedoHandles, lightmapHandles: rtLightmapHandles,
            classicLayers: rtClassicLayerHandles, classicRelief: rtClassicReliefHandles,
            postLightmapLayers: rtPostLightmapLayerHandles, animMapHandles: rtClassicAnimMapHandles,
            emissive: RTEmissiveLightCache(lights: rtEmissiveLightsCPU,
                candidateCount: rtEmissiveLightCandidateCount,
                droppedCount: rtEmissiveLightDroppedCount, mapName: currentRTMapName()))
        rtAnimatedMaterialLRU.append(signature)
        rtAnimatedMaterialCacheBytes += storedBytes
        if rtAnimatedMaterialCacheDiagnostics {
            print("[RT-MATERIAL-CACHE] store signature=\(String(signature, radix: 16)) states=\(rtAnimatedMaterialLRU.count) bytes=\(rtAnimatedMaterialCacheBytes) compact=\(cachedBuffer == nil ? 1 : 0) runs=\(runs.count)")
            if cachedBuffer == nil, let state = rtAnimatedMaterialCache[signature],
               let expanded = expandRTAnimatedMaterialState(state, device: buffer.device) {
                precondition(memcmp(buffer.contents(), expanded.contents(), buffer.length) == 0,
                             "Compact RT material cache must reconstruct every byte")
                print("[RT-MATERIAL-CACHE] byteExact=1 signature=\(String(signature, radix: 16))")
            }
        }
    }

    @MainActor
    private func expandRTAnimatedMaterialState(_ state: RTAnimatedMaterialState, device: MTLDevice) -> MTLBuffer? {
        if let buffer = state.buffer { return buffer }
        guard let buffer = device.makeBuffer(length: state.bufferLength, options: .storageModeShared) else { return nil }
        buffer.label = "Q3.RT.primitiveMaterials.expanded"
        let stride = MemoryLayout<RTPrimitiveMaterial>.stride
        state.recordBytes.withUnsafeBytes { source in
            guard let base = source.baseAddress else { return }
            var offset = 0
            for (index, count) in state.runLengths.enumerated() {
                let destination = buffer.contents().advanced(by: offset)
                let length = count * stride
                memcpy(destination, base.advanced(by: index * stride), stride)
                // Doubling copies avoid one Swift loop iteration per triangle.
                var written = stride
                while written < length {
                    let chunk = min(written, length - written)
                    memcpy(destination.advanced(by: written), destination, chunk)
                    written += chunk
                }
                offset += length
            }
        }
        return buffer
    }

    @MainActor
    private func restoreRTAnimatedMaterialState(signature: UInt64, device: MTLDevice) -> Bool {
        guard rtAnimatedMaterialCacheEnabled, rtHasClassicAnimMapMaterials,
              let state = rtAnimatedMaterialCache[signature],
              let buffer = expandRTAnimatedMaterialState(state, device: device) else { return false }
        rtPrimitiveMaterialBuffer = buffer
        rtAlbedoHandles = state.albedoHandles
        rtLightmapHandles = state.lightmapHandles
        rtClassicLayerHandles = state.classicLayers
        rtClassicReliefHandles = state.classicRelief
        rtPostLightmapLayerHandles = state.postLightmapLayers
        rtClassicAnimMapHandles = state.animMapHandles
        applyRTEmissiveLightCache(state.emissive, device: device)
        rtAnimatedMaterialLRU.removeAll { $0 == signature }
        rtAnimatedMaterialLRU.append(signature)
        if rtAnimatedMaterialCacheDiagnostics {
            rtAnimatedMaterialCacheHits += 1
            if rtAnimatedMaterialCacheHits == 1 || rtAnimatedMaterialCacheHits % 120 == 0 {
                print("[RT-MATERIAL-CACHE] hits=\(rtAnimatedMaterialCacheHits) states=\(rtAnimatedMaterialLRU.count) bytes=\(rtAnimatedMaterialCacheBytes)")
            }
        }
        return true
    }

    @MainActor
    private func buildRTPrimitiveMaterials(device: MTLDevice,
                                           primitiveCount: Int,
                                           log: Bool = true,
                                           cacheSignature: UInt64 = 0) {
        let invalid = UInt32.max
        let invalidMaterial = RTPrimitiveMaterial(
            albedoSlot: invalid,
            lightmapSlot: invalid,
            tcModCount: 0,
            _pad0: invalid,
            alphaTcModControl: SIMD4<Float>(0, 0, 0, 0),
            materialFlags: SIMD4<UInt32>(0, 0, 0, 0),
            materialParams: SIMD4<Float>(0, 0, 0, 0),
            tcModTypes: SIMD4<UInt32>(0, 0, 0, 0),
            tcModParams0: SIMD4<Float>(0, 0, 0, 0),
            tcModParams1: SIMD4<Float>(0, 0, 0, 0),
            tcModParams2: SIMD4<Float>(0, 0, 0, 0),
            tcModParams3: SIMD4<Float>(0, 0, 0, 0),
            spriteAtlasParams: SIMD4<Float>(0, 0, 0, 0))
        rtAlbedoHandles = [UInt32](repeating: 0, count: rtMaxAlbedoSlots)
        rtLightmapHandles = [UInt32](repeating: 0, count: rtMaxLightmapSlots)

        // 2026-06-10: strategy A eliminated the 3.9 MB Swift array
        // intermediate (2 allocs + 2 memcpys per refresh at 30 Hz =
        // ~234 MB/s wasted). 2026-11-11: strategy B (rotating
        // double-buffer) eliminates the per-refresh MTLBuffer alloc
        // itself. Two pre-allocated slots alternate; the back buffer
        // is filled in-place and swapped to front. The 66 ms gap
        // between overwrites of the same slot exceeds the 24 ms
        // worst-case 3-inflight window at 120 Hz, so no fence is
        // needed. Saves ~117 MB/s of malloc/page-fault bandwidth on
        // animated maps (q3dm1, tourney5/6).
        // Overlay records share this immutable buffer and its cache lifetime.
        // At most one extra record per draw; base records remain primitive-indexed.
        let allDrawCount = Int(Q3MetalRenderer_GetWorldAllDrawCommandCount())
        let layerDrawCount = Q3MetalRenderer_GetWorldAllDrawCommands().map { pointer in
            UnsafeBufferPointer(start: pointer, count: allDrawCount).reduce(0) { count, draw in
                count + ((draw.flags & (UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS) |
                                       UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_POST_LIGHTMAP_LAYERS) |
                                       UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER))) != 0 ? 1 : 0)
            }
        } ?? 0
        let materialCapacity = primitiveCount + layerDrawCount
        let bufferLength = materialCapacity * MemoryLayout<RTPrimitiveMaterial>.stride
        // Strategy B: rotating double-buffer. Reuse pre-allocated slots
        // when the size matches; allocate a fresh pair when it doesn't.
        let allocLen = max(1, bufferLength)
        if rtMaterialRotatingLength != allocLen {
            rtMaterialRotatingA = nil
            rtMaterialRotatingB = nil
            rtMaterialRotatingA = device.makeBuffer(length: allocLen, options: .storageModeShared)
            rtMaterialRotatingB = device.makeBuffer(length: allocLen, options: .storageModeShared)
            rtMaterialRotatingA?.label = "Q3.RT.primitiveMaterials.A"
            rtMaterialRotatingB?.label = "Q3.RT.primitiveMaterials.B"
            rtMaterialRotatingLength = allocLen
            rtMaterialRotatingIndex = 0
        }
        // Write into the back buffer; the front buffer is still readable by the GPU.
        let backIndex = 1 - rtMaterialRotatingIndex
        guard let buffer = (backIndex == 0 ? rtMaterialRotatingA : rtMaterialRotatingB) else {
            rtPrimitiveMaterialBuffer = nil
            return
        }
        let materials = buffer.contents().bindMemory(to: RTPrimitiveMaterial.self,
                                                      capacity: materialCapacity)
        for i in 0..<materialCapacity {
            materials[i] = invalidMaterial
        }
        // Swap: the buffer we just filled becomes the active (front) buffer.
        rtMaterialRotatingIndex = backIndex
        rtPrimitiveMaterialBuffer = buffer

        guard let drawsPtr = Q3MetalRenderer_GetWorldAllDrawCommands() else {
            // Buffer already populated with invalid; no further work.
            rtEmissiveLightsCPU.removeAll(keepingCapacity: true)
            rtEmissiveLightCount = 0
            rtEmissiveLightCandidateCount = 0
            rtEmissiveLightDroppedCount = 0
            _ = ensureRTEmissiveLightBuffer(device: device, mapName: currentRTMapName())
            return
        }

        let drawCount = Int(Q3MetalRenderer_GetWorldAllDrawCommandCount())
        let draws = UnsafeBufferPointer(start: drawsPtr, count: drawCount).filter {
            ($0.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_INLINE_MODEL)) == 0
        }
        let classicLayersBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS)
        rtClassicLayerHandles.removeAll(keepingCapacity: true)
        rtClassicReliefHandles.removeAll(keepingCapacity: true)
        rtPostLightmapLayerHandles.removeAll(keepingCapacity: true)
        rtClassicAnimMapHandles.removeAll(keepingCapacity: true)
        let classicAnimMapBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS)
        rtHasClassicAnimMapMaterials = draws.contains { ($0.flags & classicAnimMapBit) != 0 }
        for draw in draws where (draw.flags & classicAnimMapBit) != 0 {
            if let stage = Self.rtRepresentativeStage(for: draw), stage.useLightmap == 0 {
                rtClassicAnimMapHandles.insert(stage.textureHandle)
            }
        }
        for draw in draws where (draw.flags & classicLayersBit) != 0 ||
            (rtWaterEnabled && (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER)) != 0) {
            if let stage = Self.rtRepresentativeStage(for: draw), stage.useLightmap == 0 {
                rtClassicLayerHandles.insert(stage.textureHandle)
            }
        }
        var nextLayerRecord = primitiveCount
        var lastWaterLayerByFirstIndex: [UInt32: Int] = [:]
        var lastLayerByFirstIndex: [UInt32: Int] = [:]
        var lastPostLightmapLayerByFirstIndex: [UInt32: Int] = [:]
        var postLightmapRecordCount = 0
        let worldVertexCount = Int(Q3MetalRenderer_GetWorldVertexCount())
        let worldIndexCount = Int(Q3MetalRenderer_GetWorldIndexCount())
        let worldVerticesPtr = Q3MetalRenderer_GetWorldVertices()
        let worldIndicesPtr = Q3MetalRenderer_GetWorldIndices()
        let worldVertices = worldVerticesPtr.map { UnsafeBufferPointer(start: $0, count: worldVertexCount) }
        let worldIndices = worldIndicesPtr.map { UnsafeBufferPointer(start: $0, count: worldIndexCount) }

        struct EmissiveCandidate {
            let light: RTEmissiveLightGPU
            let score: Float
            let materialHandle: UInt32
            let area: Float
        }

        struct EmissiveAuditRow {
            var name: String
            var authored: Float
            var legacy: Float
            var mapped: Float
            var scale: Float
            var direct: Float
            var sampleTexture: Bool
            var radianceScale: Float
            var avg: SIMD3<Float>
            var radiance: SIMD3<Float>
            var draws: Int
            var triangles: Int
            var candidateTriangles: Int
            var selectedTriangles: Int
            var candidateArea: Float
            var selectedArea: Float
            var score: Float
            var selectedScore: Float
        }

        var emissiveCandidates: [EmissiveCandidate] = []
        var emissiveAuditRows: [UInt32: EmissiveAuditRow] = [:]

        func worldPos(_ vertex: Q3MetalWorldVertex) -> SIMD3<Float> {
            SIMD3<Float>(vertex.position.0, vertex.position.1, vertex.position.2)
        }

        func worldNormal(_ vertex: Q3MetalWorldVertex) -> SIMD3<Float> {
            SIMD3<Float>(vertex.normal.0, vertex.normal.1, vertex.normal.2)
        }

        func appendEmissiveCandidate(tri: Int,
                                     materialHandle: UInt32,
                                     radiance: SIMD3<Float>,
                                     sampleTexture: Bool) {
            guard radiance.x > 0 || radiance.y > 0 || radiance.z > 0,
                  let worldVertices,
                  let worldIndices,
                  tri >= 0,
                  tri * 3 + 2 < worldIndexCount else { return }
            let vi0 = Int(worldIndices[tri * 3 + 0])
            let vi1 = Int(worldIndices[tri * 3 + 1])
            let vi2 = Int(worldIndices[tri * 3 + 2])
            guard vi0 >= 0, vi0 < worldVertexCount,
                  vi1 >= 0, vi1 < worldVertexCount,
                  vi2 >= 0, vi2 < worldVertexCount else { return }
            let p0 = worldPos(worldVertices[vi0])
            var p1 = worldPos(worldVertices[vi1])
            var p2 = worldPos(worldVertices[vi2])
            var edge1 = p1 - p0
            var edge2 = p2 - p0
            var crossN = simd_cross(edge1, edge2)
            let doubleArea = simd_length(crossN)
            guard doubleArea > 0.001 else { return }
            let avgN = worldNormal(worldVertices[vi0]) +
                       worldNormal(worldVertices[vi1]) +
                       worldNormal(worldVertices[vi2])
            if simd_length_squared(avgN) > 1.0e-8 && simd_dot(crossN, avgN) < 0 {
                swap(&p1, &p2)
                edge1 = p1 - p0
                edge2 = p2 - p0
                crossN = simd_cross(edge1, edge2)
            }
            let area = max(0.5 * simd_length(crossN), 0.0005)
            let luma = max(simd_dot(radiance, SIMD3<Float>(0.2126, 0.7152, 0.0722)), 0.0)
            guard luma > 0 else { return }
            let score = luma * area
            let light = RTEmissiveLightGPU(
                p0Area: SIMD4<Float>(p0.x, p0.y, p0.z, area),
                edge1Weight: SIMD4<Float>(edge1.x, edge1.y, edge1.z, score),
                edge2Primitive: SIMD4<Float>(edge2.x, edge2.y, edge2.z, Float(tri)),
                // w < 0 means kernel should sample the actual emissive
                // texture at the chosen triangle UV; abs(luma) is still
                // available for diagnostics if needed.
                colorIntensity: SIMD4<Float>(radiance.x, radiance.y, radiance.z, sampleTexture ? -luma : luma))
            emissiveCandidates.append(EmissiveCandidate(light: light,
                                                        score: score,
                                                        materialHandle: materialHandle,
                                                        area: area))
            if var row = emissiveAuditRows[materialHandle] {
                row.candidateTriangles += 1
                row.candidateArea += area
                row.score += score
                emissiveAuditRows[materialHandle] = row
            }
        }

        /* Pick the 16 most important handles by covered triangle count,
         * not the first 16 encountered. The first-come table made large
         * late BSP surfaces fall back to normal debug magenta/cyan while
         * tiny early detail draws consumed slots. */
        var albedoWeights: [UInt32: Int] = [:]
        var lightmapWeights: [UInt32: Int] = [:]
        let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
        let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
        let skipPortalDraws = rtPortalMaterialExclusionActive

        for draw in draws where draw.indexCount >= 3 {
            if (draw.flags & fogOnlyBit) != 0 { continue }
            if skipPortalDraws && (draw.flags & portalBit) != 0 { continue }
            guard let stage = Self.rtRepresentativeStage(for: draw) else { continue }
            let triCount = max(1, Int(draw.indexCount / 3))
            let isClassicLayer = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS)) != 0
            let isPostLightmapLayer = Self.isRTPostLightmapLayer(stage, drawFlags: draw.flags)
            let isClassicAnimMap = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS)) != 0
            let isWater = rtWaterEnabled && (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER)) != 0
            let materialHandle = pbrMaterialsEnabled && !isWater && !isClassicLayer && !isPostLightmapLayer && !isClassicAnimMap
                ? Self.worldPBRMaterialHandle(for: stage) : stage.textureHandle
            if stage.useLightmap == 0 && stage.textureHandle != 0 {
                albedoWeights[materialHandle, default: 0] += triCount
            }
            if draw.lightmapTextureHandle != 0 {
                lightmapWeights[draw.lightmapTextureHandle, default: 0] += triCount
            }
        }

        func topHandles(_ weights: [UInt32: Int], limit: Int) -> [UInt32] {
            Array(weights.sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }.prefix(limit).map { $0.key })
        }

        let topAlbedos = topHandles(albedoWeights, limit: rtMaxAlbedoSlots)
        let topLightmaps = topHandles(lightmapWeights, limit: rtMaxLightmapSlots)
        for (i, h) in topAlbedos.enumerated() {
            rtAlbedoHandles[i] = h
            _ = texture(for: h, device: device)
        }
        for (i, h) in topLightmaps.enumerated() {
            rtLightmapHandles[i] = h
            _ = texture(for: h, device: device)
        }
        var roughnessMapSlots = Set<UInt32>()
        var metallicMapSlots = Set<UInt32>()
        for (i, h) in topAlbedos.enumerated() {
            let slot = UInt32(i)
            if pbrAuthoredRoughnessTexture(for: h) != nil {
                roughnessMapSlots.insert(slot)
            }
            if pbrAuthoredMetallicTexture(for: h) != nil {
                metallicMapSlots.insert(slot)
            }
        }
        let albedoSlots = Dictionary(uniqueKeysWithValues: topAlbedos.enumerated().map { (UInt32($0.offset), $0.element) }.map { ($0.1, $0.0) })
        let lightmapSlots = Dictionary(uniqueKeysWithValues: topLightmaps.enumerated().map { (UInt32($0.offset), $0.element) }.map { ($0.1, $0.0) })

        // A carrier is transparent only when all validated stage bindings
        // are available. Never publish a partial crossfade chain.
        let carrierBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_ADDITIVE_CARRIER)
        var carrierHandlesByFirstIndex: [UInt32: [UInt32]] = [:]
        var carrierExpectedCountByFirstIndex: [UInt32: Int] = [:]
        for draw in draws where draw.indexCount >= 3 && (draw.flags & carrierBit) != 0 {
            if let stage = Self.rtRepresentativeStage(for: draw), stage.useLightmap == 0 {
                carrierHandlesByFirstIndex[draw.firstIndex, default: []].append(stage.textureHandle)
                carrierExpectedCountByFirstIndex[draw.firstIndex] =
                    (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_TWO_STAGE_CARRIER)) != 0 ? 2 : 3
            }
        }
        let validCarrierFirstIndices: Set<UInt32> = Set(carrierHandlesByFirstIndex.compactMap { firstIndex, handles in
            handles.count == carrierExpectedCountByFirstIndex[firstIndex] && handles.allSatisfy({ albedoSlots[$0] != nil }) ? firstIndex : nil
        })
        if log && validCarrierFirstIndices.count != carrierHandlesByFirstIndex.count {
            print("[RT-FLAME] incomplete stage bindings surfaces=\(carrierHandlesByFirstIndex.count - validCarrierFirstIndices.count); raster-preserve fallback remains unverified")
        }
        var waterHandlesByFirstIndex: [UInt32: [UInt32]] = [:]
        var unsupportedWaterWaves = Set<UInt32>()
        for draw in draws where (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER)) != 0 {
            if let stage = Self.rtRepresentativeStage(for: draw) {
                waterHandlesByFirstIndex[draw.firstIndex, default: []].append(stage.textureHandle)
                if stage.deformWaveFunc != 0 && stage.deformWaveFunc != 1 {
                    unsupportedWaterWaves.insert(draw.firstIndex)
                }
            }
        }
        let validWaterFirstIndices = Set(waterHandlesByFirstIndex.compactMap { first, handles in
            handles.count == 4 && !unsupportedWaterWaves.contains(first) &&
                handles.allSatisfy({ albedoSlots[$0] != nil }) ? first : nil
        })
        var assigned = 0
        var skippedOverwrite = 0
        for draw in draws where draw.indexCount >= 3 {
            if (draw.flags & fogOnlyBit) != 0 { continue }
            if skipPortalDraws && (draw.flags & portalBit) != 0 { continue }
            guard let stage = Self.rtRepresentativeStage(for: draw) else { continue }
            let skyFlagBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_SKY)
            let isSkyDraw = (draw.flags & skyFlagBit) != 0
            let isClassicLayer = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS)) != 0
            let isPostLightmapLayer = Self.isRTPostLightmapLayer(stage, drawFlags: draw.flags)
            let isClassicAnimMap = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS)) != 0
            let isWater = rtWaterEnabled && (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER)) != 0
            let materialHandle = pbrMaterialsEnabled && !isWater && !isClassicLayer && !isPostLightmapLayer && !isClassicAnimMap
                ? Self.worldPBRMaterialHandle(for: stage) : stage.textureHandle
            if (draw.flags & carrierBit) != 0 && !validCarrierFirstIndices.contains(draw.firstIndex) { continue }
            let aSlotOptional = albedoSlots[materialHandle]
            let lSlotOptional = lightmapSlots[draw.lightmapTextureHandle]
            guard stage.useLightmap == 0 else { continue }
            // Task 1 RT fallback: an opaque world primitive only needs its
            // original/base Q3 texture slot. If its lightmap did not make the
            // bounded RT lightmap table, keep the material valid and let
            // the kernel shade it with the ambient floor instead of dropping to
            // transparent/debug fallback.
            if !isSkyDraw && aSlotOptional == nil { continue }
            let aSlot = aSlotOptional ?? 0
            let lSlot = lSlotOptional ?? invalid
            if isWater && validWaterFirstIndices.contains(draw.firstIndex) {
                let firstTri = Int(draw.firstIndex / 3)
                let end = min(firstTri + Int(draw.indexCount / 3), primitiveCount)
                guard firstTri < end else { continue }
                let chain = Self.fillTcMods(stage)
                var layer = invalidMaterial
                layer.albedoSlot = aSlot
                layer.materialFlags.w = 3 // Complete authored RT water chain.
                layer.materialParams.y = Float(Self.worldBlendClass(for: stage))
                layer.tcModCount = UInt32(max(0, min(Int(chain.count), 4)))
                layer.tcModTypes = SIMD4(stage.tcMods.0.type, stage.tcMods.1.type, stage.tcMods.2.type, stage.tcMods.3.type)
                layer.tcModParams0 = chain.p0
                layer.tcModParams1 = chain.p1
                layer.tcModParams2 = chain.p2
                layer.tcModParams3 = chain.p3
                layer.rasterCullMode.x = stage.cullMode
                if let previous = lastWaterLayerByFirstIndex[draw.firstIndex] {
                    guard nextLayerRecord < materialCapacity else { continue }
                    materials[nextLayerRecord] = layer
                    if previous == firstTri {
                        for tri in firstTri..<end { materials[tri]._pad0 = UInt32(nextLayerRecord) }
                    } else { materials[previous]._pad0 = UInt32(nextLayerRecord) }
                    lastWaterLayerByFirstIndex[draw.firstIndex] = nextLayerRecord
                    nextLayerRecord += 1
                } else {
                    for tri in firstTri..<end { materials[tri] = layer }
                    lastWaterLayerByFirstIndex[draw.firstIndex] = firstTri
                    assigned += end - firstTri
                }
                continue
            }
            if isPostLightmapLayer {
                let firstTri = Int(draw.firstIndex / 3)
                let end = min(firstTri + Int(draw.indexCount / 3), primitiveCount)
                let isCarrier = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_ADDITIVE_CARRIER)) != 0
                guard firstTri < end, (isCarrier || materials[firstTri].albedoSlot != invalid),
                      nextLayerRecord < materialCapacity else { continue }
                // Additive stage textures and UVs belong to the stage, not
                // the opaque base's PBR owner or replacement atlas.
                let chain = Self.fillTcMods(stage)
                var layer = invalidMaterial
                layer.albedoSlot = aSlot
                layer.tcModCount = UInt32(max(0, min(Int(chain.count), 4)))
                layer.tcModTypes = SIMD4<UInt32>(stage.tcMods.0.type, stage.tcMods.1.type,
                                                stage.tcMods.2.type, stage.tcMods.3.type)
                layer.tcModParams0 = chain.p0
                layer.tcModParams1 = chain.p1
                layer.tcModParams2 = chain.p2
                layer.tcModParams3 = chain.p3
                layer.materialParams.y = 5
                layer.rasterCullMode.x = stage.cullMode
                layer.postLightmapLayer = SIMD4(invalid, stage.rgbGen,
                                                stage.rgbWaveFunc, stage.wrapClampMode)
                layer.postLightmapWaveParams = SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp,
                                                     stage.rgbWavePhase, stage.rgbWaveFreq)
                if isCarrier && materials[firstTri].albedoSlot == invalid {
                    // The first additive stage is the carrier's primitive
                    // root. Later stages link separately from the classic
                    // alpha-mask chain and preserve current animMap handles.
                    layer.additiveCarrier.x = 1
                    layer.materialFlags.w = 1
                    for tri in firstTri..<end { materials[tri] = layer }
                    assigned += end - firstTri
                    continue
                }
                let record = nextLayerRecord
                materials[record] = layer
                if let previous = lastPostLightmapLayerByFirstIndex[draw.firstIndex] {
                    materials[previous].postLightmapLayer.x = UInt32(record)
                } else {
                    for tri in firstTri..<end { materials[tri].postLightmapLayer.x = UInt32(record) }
                }
                lastPostLightmapLayerByFirstIndex[draw.firstIndex] = record
                rtPostLightmapLayerHandles.insert(materialHandle)
                nextLayerRecord += 1
                postLightmapRecordCount += 1
                if log && postLightmapRecordCount <= 8 {
                    print("[RT-POST-LAYERS] firstIndex=\(draw.firstIndex) record=\(record) handle=\(materialHandle) name='\(textureNameForLog(materialHandle))' rgbGen=\(stage.rgbGen) waveFunc=\(stage.rgbWaveFunc) wave=\(layer.postLightmapWaveParams) tcMods=\(layer.tcModCount) clamp=\(stage.wrapClampMode)")
                }
                continue
            }
            let roughnessSlot = !isClassicLayer && !isClassicAnimMap && roughnessMapSlots.contains(aSlot) ? aSlot : invalid
            let metallicSlot = !isClassicLayer && !isClassicAnimMap && metallicMapSlots.contains(aSlot) ? aSlot : invalid
            let blendMode = Self.worldBlendClass(for: stage)
            let isEmissive = (blendMode == 1 || blendMode == 5)
            // P3: per-material roughness/metallic for the kernel's
            // reflection gate. PBR constants when authored; otherwise a
            // matte dielectric default so reflections stay off.
            var rtRough: Float = 0.85
            var rtMetal: Float = 0.0
            // Increment 1 (HDR emissive): feed AUTHORED emissive intensity
            // into the RT HDR color when r_rt_emissive > 0. Legacy default
            // (cvar 0) keeps the additive-stage albedo*0.8 fake. When the
            // cvar is >0 and the material has an authored emissive map, the
            // kernel samples texTable.emissive[albedoSlot] and multiplies by
            // this material's authored tint/intensity.
            let rtEmissiveScale = Q3_RTEmissive()
            let authoredRTEmissive = rtEmissiveScale > 0
            var rtEmissiveActive = authoredRTEmissive ? false : isEmissive
            var rtEmissiveIntensity: Float = (!authoredRTEmissive && isEmissive) ? 0.8 : 0.0
            var rtEmissiveTintMode = SIMD4<Float>(1, 1, 1, 0)
            var rtAuthoredEmissiveForNEE = false
            var rtEmissiveNEERadianceScale: Float = 1.0
            var rtEmissiveNEESamplesTexture = false
            var rtEmissiveNEEAverage = SIMD3<Float>(1, 1, 1)
            let rtEmissiveMaxEV = Q3_RTEmissiveMaxEV()
            var rtAuthoredEmissiveRaw: Float = 0.0
            var rtLegacyEmissiveIntensity: Float = 0.0
            var rtMappedEmissiveIntensity: Float = 0.0
            // logEnabled: false — this 30 Hz RT prepass runs before any
            // draw and was poisoning the one-shot world-atlas log with
            // atlasTime=0.000 entries (dedup set is shared).
            let rtAtlasParams = (isClassicLayer || isClassicAnimMap) ? SIMD4<Float>(repeating: 0) : pbrSpriteAtlasParams(for: materialHandle, atlasTime: 0, logEnabled: false)
            if !isClassicLayer, !isClassicAnimMap, !pbrAtlasRequiresClassicFallback(materialHandle),
               let matPtr = Q3MetalRenderer_GetPBRMaterial(materialHandle) {
                let m = matPtr.pointee
                if m.roughness_constant >= 0 { rtRough = m.roughness_constant }
                if m.metallic_constant >= 0 { rtMetal = m.metallic_constant }
                if authoredRTEmissive {
                    let authored = m.emissive_intensity
                    // A declared but missing map is not a white area light.
                    // Constant-only emitters remain valid; map-backed emitters
                    // participate only after the actual emissive texture loads.
                    let loadedEmissive = pbrEmissiveTexture(for: materialHandle) != nil
                    if (m.emissive == nil && authored > 0) || loadedEmissive {
                        rtEmissiveActive = true
                        rtAuthoredEmissiveForNEE = true
                        let emissivePath = m.emissive.map { String(cString: $0) }
                        let hasCanonicalEmissiveMap = emissivePath.map { Self.isCanonicalEmissivePath($0) } ?? false
                        if hasCanonicalEmissiveMap {
                            rtEmissiveNEESamplesTexture = true
                            rtEmissiveNEEAverage = pbrEmissiveAverage(for: materialHandle) ?? SIMD3<Float>(1, 1, 1)
                            if let cName = Q3MetalRenderer_GetTextureName(materialHandle) {
                                let materialName = String(cString: cName).lowercased()
                                if materialName.contains("metaldemonkillblock") ||
                                    materialName.contains("demon_block15fx") {
                                    /* q3dm1's medallion renders as a green
                                     * plasma emblem, but the Remix sidecar
                                     * for the underlying demon plaque stores
                                     * a low-saturation emissive mask. Preserve
                                     * the live authored hue for area-light NEE
                                     * so the spill matches the visible source. */
                                    rtEmissiveNEEAverage = SIMD3<Float>(0.02, 0.85, 0.10)
                                }
                            }
                        }
                        /* Stage24 area lights need a triangle-average
                         * emissive color. For map-backed materials, use an
                         * ImageIO downsampled average of the actual DDS so
                         * mostly-black masks do not act like solid white
                         * panels in the light picker. When a material has
                         * no canonical emissive mask, keep only a weak
                         * constant fallback; broad invisible intensity-only
                         * records otherwise dominate the 64-light cap. */
                        rtEmissiveNEERadianceScale = hasCanonicalEmissiveMap ? 1.0 : 0.05
                        rtAuthoredEmissiveRaw = authored
                        rtLegacyEmissiveIntensity = min(max(authored, 1.0), 16.0)
                        rtMappedEmissiveIntensity = Self.mappedRTEmissiveIntensityBase(authored, maxEV: rtEmissiveMaxEV)
                        // Stage27: preserve the old authored ordering below
                        // 16, then compress high Remix radiance instead of
                        // crushing every strong emitter to one flat value.
                        // Set r_rt_emissive_maxev 0 to reproduce the former
                        // hard min(max(authored,1),16) ceiling exactly.
                        rtEmissiveIntensity = rtMappedEmissiveIntensity * rtEmissiveScale
                        if m.has_emissive_color != 0 {
                            rtEmissiveTintMode = SIMD4<Float>(m.emissive_color_r, m.emissive_color_g, m.emissive_color_b, 1)
                        } else {
                            rtEmissiveTintMode = SIMD4<Float>(1, 1, 1, 1)
                        }
                    }
                }
            }
            let rtEmissiveRadiance = SIMD3<Float>(
                rtEmissiveTintMode.x,
                rtEmissiveTintMode.y,
                rtEmissiveTintMode.z) * rtEmissiveIntensity * rtEmissiveNEERadianceScale * rtEmissiveNEEAverage
            if rtAuthoredEmissiveForNEE {
                let name = textureNameForLog(materialHandle)
                let triCountForAudit = Int(draw.indexCount / 3)
                let row = emissiveAuditRows[materialHandle]
                emissiveAuditRows[materialHandle] = EmissiveAuditRow(
                    name: row?.name ?? name,
                    authored: max(row?.authored ?? 0.0, rtAuthoredEmissiveRaw),
                    legacy: max(row?.legacy ?? 0.0, rtLegacyEmissiveIntensity),
                    mapped: max(row?.mapped ?? 0.0, rtMappedEmissiveIntensity),
                    scale: rtEmissiveScale,
                    direct: max(row?.direct ?? 0.0, rtEmissiveIntensity),
                    sampleTexture: (row?.sampleTexture ?? false) || rtEmissiveNEESamplesTexture,
                    radianceScale: rtEmissiveNEERadianceScale,
                    avg: rtEmissiveNEEAverage,
                    radiance: rtEmissiveRadiance,
                    draws: (row?.draws ?? 0) + 1,
                    triangles: (row?.triangles ?? 0) + triCountForAudit,
                    candidateTriangles: row?.candidateTriangles ?? 0,
                    selectedTriangles: row?.selectedTriangles ?? 0,
                    candidateArea: row?.candidateArea ?? 0.0,
                    selectedArea: row?.selectedArea ?? 0.0,
                    score: row?.score ?? 0.0,
                    selectedScore: row?.selectedScore ?? 0.0)
            }
            let firstTri = Int(draw.firstIndex / 3)
            let triCount = Int(draw.indexCount / 3)
            guard firstTri < primitiveCount else { continue }
            let end = min(firstTri + triCount, primitiveCount)
            let chain = worldTcModChain(for: stage, drawFlags: draw.flags)
            let tcCount = UInt32(max(0, min(Int(chain.count), 4)))
            let tcTypes = SIMD4<UInt32>(
                tcCount > 0 ? UInt32(max(0, Int(stage.tcMods.0.type))) : 0,
                tcCount > 1 ? UInt32(max(0, Int(stage.tcMods.1.type))) : 0,
                tcCount > 2 ? UInt32(max(0, Int(stage.tcMods.2.type))) : 0,
                tcCount > 3 ? UInt32(max(0, Int(stage.tcMods.3.type))) : 0)
            let alphaThreshold = Self.alphaTestThreshold(for: stage.alphaFunc)
            // Animated/layered/alpha materials need stage-specific height UVs.
            // Keep those unchanged until their material ownership is verified.
            let classicRelief = isClassicReliefStage(stage, drawFlags: draw.flags)
            if classicRelief { rtClassicReliefHandles.insert(materialHandle) }
            let heightEligible = pbrMaterialsEnabled && !isSkyDraw && !isClassicAnimMap &&
                ((!isClassicLayer && blendMode == 0) || classicRelief) &&
                alphaThreshold == 0 && stage.tcGen == 0 && tcCount == 0 && rtAtlasParams.x <= 0.5
            let heightScale: Float = heightEligible ? Q3_PBRParallaxScale() : 0
            let heightSlot = heightScale > 0.0001 && pbrHeightTexture(for: materialHandle) != nil
                ? aSlot : invalid
            var displacementRange = SIMD4<Float>.zero
            let displacementFactor = Q3_PBRDisplacementFactor()
            if heightSlot != invalid, displacementFactor > 0,
               let paths = Q3MetalRenderer_GetPBRMaterial(materialHandle) {
                let m = paths.pointee
                if m.displace_in >= 0 || m.displace_out >= 0 {
                    let inward = max(0, m.displace_in) * displacementFactor
                    let outward = max(0, m.displace_out) * displacementFactor
                    if inward.isFinite && outward.isFinite && (inward + outward).isFinite {
                        displacementRange = SIMD4<Float>(inward, outward, 1, 0)
                        if ProcessInfo.processInfo.environment["Q3_DIAG_GPU_ERRORS"] == "1" {
                            print("[RT-HEIGHT] handle=\(materialHandle) in=\(inward) out=\(outward) factor=\(displacementFactor)")
                        }
                    }
                }
            }
            let normalTexture = Q3_RTNormalScale() > 0 && !isClassicAnimMap && (!isClassicLayer || classicRelief)
                ? pbrNormalTexture(for: materialHandle, allowGenericFallback: false) : nil
            let layerMaterial = RTPrimitiveMaterial(
                albedoSlot: aSlot,
                lightmapSlot: lSlot,
                tcModCount: tcCount,
                _pad0: invalid,
                alphaTcModControl: SIMD4<Float>(alphaThreshold, Float(tcCount), (isClassicLayer || isClassicAnimMap) ? Float(stage.rgbGen) : 0, 0),
                // flags: x=sky, y=emissive, z=alpha-test; w=1 translucent,
                // 2 raster water fallback, 3 complete RT water (built above).
                // RT shades blended/translucent world surfaces with partial alpha
                // so grates/flames/portals preserve raster behind them.
                materialFlags: SIMD4<UInt32>(isSkyDraw ? 1 : 0,
                                             rtEmissiveActive ? 1 : 0,
                                             alphaThreshold != 0 ? 1 : 0,
                                             (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER)) != 0 ? 2 : (blendMode != 0 ? 1 : 0)),
                // .z = roughness, .w = metallic (P3 reflections).
                materialParams: SIMD4<Float>(rtEmissiveIntensity, Float(blendMode), rtRough, rtMetal),
                tcModTypes: tcTypes,
                tcModParams0: chain.p0,
                tcModParams1: chain.p1,
                tcModParams2: chain.p2,
                tcModParams3: chain.p3,
                spriteAtlasParams: rtAtlasParams,
                pbrSlots: SIMD4<UInt32>(normalTexture != nil ? aSlot : invalid, roughnessSlot, metallicSlot, heightSlot),
                rtPBRParams: SIMD4<Float>(heightSlot != invalid ? heightScale : 0, 1, normalDecodeMode(normalTexture), 0),
                emissiveTintMode: rtEmissiveTintMode,
                rasterCullMode: SIMD4<UInt32>(stage.cullMode, 0, 0, 0),
                displacementRange: displacementRange)
            if isClassicLayer && materials[firstTri].albedoSlot != invalid {
                // The validated stack is opaque base, then three alpha overlays.
                // Append each overlay once, shared by all triangles in the surface.
                let record = nextLayerRecord
                guard record < materialCapacity else { continue }
                materials[record] = layerMaterial
                if let previous = lastLayerByFirstIndex[draw.firstIndex] {
                    materials[previous]._pad0 = UInt32(record)
                } else {
                    for tri in firstTri..<end { materials[tri]._pad0 = UInt32(record) }
                }
                lastLayerByFirstIndex[draw.firstIndex] = record
                nextLayerRecord += 1
                continue
            }
            for tri in firstTri..<end {
                if materials[tri].albedoSlot == invalid {
                    materials[tri] = layerMaterial
                    if rtAuthoredEmissiveForNEE {
                        appendEmissiveCandidate(tri: tri,
                                                materialHandle: materialHandle,
                                                radiance: rtEmissiveRadiance,
                                                sampleTexture: rtEmissiveNEESamplesTexture)
                    }
                    assigned += 1
                } else {
                    skippedOverwrite += 1
                }
            }
        }
        // Buffer is already populated; no final makeBuffer(bytes:) copy
        // needed (that was strategy A's primary win).
        let sortedEmissive = emissiveCandidates.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.light.edge2Primitive.w < $1.light.edge2Primitive.w
        }
        let selectedEmissive = Array(sortedEmissive.prefix(rtMaxEmissiveLights))
        for c in selectedEmissive {
            if var row = emissiveAuditRows[c.materialHandle] {
                row.selectedTriangles += 1
                row.selectedArea += c.area
                row.selectedScore += c.score
                emissiveAuditRows[c.materialHandle] = row
            }
        }
        let cappedEmissive = selectedEmissive.map { $0.light }
        let droppedEmissive = max(0, emissiveCandidates.count - cappedEmissive.count)
        rtEmissiveLightsCPU = cappedEmissive
        rtEmissiveLightCount = cappedEmissive.count
        rtEmissiveLightCandidateCount = emissiveCandidates.count
        rtEmissiveLightDroppedCount = droppedEmissive
        let emissiveMap = currentRTMapName()
        let emissiveCache = RTEmissiveLightCache(lights: cappedEmissive,
                                                 candidateCount: emissiveCandidates.count,
                                                 droppedCount: droppedEmissive,
                                                 mapName: emissiveMap)
        let sigForEmissiveCache = cacheSignature
        if !rtHasClassicAnimMapMaterials && sigForEmissiveCache != 0 {
            if rtEmissiveLightCache.count > 96 {
                rtEmissiveLightCache.removeAll(keepingCapacity: true)
            }
            rtEmissiveLightCache[sigForEmissiveCache] = emissiveCache
        }
        _ = ensureRTEmissiveLightBuffer(device: device, mapName: emissiveMap)
        cacheRTAnimatedMaterialState(signature: cacheSignature)
        if !emissiveAuditRows.isEmpty {
            let auditSig = "\(emissiveMap):\(String(format: "%.3f", Double(Q3_RTEmissive()))):\(String(format: "%.3f", Double(Q3_RTEmissiveMaxEV()))):\(emissiveAuditRows.count):\(emissiveCandidates.count):\(rtEmissiveLightCount)"
            if auditSig != rtEmissiveAuditLogSignature {
                rtEmissiveAuditLogSignature = auditSig
                let rows = emissiveAuditRows.sorted {
                    if $0.value.authored != $1.value.authored { return $0.value.authored > $1.value.authored }
                    return $0.value.name < $1.value.name
                }
                let exponent = Self.rtEmissiveCompressionExponent
                print("[RT-EMISSIVE-AUDIT] map=\(emissiveMap) scale=\(String(format: "%.3f", Double(Q3_RTEmissive()))) maxEV=\(String(format: "%.3f", Double(Q3_RTEmissiveMaxEV()))) exponent=\(String(format: "%.3f", Double(exponent))) rows=\(rows.count) candidates=\(emissiveCandidates.count) selected=\(rtEmissiveLightCount) feeds=direct:materialParams.x neeWeight:luma*area neeRadiance:materialParams.x_or_cachedRadiance")
                for (handle, row) in rows {
                    let luma = max(simd_dot(row.radiance, SIMD3<Float>(0.2126, 0.7152, 0.0722)), 0.0)
                    let binding = row.authored > 16.0 && row.legacy >= 16.0
                    print("[RT-EMISSIVE-AUDIT] handle=\(handle) name='\(row.name)' authored=\(String(format: "%.3f", Double(row.authored))) legacyClamp=\(String(format: "%.3f", Double(row.legacy))) mappedBase=\(String(format: "%.3f", Double(row.mapped))) directIntensity=\(String(format: "%.3f", Double(row.direct))) binding=\(binding ? 1 : 0) sampleTexture=\(row.sampleTexture ? 1 : 0) avg=(\(String(format: "%.3f", Double(row.avg.x))),\(String(format: "%.3f", Double(row.avg.y))),\(String(format: "%.3f", Double(row.avg.z)))) neeRadianceLuma=\(String(format: "%.3f", Double(luma))) draws=\(row.draws) tris=\(row.triangles) candidates=\(row.candidateTriangles) selected=\(row.selectedTriangles) candArea=\(String(format: "%.2f", Double(row.candidateArea))) selArea=\(String(format: "%.2f", Double(row.selectedArea)))")
                }
            }
        }
        if log {
            print("[RT-WATER] enabled=\(rtWaterEnabled ? 1 : 0) completeSurfaces=\(lastWaterLayerByFirstIndex.count) candidateSurfaces=\(waterHandlesByFirstIndex.count) waveVertices=\(rtWaterWaves.count)")
            print("[RT-LAYERS] map=\(currentRTMapName()) classicTextures=\(rtClassicLayerHandles.count) overlayRecords=\(nextLayerRecord - primitiveCount) surfaces=\(lastLayerByFirstIndex.count)")
            print("[RT-POST-LAYERS] map=\(currentRTMapName()) records=\(postLightmapRecordCount) surfaces=\(lastPostLightmapLayerByFirstIndex.count) stageTextures=\(rtPostLightmapLayerHandles.count)")
            let carrierCount = (0..<primitiveCount).reduce(0) { count, tri in
                count + (materials[tri].additiveCarrier.x != 0 ? 1 : 0)
            }
            print("[RT-FLAME] carrierTriangles=\(carrierCount) materialStride=\(MemoryLayout<RTPrimitiveMaterial>.stride)")
            var lightmapFallbacks = 0

            for i in 0..<primitiveCount {
                let m = materials[i]
                if m.albedoSlot != invalid && m.lightmapSlot == invalid && m.materialFlags.x == 0 {
                    lightmapFallbacks += 1
                }
            }
            print("[RT] material table: albedo=\(topAlbedos.count)/\(albedoWeights.count) lightmap=\(topLightmaps.count)/\(lightmapWeights.count) roughness=\(roughnessMapSlots.count)/\(rtMaxAlbedoSlots) metallic=\(metallicMapSlots.count)/\(rtMaxAlbedoSlots) assigned=\(assigned)/\(primitiveCount) originalNoLightmap=\(lightmapFallbacks) skippedOverwrite=\(skippedOverwrite)")
        }
    }

    @MainActor
    private func rtWorldMaterialSignature(worldGeneration: UInt32) -> UInt64 {
        let drawCount = Q3MetalRenderer_GetWorldAllDrawCommandCount()
        guard drawCount > 0 else { return 0 }
        let key = RTMaterialSignatureCacheKey(
            worldGeneration: worldGeneration,
            drawCount: drawCount,
            pbrEmitMaxBits: Self.floatBits(Q3_PBREmissiveIntensityMax()),
            rtEmitBits: Self.floatBits(Q3_RTEmissive()),
            rtEmitMaxEVBits: Self.floatBits(Q3_RTEmissiveMaxEV()),
            pbrBakedLightmaps: UInt32(Q3_PBRBakedLightmaps() != 0 ? 1 : 0),
            mirrorExclusion: rtPortalMaterialExclusionActive,
            pbrMaterialsEnabled: pbrMaterialsEnabled,
            parallaxScaleBits: Self.floatBits(Q3_PBRParallaxScale()),
            displacementFactorBits: Self.floatBits(Q3_PBRDisplacementFactor()),
            normalMapsEnabled: Q3_RTNormalScale() > 0,
            animatedMaterialGeneration: Q3MetalRenderer_GetAnimatedMaterialGeneration())
        if rtMaterialSignatureCacheKey == key {
            return rtMaterialSignatureCacheValue
        }
        let sig = computeRTWorldMaterialSignature(drawCount: Int(drawCount))
        if sig != 0 {
            rtMaterialSignatureCacheKey = key
            rtMaterialSignatureCacheValue = sig
        } else {
            rtMaterialSignatureCacheKey = nil
            rtMaterialSignatureCacheValue = 0
        }
        return sig
    }

    @MainActor
    private func computeRTWorldMaterialSignature(drawCount: Int) -> UInt64 {
        /* Portal mirrors are a raster side-pass. When active, key RT's
         * material-refresh gate on the same static world-material table
         * and ignore portal-marked surfaces; the reflected portal pass may
         * touch animated/off-main materials, but those must not churn the
         * RT primitive-material cache. */
        guard let drawsPtr = Q3MetalRenderer_GetWorldAllDrawCommands() else { return 0 }
        guard drawCount > 0 else { return 0 }
        let draws = UnsafeBufferPointer(start: drawsPtr, count: drawCount)
        var h: UInt64 = 0xcbf29ce484222325
        func mix(_ v: UInt64) {
            h ^= v
            h = h &* 0x100000001b3
        }
        func mixFloat(_ v: Float) {
            mix(Self.floatBits(v))
        }
        func mixVec4(_ v: SIMD4<Float>) {
            mixFloat(v.x); mixFloat(v.y); mixFloat(v.z); mixFloat(v.w)
        }
        func mixScaled(_ v: Float, scale: Float = 1000.0, clamp: Int = 1_000_000) {
            mix(UInt64(max(0, min(clamp, Int((v * scale).rounded())))))
        }
        mix(pbrMaterialsEnabled ? 1 : 0)
        mixFloat(Q3_PBRParallaxScale())
        mixFloat(Q3_PBRDisplacementFactor())
        mix(Q3_RTNormalScale() > 0 ? 1 : 0)
        mixScaled(Q3_PBREmissiveIntensityMax(), clamp: 16_000)
        mixScaled(Q3_RTEmissive(), clamp: 16_000)
        mixScaled(Q3_RTEmissiveMaxEV(), clamp: 8_000)
        mix(UInt64(Q3_PBRBakedLightmaps() != 0 ? 1 : 0))
        let fogOnlyBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
        let skyFlagBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_SKY)
        let portalBit = UInt32(Q3_METAL_WORLD_DRAWFLAG_PORTAL)
        let skipPortalDraws = rtPortalMaterialExclusionActive
        mix(skipPortalDraws ? UInt64(0x706f7274616c2d31) : UInt64(0x706f7274616c2d30))
        for draw in draws where draw.indexCount >= 3 {
            if (draw.flags & fogOnlyBit) != 0 { continue }
            if skipPortalDraws && (draw.flags & portalBit) != 0 { continue }
            guard let stage = Self.rtRepresentativeStage(for: draw) else { continue }
            let isClassicLayer = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_CLASSIC_LAYERS)) != 0
            let isPostLightmapLayer = Self.isRTPostLightmapLayer(stage, drawFlags: draw.flags)
            let isClassicAnimMap = (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS)) != 0
            let materialHandle = pbrMaterialsEnabled && !isClassicLayer && !isPostLightmapLayer && !isClassicAnimMap
                ? Self.worldPBRMaterialHandle(for: stage) : stage.textureHandle
            let blendMode = Self.worldBlendClass(for: stage)
            let alphaThreshold = Self.alphaTestThreshold(for: stage.alphaFunc)
            let tcMods = [stage.tcMods.0, stage.tcMods.1, stage.tcMods.2, stage.tcMods.3]

            mix(UInt64(draw.firstIndex))
            mix(UInt64(draw.indexCount) << 1)
            mix(UInt64(draw.lightmapTextureHandle) << 2)
            mix(UInt64(draw.flags) << 3)
            mix(UInt64((draw.flags & skyFlagBit) != 0 ? 1 : 0) << 4)
            // `stage.textureHandle` is retargeted every frame for Q3
            // animMap stages. RT materials are keyed by the stable parent
            // material handle, so hashing the live frame handle here made
            // animated off-main/portal-view surfaces rebuild the whole RT
            // primitive-material table even though the RT material did not
            // actually change.
            mix(UInt64(materialHandle != 0 ? materialHandle : stage.textureHandle) << 5)
            mix(UInt64(materialHandle) << 6)
            mix(UInt64(stage.pbrMaterialHandle) << 7)
            mix(UInt64(stage.useLightmap) << 8)
            mix(UInt64(stage.srcBlend) << 9)
            mix(UInt64(stage.dstBlend) << 10)
            mix(UInt64(max(0, blendMode)) << 11)
            mix(UInt64(stage.tcGen) << 12)
            mix(UInt64(stage.alphaFunc) << 13)
            mix(UInt64(stage.tcModCount) << 14)
            mix(UInt64(stage.cullMode))
            if isPostLightmapLayer {
                mix(UInt64(stage.textureHandle))
                mix(UInt64(stage.rgbGen))
                mix(UInt64(stage.rgbWaveFunc))
                mix(UInt64(stage.wrapClampMode))
                mixVec4(SIMD4(stage.rgbWaveBase, stage.rgbWaveAmp,
                              stage.rgbWavePhase, stage.rgbWaveFreq))
            }
            mixFloat(alphaThreshold)
            for mod in tcMods {
                mix(UInt64(mod.type))
                mixVec4(SIMD4<Float>(mod.params.0, mod.params.1, mod.params.2, mod.params.3))
            }
        }
        return h
    }

    private func entityASMix(_ hash: inout UInt64, _ value: UInt64) {
        hash ^= value
        hash &*= 1099511628211
    }

    private func entityASMixFloat(_ hash: inout UInt64, _ value: Float) {
        entityASMix(&hash, UInt64(value.bitPattern))
    }

    private func entityASTopologyHash(indices: UnsafePointer<UInt32>,
                                      indexCount: Int,
                                      vertexCount: Int) -> UInt64 {
        var h: UInt64 = 1469598103934665603
        entityASMix(&h, UInt64(vertexCount))
        entityASMix(&h, UInt64(indexCount))
        let src = UnsafeBufferPointer(start: indices, count: indexCount)
        for value in src {
            entityASMix(&h, UInt64(value))
        }
        return h
    }

    private func entityASVertexHash(vertices: UnsafePointer<Q3MetalEntityVertex>,
                                    vertexCount: Int,
                                    topologyHash: UInt64) -> UInt64 {
        var h = topologyHash
        let src = UnsafeBufferPointer(start: vertices, count: vertexCount)
        for v in src {
            entityASMixFloat(&h, v.position.0)
            entityASMixFloat(&h, v.position.1)
            entityASMixFloat(&h, v.position.2)
            entityASMixFloat(&h, v.texCoord.0)
            entityASMixFloat(&h, v.texCoord.1)
            entityASMixFloat(&h, v.color.0)
            entityASMixFloat(&h, v.color.1)
            entityASMixFloat(&h, v.color.2)
            entityASMixFloat(&h, v.color.3)
            entityASMixFloat(&h, v.normal.0)
            entityASMixFloat(&h, v.normal.1)
            entityASMixFloat(&h, v.normal.2)
        }
        return h
    }

    func resetEntityASCache() {
        entityAccelerationStructure = nil
        entityASSize = 0
        entityASDynamicFrameSerial = 0
        entityASTopologySignature = 0
        entityASVertexSignature = 0
    }

    @MainActor
    func encodeEntityAccelerationStructureBuild(device: MTLDevice,
                                                        commandBuffer: MTLCommandBuffer,
                                                        slot: Int,
                                                        perfFrame: RTPerfFrame? = nil) -> MTLAccelerationStructure? {
        let cpuStart = CACurrentMediaTime()
        defer {
            if let perfFrame {
                perfFrame.cpuEntityASEncodeMs = (CACurrentMediaTime() - cpuStart) * 1000.0
            }
        }
        guard Q3_RTEntities() != 0 || Q3_RTEntityReflections() != 0 || Q3_RTEntityShadows() != 0 else {
            resetEntityASCache()
            return nil
        }
        if entityASDemandMaintenanceSuspended() {
            perfFrame?.entityASDemandSuspended = true
            perfFrame?.entityASDemandGatePass = entityASDemandLastGatePass
            perfFrame?.entityASDemandSuspendCount = entityASDemandSuspendCount
            perfFrame?.entityASDemandResumeCount = entityASDemandResumeCount
            return nil
        }
        let clampedSlot = max(0, min(slot, Self.maxInflightFrames - 1))
        guard device.supportsRaytracing,
              let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee,
              let vb = entityVertexBuffers[clampedSlot],
              let ib = entityIndexBuffers[clampedSlot],
              let sourceVertices = Q3MetalRenderer_GetEntityVertices(),
              let sourceIndices = Q3MetalRenderer_GetEntityIndices() else {
            resetEntityASCache()
            return nil
        }
        let vertexCount = Int(snapshot.entityVertexCount)
        let indexCount = Int(snapshot.entityIndexCount)
        guard vertexCount > 0, indexCount >= 3 else {
            resetEntityASCache()
            return nil
        }
        let topologySignature = entityASTopologyHash(indices: sourceIndices,
                                                     indexCount: indexCount,
                                                     vertexCount: vertexCount)
        let vertexSignature = entityASVertexHash(vertices: sourceVertices,
                                                 vertexCount: vertexCount,
                                                 topologyHash: topologySignature)

        let geomDesc = MTLAccelerationStructureTriangleGeometryDescriptor()
        geomDesc.vertexBuffer = vb
        geomDesc.vertexBufferOffset = 0
        geomDesc.vertexStride = MemoryLayout<GPUEntityVertex>.stride
        geomDesc.vertexFormat = .float3
        geomDesc.indexBuffer = ib
        geomDesc.indexBufferOffset = 0
        geomDesc.indexType = .uint32
        geomDesc.triangleCount = indexCount / 3
        geomDesc.opaque = true

        let asDesc = MTLPrimitiveAccelerationStructureDescriptor()
        asDesc.geometryDescriptors = [geomDesc]
        asDesc.usage = [.refit]
        let sizes = device.accelerationStructureSizes(descriptor: asDesc)
        let topologyChanged = entityASTopologySignature != topologySignature
        let vertexUnchanged = entityASVertexSignature == vertexSignature
        let needsNewAllocation = entityAccelerationStructure == nil || entityASSize < sizes.accelerationStructureSize
        if !needsNewAllocation,
           !topologyChanged,
           vertexUnchanged,
           entityAccelerationStructure != nil {
            perfFrame?.entityASSkipped = true
            entityASSkipLogCounter &+= 1
            if entityASSkipLogCounter == 1 || entityASSkipLogCounter % 120 == 0 {
                print("[RT] skipped entity AS rebuild: slot=\(entityASBufferSlot) vertices=\(vertexCount) indices=\(indexCount)")
            }
            return entityAccelerationStructure
        }
        if needsNewAllocation {
            entityAccelerationStructure = device.makeAccelerationStructure(size: sizes.accelerationStructureSize)
            entityAccelerationStructure?.label = "Q3.RT.entityAS"
            entityASSize = sizes.accelerationStructureSize
        }
        entityASDynamicFrameSerial &+= 1
        let canRefit = !needsNewAllocation &&
                       !topologyChanged &&
                       entityAccelerationStructure != nil &&
                       entityASDynamicFrameSerial % 2 == 0
        let scratchLength = canRefit ? sizes.refitScratchBufferSize : sizes.buildScratchBufferSize
        guard let accel = entityAccelerationStructure,
              let scratch = device.makeBuffer(length: max(1, scratchLength), options: .storageModePrivate),
              let enc = commandBuffer.makeAccelerationStructureCommandEncoder() else {
            return nil
        }
        scratch.label = canRefit ? "Q3.RT.entityAS.refitScratch" : "Q3.RT.entityAS.scratch"
        if canRefit {
            enc.label = "Q3.RT.refitEntityAS"
            if #available(iOS 16.0, macOS 13.0, tvOS 16.0, *) {
                enc.refit(sourceAccelerationStructure: accel,
                          descriptor: asDesc,
                          destinationAccelerationStructure: accel,
                          scratchBuffer: scratch,
                          scratchBufferOffset: 0,
                          options: .vertexData)
            } else {
                enc.refit(sourceAccelerationStructure: accel,
                          descriptor: asDesc,
                          destinationAccelerationStructure: accel,
                          scratchBuffer: scratch,
                          scratchBufferOffset: 0)
            }
            perfFrame?.entityASRefit = true
        } else {
            enc.label = "Q3.RT.buildEntityAS"
            enc.build(accelerationStructure: accel,
                      descriptor: asDesc,
                      scratchBuffer: scratch,
                      scratchBufferOffset: 0)
            perfFrame?.entityASBuilt = true
        }
        enc.endEncoding()
        entityASBufferSlot = clampedSlot
        entityASTopologySignature = topologySignature
        entityASVertexSignature = vertexSignature
        entityASLogCounter &+= 1
        if !canRefit && (entityASLogCounter == 1 || entityASLogCounter % 120 == 0) {
            print("[RT] built entity AS: slot=\(clampedSlot) vertices=\(vertexCount) indices=\(indexCount) tris=\(indexCount / 3) size=\(sizes.accelerationStructureSize)")
        }
        if canRefit {
            entityASRefitLogCounter &+= 1
            if entityASRefitLogCounter == 1 || entityASRefitLogCounter % 120 == 0 {
                print("[RT] refit entity AS: slot=\(clampedSlot) vertices=\(vertexCount) indices=\(indexCount) tris=\(indexCount / 3) size=\(sizes.accelerationStructureSize)")
            }
        }
        return accel
    }

    private struct RTEntityAlbedoBinding {
        var slot: UInt32
        var usesPBRAlbedo: Bool
    }

    @MainActor
    private func rtAlbedoSlotForEntityHandle(_ handle: UInt32, device: MTLDevice) -> RTEntityAlbedoBinding {
        let invalid = UInt32.max
        guard handle != 0 else { return RTEntityAlbedoBinding(slot: invalid, usesPBRAlbedo: false) }
        // Stage57: resolve authored entity PBR albedo while building the
        // per-frame primitive-material table, not in the RT shader. The C
        // bridge uses Stage44's cached handle/name material lookup, so this
        // is one O(1) probe per unique entity handle and zero per-hit walks.
        let pbrTexture = pbrAlbedoTexture(for: handle)
        if let existing = rtAlbedoHandles.firstIndex(of: handle) {
            return RTEntityAlbedoBinding(slot: UInt32(existing), usesPBRAlbedo: pbrTexture != nil)
        }
        guard let spare = rtAlbedoHandles.firstIndex(of: 0) else {
            return RTEntityAlbedoBinding(slot: invalid, usesPBRAlbedo: false)
        }
        rtAlbedoHandles[spare] = handle
        if pbrTexture == nil {
            _ = texture(for: handle, device: device)
        }
        return RTEntityAlbedoBinding(slot: UInt32(spare), usesPBRAlbedo: pbrTexture != nil)
    }

    @MainActor
    private func buildRTEntityPrimitiveMaterials(device: MTLDevice,
                                                 active: Bool) -> MTLBuffer? {
        guard active,
              let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee,
              let drawsPtr = Q3MetalRenderer_GetEntityDrawCommands() else {
            rtEntityPrimitiveMaterialBuffer = nil
            return nil
        }
        let entityIndexCount = Int(snapshot.entityIndexCount)
        let entityDrawCount = Int(snapshot.entityCommandCount)
        let primitiveCount = entityIndexCount / 3
        guard primitiveCount > 0, entityDrawCount > 0 else {
            rtEntityPrimitiveMaterialBuffer = nil
            return nil
        }
        let bufferLength = primitiveCount * MemoryLayout<RTEntityPrimitiveMaterial>.stride
        guard let buffer = device.makeBuffer(length: max(1, bufferLength), options: .storageModeShared) else {
            rtEntityPrimitiveMaterialBuffer = nil
            return nil
        }
        buffer.label = "Q3.RT.entityPrimitiveMaterials"
        let invalid = UInt32.max
        let invalidMaterial = RTEntityPrimitiveMaterial(
            albedoSlot: invalid,
            flags: 0,
            _pad0: 0,
            _pad1: 0,
            color: SIMD4<Float>(1, 1, 1, 1),
            params: SIMD4<Float>(0, 0, 0, 0))
        let materials = buffer.contents().bindMemory(to: RTEntityPrimitiveMaterial.self,
                                                      capacity: primitiveCount)
        for i in 0..<primitiveCount {
            materials[i] = invalidMaterial
        }

        let draws = UnsafeBufferPointer(start: drawsPtr, count: entityDrawCount)
        let additiveBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE)
        let additiveFullBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ADDITIVE_FULL)
        let alphaBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ALPHA)
        let filterBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_FILTER)
        let subtractBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_SUBTRACT)
        let thirdPersonBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_THIRD_PERSON)
        let aTestGT0Bit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_ATEST_GT0)
        let tcGenEnvBit = UInt32(Q3_METAL_ENTITY_DRAWFLAG_TCGEN_ENV)
        var assignedTriangles = 0
        var assignedHandles = Set<UInt32>()
        var assignedPBRTriangles = 0
        var assignedPBRHandles = Set<UInt32>()
        assignedHandles.reserveCapacity(min(entityDrawCount, 64))
        assignedPBRHandles.reserveCapacity(min(entityDrawCount, 64))

        // Build independent caster data first. Additive reflection layers must
        // not overwrite a base mesh's shadow alpha or turn glows into blockers.
        var shadowTriangles = 0
        if Q3_RTEntityShadows() != 0 {
            let excluded = additiveBit | additiveFullBit | filterBit | subtractBit |
                UInt32(Q3_METAL_ENTITY_DRAWFLAG_DEPTHHACK) | UInt32(Q3_METAL_ENTITY_DRAWFLAG_SCENE_POLY)
            for draw in draws where draw.indexCount >= 3 {
                guard (draw.flags & UInt32(Q3_METAL_ENTITY_DRAWFLAG_SHADOW_CASTER)) != 0,
                      (draw.flags & excluded) == 0 else { continue }
                var info = Q3MetalTextureInfo()
                var threshold: Float = 0
                if Q3MetalRenderer_GetTextureInfo(draw.textureHandle, &info) == 1 {
                    threshold = Self.alphaTestThreshold(for: info.alphaFunc)
                }
                if (draw.flags & aTestGT0Bit) != 0 && threshold == 0 { threshold = 0.004 }
                if (draw.flags & alphaBit) != 0 && threshold == 0 { continue }
                let first = Int(draw.firstIndex / 3)
                let end = min(primitiveCount, first + Int(draw.indexCount / 3))
                guard first >= 0, first < end else { continue }
                let slot = threshold == 0 ? invalid : rtAlbedoSlotForEntityHandle(draw.textureHandle, device: device).slot
                // Without the cutout texture, skip rather than cast an opaque card.
                if threshold != 0 && slot == invalid { continue }
                let shadow = SIMD4<Float>(slot == invalid ? -1 : Float(slot), threshold, 1,
                    (draw.flags & UInt32(Q3_METAL_ENTITY_DRAWFLAG_CLAMPMAP)) != 0 ? 1 : 0)
                for tri in first..<end where materials[tri].shadow.z == 0 {
                    materials[tri].shadow = shadow
                    shadowTriangles += 1
                }
            }
        }

        for draw in draws where draw.indexCount >= 3 {
            if (draw.flags & thirdPersonBit) != 0 { continue }
            let isAdditive = (draw.flags & additiveBit) != 0
            let isAdditiveFull = (draw.flags & additiveFullBit) != 0
            let isAlpha = (draw.flags & alphaBit) != 0
            let isFilter = (draw.flags & filterBit) != 0
            let isSubtract = (draw.flags & subtractBit) != 0
            if isFilter || isSubtract { continue }
            var info = Q3MetalTextureInfo()
            var alphaThreshold: Float = 0
            if Q3MetalRenderer_GetTextureInfo(draw.textureHandle, &info) == 1 {
                alphaThreshold = Self.alphaTestThreshold(for: info.alphaFunc)
            }
            if (draw.flags & aTestGT0Bit) != 0 && alphaThreshold == 0 {
                alphaThreshold = 0.004
            }
            if isAlpha && alphaThreshold == 0 { continue }
            let triFirst = Int(draw.firstIndex / 3)
            let triCount = Int(draw.indexCount / 3)
            guard triFirst >= 0, triCount > 0, triFirst < primitiveCount else { continue }
            let triEnd = min(primitiveCount, triFirst + triCount)
            let binding = rtAlbedoSlotForEntityHandle(draw.textureHandle, device: device)
            let slot = binding.slot
            var flags: UInt32 = 1
            if slot != invalid { flags |= 2 }
            if (draw.flags & tcGenEnvBit) != 0 { flags |= 4 }
            if binding.usesPBRAlbedo { flags |= 8 }
            let blendMode: UInt32 = isAdditiveFull ? 5 : (isAdditive ? 1 : (isAlpha ? 2 : 0))
            let ec = draw.entityColor
            let material = RTEntityPrimitiveMaterial(
                albedoSlot: slot,
                flags: flags,
                _pad0: 0,
                _pad1: 0,
                color: SIMD4<Float>(ec.0, ec.1, ec.2, ec.3),
                params: SIMD4<Float>(alphaThreshold, Float(blendMode), binding.usesPBRAlbedo ? 1 : 0, 0))
            for tri in triFirst..<triEnd {
                let shadow = materials[tri].shadow
                materials[tri] = material
                materials[tri].shadow = shadow
            }
            assignedTriangles += triEnd - triFirst
            if draw.textureHandle != 0 { assignedHandles.insert(draw.textureHandle) }
            if binding.usesPBRAlbedo {
                assignedPBRTriangles += triEnd - triFirst
                assignedPBRHandles.insert(draw.textureHandle)
            }
        }

        rtEntityPrimitiveMaterialBuffer = buffer
        rtEntityReflectionMaterialLogCounter &+= 1
        if rtEntityReflectionMaterialLogCounter == 1 || rtEntityReflectionMaterialLogCounter % 120 == 0 {
            print("[RT] entity reflection materials tris=\(assignedTriangles)/\(primitiveCount) handles=\(assignedHandles.count) shadowTris=\(shadowTriangles) pbrAlbedoTris=\(assignedPBRTriangles) pbrHandles=\(assignedPBRHandles.count)")
        }
        return assignedTriangles > 0 || shadowTriangles > 0 ? buffer : nil
    }

    // Refit inputs are immutable per frame: command buffers retain both the
    // current and previous attribute buffers until GPU consumers finish.
    private func deformedRTWorldVertices(device: MTLDevice, time: Float) -> MTLBuffer? {
        guard let source = worldVertexBuffer else { return nil }
        guard !rtWorldBulges.isEmpty || !rtWaterWaves.isEmpty else { return source }
        guard let buffer = device.makeBuffer(bytes: source.contents(), length: source.length,
                                              options: .storageModeShared) else { return nil }
        buffer.label = "Q3.RT.worldVertices.deformed"
        let vertices = buffer.contents().bindMemory(to: GPUWorldVertex.self,
                                                     capacity: source.length / MemoryLayout<GPUWorldVertex>.stride)
        for (index, wave) in rtWaterWaves {
            let normal = vertices[index].normal
            let length = simd_length(normal)
            if length > 1e-4 {
                let p = vertices[index].position
                let phase = (p.x + p.y + p.z) / wave.divisor + wave.phase + time * wave.frequency
                vertices[index].position += (normal / length) * (wave.base + wave.amplitude * sin(phase * 2 * .pi))
            }
        }
        for (index, bulge) in rtWorldBulges {
            let normal = vertices[index].normal
            let normalLength = simd_length(normal)
            if normalLength > 1e-4 {
                let phase = vertices[index].texCoord.x * bulge.x + time * bulge.z
                vertices[index].position += (normal / normalLength) * (sin(phase) * bulge.y)
            }
        }
        return buffer
    }

    private func rtWorldGeometryDescriptor(vertices: MTLBuffer, indices: MTLBuffer,
                                            indexCount: Int) -> MTLPrimitiveAccelerationStructureDescriptor {
        let geometry = MTLAccelerationStructureTriangleGeometryDescriptor()
        geometry.vertexBuffer = vertices
        geometry.vertexStride = MemoryLayout<GPUWorldVertex>.stride
        geometry.vertexFormat = .float3
        geometry.indexBuffer = indices
        geometry.indexType = .uint32
        geometry.triangleCount = indexCount / 3
        geometry.opaque = true
        let descriptor = MTLPrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [geometry]
        if !rtWorldBulges.isEmpty || !rtWaterWaves.isEmpty { descriptor.usage = .refit }
        return descriptor
    }

    private func refitRTWorldGeometry(device: MTLDevice, commandBuffer: MTLCommandBuffer,
                                        accelerationStructure: MTLAccelerationStructure) -> Bool {
        guard !rtWorldBulges.isEmpty || !rtWaterWaves.isEmpty else { return true }
        let time = Q3MetalRenderer_GetFrameSnapshot()?.pointee.shaderTime ?? 0
        guard rtWorldGeometryTime != time else {
            // A repeated snapshot (including a frozen demo) has no new
            // deformation motion relative to the last rendered frame.
            rtPreviousWorldVertexBuffer = rtASVertexBuffer
            return true
        }
        guard let indices = rtASIndexBuffer,
              let vertices = deformedRTWorldVertices(device: device, time: time) else { return false }
        let descriptor = rtWorldGeometryDescriptor(vertices: vertices, indices: indices,
                                                    indexCount: Int(Q3MetalRenderer_GetWorldIndexCount()))
        let sizes = device.accelerationStructureSizes(descriptor: descriptor)
        guard let scratch = device.makeBuffer(length: max(sizes.refitScratchBufferSize, 1),
                                               options: .storageModePrivate),
              let encoder = commandBuffer.makeAccelerationStructureCommandEncoder() else { return false }
        scratch.label = "Q3.RT.worldAS.refitScratch"
        encoder.label = "Q3.RT.refitWorldBulge"
        encoder.refit(sourceAccelerationStructure: accelerationStructure,
                      descriptor: descriptor,
                      destinationAccelerationStructure: accelerationStructure,
                      scratchBuffer: scratch, scratchBufferOffset: 0, options: .vertexData)
        encoder.endEncoding()
        rtPreviousWorldVertexBuffer = rtASVertexBuffer
        rtASVertexBuffer = vertices
        rtWorldGeometryTime = time
        return true
    }

    @MainActor
    func buildWorldAccelerationStructure(device: MTLDevice) -> MTLAccelerationStructure? {
        guard device.supportsRaytracing, Q3MetalRenderer_IsWorldLoaded() != 0 else { return nil }
        guard let snapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee,
              uploadWorldBuffers(device: device, generation: snapshot.worldGeneration) != nil,
              cachedWorldGeneration == snapshot.worldGeneration,
              let ib = worldIndexBuffer else { return nil }
        let vertexCount = Int(snapshot.worldVertexCount)
        let indexCount = Int(snapshot.worldIndexCount)
        guard ib.length >= indexCount * MemoryLayout<UInt32>.stride else {
            print("[RT] AS build skipped: stale world index buffer generation=\(snapshot.worldGeneration) indices=\(indexCount) bytes=\(ib.length)")
            worldASBuilt = false
            worldASGeneration = 0
            return nil
        }
        guard vertexCount > 0, indexCount >= 3, let src = Q3MetalRenderer_GetWorldVertices() else { return nil }

        // Fog-only carriers shade raster depth; they are not opaque surfaces.
        // Keep triangle numbering stable for material lookups by degenerating
        // only carriers with no non-fog surface sharing their index range.
        guard let sourceIndices = Q3MetalRenderer_GetWorldIndices(),
              let allDraws = Q3MetalRenderer_GetWorldAllDrawCommands() else { return nil }
        _ = src
        var rayIndices = Array(UnsafeBufferPointer(start: sourceIndices, count: indexCount))
        var surfaceOwned = [Bool](repeating: false, count: indexCount / 3)
        var fogOwned = surfaceOwned
        var inlineOwned = surfaceOwned
        rtWorldBulges.removeAll(keepingCapacity: true)
        rtWaterWaves.removeAll(keepingCapacity: true)
        let fogOnly = UInt32(Q3_METAL_WORLD_DRAWFLAG_FOG_ONLY)
        for draw in UnsafeBufferPointer(start: allDraws, count: Int(Q3MetalRenderer_GetWorldAllDrawCommandCount())) {
            let first = Int(draw.firstIndex)
            let end = min(first + Int(draw.indexCount), indexCount)
            guard first >= 0, first < end else { continue }
            if (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_INLINE_MODEL)) != 0 {
                for tri in (first / 3)..<(end / 3) { inlineOwned[tri] = true }
                continue
            }
            let isFog = (draw.flags & fogOnly) != 0
            for tri in (first / 3)..<(end / 3) {
                if isFog { fogOwned[tri] = true } else { surfaceOwned[tri] = true }
            }
            guard !isFog else { continue }
            for stageIndex in 0..<min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES)) {
                let stage = Self.worldStage(draw, stageIndex)
                if rtWaterEnabled && (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_RT_RASTER_WATER)) != 0 && stage.deformWaveFunc == 1 {
                    let wave = RTWaterWave(divisor: max(stage.deformWaveDiv, 1e-4), base: stage.deformWaveBase,
                                           amplitude: stage.deformWaveAmp, phase: stage.deformWavePhase, frequency: stage.deformWaveFreq)
                    for offset in first..<end {
                        let vertex = Int(sourceIndices[offset])
                        if vertex < vertexCount { rtWaterWaves[vertex] = wave }
                    }
                }
                guard stage.deformBulgeWidth != 0 || stage.deformBulgeHeight != 0 else { continue }
                let bulge = SIMD3<Float>(stage.deformBulgeWidth, stage.deformBulgeHeight, stage.deformBulgeSpeed)
                for offset in first..<end {
                    let vertex = Int(sourceIndices[offset])
                    if vertex < vertexCount { rtWorldBulges[vertex] = bulge }
                }
                break
            }
        }
        var removed = 0
        var removedInline = 0
        for tri in 0..<(indexCount / 3) where inlineOwned[tri] || (fogOwned[tri] && !surfaceOwned[tri]) {
            rayIndices[tri * 3 + 1] = rayIndices[tri * 3]
            rayIndices[tri * 3 + 2] = rayIndices[tri * 3]
            if inlineOwned[tri] { removedInline += 1 } else { removed += 1 }
        }
        guard let rayIndexBuffer = device.makeBuffer(bytes: rayIndices,
                                                      length: indexCount * MemoryLayout<UInt32>.stride,
                                                      options: .storageModeShared),
              let vertices = deformedRTWorldVertices(device: device, time: snapshot.shaderTime) else { return nil }
        rayIndexBuffer.label = "Q3.RT.worldIndices.staticSurfaces"
        rtWorldGeometryTime = snapshot.shaderTime
        rtPreviousWorldVertexBuffer = vertices
        print("[RT-GEOMETRY] fogCarrierTriangles=\(removed) inlineModelTriangles=\(removedInline) bulgeVertices=\(rtWorldBulges.count) time=\(snapshot.shaderTime)")
        buildRTPrimitiveMaterials(device: device, primitiveCount: indexCount / 3)
        let asDesc = rtWorldGeometryDescriptor(vertices: vertices, indices: rayIndexBuffer, indexCount: indexCount)
        let sizes = device.accelerationStructureSizes(descriptor: asDesc)
        guard let scratch = device.makeBuffer(length: sizes.buildScratchBufferSize, options: .storageModePrivate),
              let accel = device.makeAccelerationStructure(size: sizes.accelerationStructureSize),
              let queue = commandQueue,
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeAccelerationStructureCommandEncoder() else {
            print("[RT] AS build allocation failed"); return nil
        }
        accel.label = "Q3.RT.worldAS"
        scratch.label = "Q3.RT.worldAS.scratch"
        enc.label = "Q3.RT.buildWorldAS"
        enc.build(accelerationStructure: accel, descriptor: asDesc, scratchBuffer: scratch, scratchBufferOffset: 0)
        enc.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        if let err = cb.error { print("[RT] AS build failed: \(err)"); return nil }
        rtASPositionBuffer = nil
        rtASVertexBuffer = vertices
        rtASIndexBuffer = rayIndexBuffer
        rtLastMaterialSignature = rtWorldMaterialSignature(worldGeneration: snapshot.worldGeneration)
        rtPrimitiveMaterialBufferCache.removeAll(keepingCapacity: true)
        rtMaterialRotatingA = nil
        rtMaterialRotatingB = nil
        rtMaterialRotatingLength = 0
        rtEmissiveLightCache.removeAll(keepingCapacity: true)
        clearRTAnimatedMaterialCache()
        cacheRTAnimatedMaterialState(signature: rtLastMaterialSignature)
        rtLastAnimatedMaterialGeneration = Q3MetalRenderer_GetAnimatedMaterialGeneration()
        if !rtHasClassicAnimMapMaterials, rtLastMaterialSignature != 0, let buf = rtPrimitiveMaterialBuffer {
            rtPrimitiveMaterialBufferCache[rtLastMaterialSignature] = buf
            rtEmissiveLightCache[rtLastMaterialSignature] = RTEmissiveLightCache(
                lights: rtEmissiveLightsCPU,
                candidateCount: rtEmissiveLightCandidateCount,
                droppedCount: rtEmissiveLightDroppedCount,
                mapName: currentRTMapName())
        }
        print("[RT] built world AS: vertices=\(vertexCount) indices=\(indexCount) tris=\(indexCount / 3) size=\(sizes.accelerationStructureSize)")
        return accel
    }

    @MainActor
    private func ensureRTTextures(device: MTLDevice,
                                  traceWidth: Int,
                                  traceHeight: Int,
                                  compositeWidth: Int,
                                  compositeHeight: Int,
                                  pixelFormat: MTLPixelFormat,
                                  denoiseEnabled: Bool) -> Bool {
        let tw = max(traceWidth, 1), th = max(traceHeight, 1)
        let cw = max(compositeWidth, 1), ch = max(compositeHeight, 1)
        let rtPixelFormat: MTLPixelFormat = (Q3_RTHDR() != 0) ? .rgba16Float : .rgba8Unorm
        /* Q3.RT.denoised exists purely as the MetalFX TemporalDenoisedScaler
         * output. The legacy accumulate path never reads it, and Catalyst
         * always takes that path (see the "[RT-DENOISE] Catalyst MetalFX
         * backend disabled ... using legacy path" log), so skip the
         * composite-resolution allocation when MetalFX denoise is not the
         * active mode. */
        if !denoiseEnabled {
            rtDenoisedTexture = nil
        }
        let denoisedTextureReady = !denoiseEnabled || rtDenoisedTexture != nil
        if rtTexture != nil && rtAccumTexture != nil && rtHistoryTexture != nil && denoisedTextureReady &&
            rtCompositeTexture != nil &&
            rtGNormalTexture != nil && rtGDepthTexture != nil && rtGAlbedoTexture != nil &&
            rtGRoughnessTexture != nil && rtDenoiseMaskTexture != nil && rtReactiveMaskTexture != nil && rtMotionTexture != nil &&
            rtTextureSize.width == tw && rtTextureSize.height == th &&
            rtCompositeTextureSize.width == cw && rtCompositeTextureSize.height == ch &&
            rtTexturePixelFormat == rtPixelFormat {
            return true
        }
        let rtDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: rtPixelFormat, width: tw, height: th, mipmapped: false)
        rtDesc.usage = [.shaderRead, .shaderWrite]; rtDesc.storageMode = .private
        let compDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: cw, height: ch, mipmapped: false)
        compDesc.usage = [.shaderRead, .shaderWrite]; compDesc.storageMode = .private
        let denoisedDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: rtPixelFormat, width: cw, height: ch, mipmapped: false)
        denoisedDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]; denoisedDesc.storageMode = .private
        let gNormalDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: tw, height: th, mipmapped: false)
        gNormalDesc.usage = [.shaderRead, .shaderWrite]; gNormalDesc.storageMode = .private
        let gDepthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: tw, height: th, mipmapped: false)
        gDepthDesc.usage = [.shaderRead, .shaderWrite]; gDepthDesc.storageMode = .private
        let gAlbedoDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: tw, height: th, mipmapped: false)
        gAlbedoDesc.usage = [.shaderRead, .shaderWrite]; gAlbedoDesc.storageMode = .private
        let gRoughnessDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: tw, height: th, mipmapped: false)
        gRoughnessDesc.usage = [.shaderRead, .shaderWrite]; gRoughnessDesc.storageMode = .private
        let denoiseMaskDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: tw, height: th, mipmapped: false)
        denoiseMaskDesc.usage = [.shaderRead, .shaderWrite]; denoiseMaskDesc.storageMode = .private
        let motionDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: tw, height: th, mipmapped: false)
        motionDesc.usage = [.shaderRead, .shaderWrite]; motionDesc.storageMode = .private
        rtTexture = device.makeTexture(descriptor: rtDesc)
        rtAccumTexture = device.makeTexture(descriptor: rtDesc)
        rtHistoryTexture = device.makeTexture(descriptor: rtDesc)
        rtDenoisedTexture = denoiseEnabled ? device.makeTexture(descriptor: denoisedDesc) : nil
        rtCompositeTexture = device.makeTexture(descriptor: compDesc)
        rtGNormalTexture = device.makeTexture(descriptor: gNormalDesc)
        rtGDepthTexture = device.makeTexture(descriptor: gDepthDesc)
        rtGAlbedoTexture = device.makeTexture(descriptor: gAlbedoDesc)
        rtGRoughnessTexture = device.makeTexture(descriptor: gRoughnessDesc)
        rtDenoiseMaskTexture = device.makeTexture(descriptor: denoiseMaskDesc)
        rtReactiveMaskTexture = device.makeTexture(descriptor: denoiseMaskDesc)
        rtMotionTexture = device.makeTexture(descriptor: motionDesc)
        rtTexture?.label = "Q3.RT.output.halfres"
        rtAccumTexture?.label = "Q3.RT.accum.halfres"
        rtHistoryTexture?.label = "Q3.RT.history.halfres"
        rtDenoisedTexture?.label = "Q3.RT.denoised"
        rtCompositeTexture?.label = "Q3.RT.composite"
        rtGNormalTexture?.label = "Q3.RT.gbuffer.normal"
        rtGDepthTexture?.label = "Q3.RT.gbuffer.depth"
        rtGAlbedoTexture?.label = "Q3.RT.gbuffer.albedo"
        rtGRoughnessTexture?.label = "Q3.RT.gbuffer.roughness"
        rtDenoiseMaskTexture?.label = "Q3.RT.denoise.mask"
        rtReactiveMaskTexture?.label = "Q3.RT.reactive.mask"
        rtMotionTexture?.label = "Q3.RT.gbuffer.motion"
        rtTextureSize = MTLSize(width: tw, height: th, depth: 1)
        rtCompositeTextureSize = MTLSize(width: cw, height: ch, depth: 1)
        rtTexturePixelFormat = rtPixelFormat
        rtHistoryValid = false
        rtPrevViewProjection = nil
        rtTemporalDenoisedScalerKey = (0, 0, 0, 0, .invalid)
        rtTemporalDenoisedScaler4Key = (0, 0, 0, 0, .invalid)
        frameInterpolatorKey = (0, 0, 0, 0, .invalid)
        frameInterpolator4Key = (0, 0, 0, 0, .invalid)
        #if canImport(MetalFX) && !os(visionOS)
        rtTemporalDenoisedScaler = nil
        rtTemporalDenoisedScaler4 = nil
        frameInterpolator = nil
        frameInterpolator4 = nil
        #endif
        resetFrameInterpolationHistory(reason: "rt-texture-resize")
        rtGBufferPrevCurrentLogPrinted = false
        print("[RT] textures trace=\(tw)x\(th) format=\(rtPixelFormat) composite=\(cw)x\(ch) denoised=\(cw)x\(ch) history=reset")
        if !rtGBufferReadyLogPrinted {
            print("[Q3-GBUFFER] ready trace=\(tw)x\(th) mv=rg16Float depth=r32Float roughness=r16Float denoiseMask=r8Unorm")
            rtGBufferReadyLogPrinted = true
        }
        return rtTexture != nil && rtAccumTexture != nil && rtHistoryTexture != nil && denoisedTextureReady &&
            rtCompositeTexture != nil &&
            rtGNormalTexture != nil && rtGDepthTexture != nil && rtGAlbedoTexture != nil &&
            rtGRoughnessTexture != nil && rtDenoiseMaskTexture != nil &&
            rtReactiveMaskTexture != nil && rtMotionTexture != nil
    }

    #if canImport(MetalFX) && !os(visionOS)
    @MainActor
    /// Descriptor configuration shared by both RT denoiser backends. MTLFX
    /// and MTL4FX temporal denoised scalers are built from the same
    /// MTLFXTemporalDenoisedScalerDescriptor; only the factory method
    /// differs (`makeTemporalDenoisedScaler(device:)` vs
    /// `makeTemporalDenoisedScaler(device:compiler:)`).
    private func configureRTDenoiseDescriptor(_ desc: MTLFXTemporalDenoisedScalerDescriptor,
                                              inputW: Int,
                                              inputH: Int,
                                              outputW: Int,
                                              outputH: Int,
                                              colorFormat: MTLPixelFormat) {
        desc.colorTextureFormat = colorFormat
        desc.depthTextureFormat = .r32Float
        desc.motionTextureFormat = .rg16Float
        desc.diffuseAlbedoTextureFormat = .rgba16Float
        desc.specularAlbedoTextureFormat = .rgba16Float
        desc.normalTextureFormat = .rgba16Float
        desc.roughnessTextureFormat = .r16Float
        desc.isSpecularHitDistanceTextureEnabled = false
        desc.specularHitDistanceTextureFormat = .r16Float
        #if targetEnvironment(macCatalyst)
        // The Catalyst MetalFX/ANE backend is also unstable when the
        // optional strength-mask plane is present on the same denoise
        // sessions that trip the ANERegion/assertion path. The mask only
        // gates RT entity/non-world pixels; Catalyst keeps preserved
        // raster entities composited after RT, so leave the required
        // color/depth/motion/albedo/normal/roughness guides intact and
        // omit this optional plane here. iOS/device keeps the original
        // Stage-18 mask behavior.
        desc.isDenoiseStrengthMaskTextureEnabled = false
        #else
        desc.isDenoiseStrengthMaskTextureEnabled = true
        #endif
        desc.denoiseStrengthMaskTextureFormat = .r8Unorm
        desc.isTransparencyOverlayTextureEnabled = false
        desc.transparencyOverlayTextureFormat = .rgba16Float
        desc.isReactiveMaskTextureEnabled = rtReactiveFXEnabled
        desc.reactiveMaskTextureFormat = .r8Unorm
        desc.outputTextureFormat = colorFormat
        desc.inputWidth = inputW
        desc.inputHeight = inputH
        desc.outputWidth = outputW
        desc.outputHeight = outputH
        /* The output texture carries .renderTarget because MetalFX reports
         * outputTextureUsage=7 (shaderRead|shaderWrite|renderTarget).
         * Synchronous initialization alone did not prevent the Catalyst
         * assertions, so leave initialization on the default async path
         * and synchronize the live resources with scaler.fence instead. */
        desc.requiresSynchronousInitialization = false
        desc.isAutoExposureEnabled = false
    }

    @MainActor
    private func ensureRTTemporalDenoisedScaler(device: MTLDevice,
                                                inputW: Int,
                                                inputH: Int,
                                                outputW: Int,
                                                outputH: Int,
                                                colorFormat: MTLPixelFormat) -> MTLFXTemporalDenoisedScaler? {
        guard colorFormat == .rgba16Float else {
            if !rtDenoiseFallbackLogPrinted {
                print("[RT-DENOISE] MetalFX disabled: requires HDR rgba16Float RT input, got \(colorFormat)")
                rtDenoiseFallbackLogPrinted = true
            }
            return nil
        }
        let key = (inputW, inputH, outputW, outputH, colorFormat)
        if let rtTemporalDenoisedScaler, rtTemporalDenoisedScalerKey == key {
            return rtTemporalDenoisedScaler
        }
        guard #available(iOS 26.0, macOS 26.0, *) else {
            if !rtDenoiseFallbackLogPrinted {
                print("[RT-DENOISE] MetalFX TemporalDenoisedScaler unavailable on this OS")
                rtDenoiseFallbackLogPrinted = true
            }
            return nil
        }
        let desc = MTLFXTemporalDenoisedScalerDescriptor()
        configureRTDenoiseDescriptor(desc, inputW: inputW, inputH: inputH, outputW: outputW, outputH: outputH, colorFormat: colorFormat)
        guard let scaler = desc.makeTemporalDenoisedScaler(device: device) else {
            if !rtDenoiseFallbackLogPrinted {
                print("[RT-DENOISE] MetalFX makeTemporalDenoisedScaler returned nil input=\(inputW)x\(inputH) output=\(outputW)x\(outputH)")
                rtDenoiseFallbackLogPrinted = true
            }
            return nil
        }
        rtTemporalDenoisedScaler = scaler
        rtTemporalDenoisedScalerKey = key
        rtDenoiseFallbackLogPrinted = false
        metal4LogBackend("denoiser", "metalfx", "mtl4fx-not-selected input=\(inputW)x\(inputH) output=\(outputW)x\(outputH)")
        if !rtDenoiseBackendLogPrinted {
            #if targetEnvironment(macCatalyst)
            let maskMode = "disabled-catalyst"
            #else
            let maskMode = "r8Unorm"
            #endif
            print("[RT-DENOISE] MetalFX TemporalDenoisedScaler ready input=\(inputW)x\(inputH) output=\(outputW)x\(outputH) motion=rg16Float depth=r32Float normal=rgba16Float roughness=r16Float mask=\(maskMode)")
            rtDenoiseBackendLogPrinted = true
        }
        return scaler
    }

    /// MTL4FX RT denoiser, preferred on iOS 27 / macOS 27. Returns nil —
    /// after logging one `[Q3-METALFX4] denoiser fallback:` line — whenever
    /// the MTL4 backend cannot host the effect, so the caller drops to the
    /// iOS 26 MTLFX scaler (or, on Catalyst, to the Stage54 legacy path).
    /// The MTL4 command path is verified here rather than at encode time so
    /// a failure can still fall back cleanly.
    @MainActor
    private func ensureRTTemporalDenoisedScaler4(device: MTLDevice,
                                                 inputW: Int,
                                                 inputH: Int,
                                                 outputW: Int,
                                                 outputH: Int,
                                                 colorFormat: MTLPixelFormat) -> MTL4FXTemporalDenoisedScaler? {
        guard metal4Available() else { return nil }
        guard colorFormat == .rgba16Float else {
            metal4LogFallback("denoiser", "requires-rgba16Float-got-\(colorFormat)")
            return nil
        }
        if metal4CommandPathFailed {
            /* The MTL4 command path is unusable for the rest of this
             * session. Release any cached MTL4FX scaler so the caller drops
             * to the iOS26 MTLFX scaler (legacy on Catalyst) instead of
             * degrading permanently. */
            rtTemporalDenoisedScaler4 = nil
            rtTemporalDenoisedScaler4Key = (0, 0, 0, 0, .invalid)
            return nil
        }
        let key = (inputW, inputH, outputW, outputH, colorFormat)
        if let rtTemporalDenoisedScaler4, rtTemporalDenoisedScaler4Key == key {
            return rtTemporalDenoisedScaler4
        }
        guard MTLFXTemporalDenoisedScalerDescriptor.supportsDevice(device) else {
            metal4LogFallback("denoiser", "device-unsupported")
            return nil
        }
        guard ensureMetal4CommandPath(device: device, effect: "denoiser"),
              let compiler = ensureMetal4Compiler(device: device, effect: "denoiser") else { return nil }
        let desc = MTLFXTemporalDenoisedScalerDescriptor()
        configureRTDenoiseDescriptor(desc, inputW: inputW, inputH: inputH, outputW: outputW, outputH: outputH, colorFormat: colorFormat)
        guard let scaler = desc.makeTemporalDenoisedScaler(device: device, compiler: compiler) else {
            metal4LogFallback("denoiser", "makeTemporalDenoisedScaler-nil")
            return nil
        }
        rtTemporalDenoisedScaler4 = scaler
        rtTemporalDenoisedScaler4Key = key
        #if targetEnvironment(macCatalyst)
        let maskMode = "disabled-catalyst"
        #else
        let maskMode = "r8Unorm"
        #endif
        metal4LogBackend("denoiser", "mtl4fx", "device-supported input=\(inputW)x\(inputH) output=\(outputW)x\(outputH) mask=\(maskMode)")
        return scaler
    }

    /// Per-frame denoiser input binding, shared by both backends through
    /// MTLFXTemporalDenoisedScalerBase. Callers set `fence` separately: it
    /// only applies to the MTLFX backend (see encodeRTDenoise).
    @MainActor
    private func applyRTDenoiseInputs(_ scaler: MTLFXTemporalDenoisedScalerBase,
                                      rtTex: MTLTexture,
                                      gDepthTex: MTLTexture,
                                      gNormalTex: MTLTexture,
                                      gAlbedoTex: MTLTexture,
                                      gRoughnessTex: MTLTexture,
                                      denoiseMaskTex: MTLTexture,
                                      motionTex: MTLTexture,
                                      denoisedTex: MTLTexture,
                                      jitter: SIMD2<Float>,
                                      traceW: Int,
                                      traceH: Int,
                                      resetHistory: Bool,
                                      viewProj: simd_float4x4) {
        scaler.colorTexture = rtTex
        scaler.depthTexture = gDepthTex
        scaler.motionTexture = motionTex
        scaler.diffuseAlbedoTexture = gAlbedoTex
        // Specular albedo is not exported as a separate Stage 17 target.
        // Reuse the clean albedo guide rather than allocating a noisy
        // placeholder; roughness still provides the specular edge hint.
        scaler.specularAlbedoTexture = gAlbedoTex
        scaler.normalTexture = gNormalTex
        scaler.roughnessTexture = gRoughnessTex
        scaler.specularHitDistanceTexture = nil
        #if targetEnvironment(macCatalyst)
        scaler.denoiseStrengthMaskTexture = nil
        #else
        scaler.denoiseStrengthMaskTexture = denoiseMaskTex
        #endif
        scaler.transparencyOverlayTexture = nil
        scaler.outputTexture = denoisedTex
        scaler.exposureTexture = nil
        scaler.preExposure = 1.0
        scaler.reactiveMaskTexture = rtReactiveFXEnabled ? rtReactiveMaskTexture : nil
        scaler.jitterOffsetX = jitter.x * Float(max(traceW, 1))
        scaler.jitterOffsetY = jitter.y * Float(max(traceH, 1))
        // Stage 17 MV is UV-space cur-prev. MetalFX wants a vector
        // from current pixel to the previous-frame pixel in pixel
        // units, so multiply by -resolution.
        scaler.motionVectorScaleX = -Float(max(traceW, 1))
        scaler.motionVectorScaleY = -Float(max(traceH, 1))
        scaler.shouldResetHistory = resetHistory
        scaler.isDepthReversed = false
        scaler.worldToViewMatrix = matrix_identity_float4x4
        scaler.viewToClipMatrix = viewProj
    }
    #endif

    @MainActor
    private func ensureRTDenoiseFence(device: MTLDevice) -> MTLFence? {
        if let rtDenoiseFence { return rtDenoiseFence }
        let fence = device.makeFence()
        fence?.label = "Q3.RT.denoise.fence"
        rtDenoiseFence = fence
        return fence
    }

    @MainActor
    private func ensureRTWhiteTexture(device: MTLDevice) -> MTLTexture? {
        if let rtWhiteTexture { return rtWhiteTexture }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        var pixel: UInt32 = 0xffffffff
        withUnsafeBytes(of: &pixel) { bytes in
            tex.replace(region: MTLRegionMake2D(0, 0, 1, 1),
                        mipmapLevel: 0,
                        withBytes: bytes.baseAddress!,
                        bytesPerRow: 4)
        }
        tex.label = "Q3.RT.whiteFallback"
        rtWhiteTexture = tex
        return tex
    }

    @MainActor
    private func ensurePBRMissingTexture(device: MTLDevice) -> MTLTexture? {
        if let pbrMissingTexture { return pbrMissingTexture }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                            width: 1,
                                                            height: 1,
                                                            mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let pixel: [UInt8] = [255, 0, 255, 255] // magenta = missing PBR
        pixel.withUnsafeBytes { bytes in
            tex.replace(region: MTLRegionMake2D(0, 0, 1, 1),
                        mipmapLevel: 0,
                        withBytes: bytes.baseAddress!,
                        bytesPerRow: 4)
        }
        tex.label = "Q3.PBR.missing.magenta"
        pbrMissingTexture = tex
        return tex
    }

    func textureNameForLog(_ handle: UInt32) -> String {
        Q3MetalRenderer_GetTextureName(handle).map { String(cString: $0) } ?? "unknown"
    }

    func shouldPreferClassicTextureForAlphaFX(_ textureName: String, isEntity: Bool) -> Bool {
        let raw = textureName.lowercased()
        let n: String
        if raw.hasPrefix("*entity-stage:"), let lastColon = raw.lastIndex(of: ":") {
            n = String(raw[raw.index(after: lastColon)...])
        } else {
            n = raw
        }
        // Weapon viewmodel solid-component guard. Opaque/solid first-person
        // weapon parts live under `models/weapons2/<weapon>/`; broad FX
        // tokens below (`rail`, `plasma`, `glass`, and the directory name
        // `lightning`) otherwise force-disable PBR on railgun body panels
        // and lightning glass. Explicit flash/glow/laser/muzzle assets in
        // the same directories still fall through to the classic-FX path.
        if Self.isWeaponModelSolidComponentSkin(n) { return false }
        if n.hasPrefix("sprites/") || n.hasPrefix("gfx/") || n.hasPrefix("models/weaphits/") ||
           n.hasPrefix("models/ammo/rocket/rockfl") || n.hasPrefix("models/mapobjects/teleporter/") ||
           n.hasPrefix("textures/sfx/") || n.hasPrefix("textures/effects/") {
            return true
        }
        let tokens = [
            "smoke", "puff", "explosion", "boom", "muzzle", "tracer",
            "flame", "fire", "plasma", "rail", "teleport", "quadweapon",
            "sphere", "energy", "glass", "transparency", "flare", "glow",
            "spark", "laser", "balloon", "beam", "jumppad", "launchpad", "bouncepad"
        ]
        if tokens.contains(where: { n.contains($0) }) { return true }
        // Q3 model/effect overlay stages frequently have no useful alpha in
        // Remix captures. Keep them in the original shader path unless they
        // are the opaque base skins that already have working PBR.
        if isEntity && (n.hasPrefix("powerups/") || n.hasPrefix("models/powerups/")) { return true }
        return false
    }

    private func shouldAllowClassicFallbackInPBROnly(_ textureName: String, isEntity: Bool) -> Bool {
        let raw = textureName.lowercased()
        // Synthetic entity-stage labels look like
        // "*entity-stage:0:models/powerups/ammo/rockammo.tga". Classify using
        // the underlying texture path, not the diagnostic prefix.
        let n: String
        if raw.hasPrefix("*entity-stage:"), let lastColon = raw.lastIndex(of: ":") {
            n = String(raw[raw.index(after: lastColon)...])
        } else {
            n = raw
        }
        if n == "unknown" || n == "*white" || n.hasPrefix("*lightmap:") { return true }

        // PBR-only is a world-material diagnostic, not an FX validator. These
        // paths are Q3 shader/effect assets whose correct rendering depends on
        // alphaGen/rgbGen/blendFunc/depth sorting, and many intentionally have
        // no Remix PBR replacement. Let them use the classic texture so magenta
        // only marks actionable missing PBR world materials.
        let classicPrefixes = [
            "sprites/", "gfx/", "icons/", "menu/", "levelshots/", "powerups/",
            "models/weaphits/", "models/ammo/", "models/powerups/",
            "models/mapobjects/", "models/weapons2/",
            "textures/sfx/", "textures/effects/", "textures/base_light/",
            "textures/gothic_light/", "textures/base_trim/techborder_fx"
        ]
        if classicPrefixes.contains(where: { n.hasPrefix($0) }) { return true }

        let fxTokens = [
            "smoke", "puff", "explosion", "boom", "muzzle", "tracer",
            "flame", "fire", "plasma", "rail", "rocket", "teleport",
            "quad", "sphere", "energy", "glass", "transparency", "flare",
            "glow", "spark", "tesla", "slime", "lava", "gruel", "liquid", "water", "fog", "chrome", "spec", "laser", "balloon",
            "blend", "light", "beam", "jumppad", "launchpad", "bouncepad",
            "comp3text", "steed"
        ]
        if fxTokens.contains(where: { n.contains($0) }) { return true }

        // Entity submissions are mostly models/items/effects. If a model/item
        // really has a PBR material pbrAlbedoTexture(for:) already returned it
        // above; otherwise prefer the original skin over magenta debug geometry.
        if isEntity { return true }
        return false
    }

    struct WorldTextureSelection {
        let texture: MTLTexture
        let useWorldPBR: Bool
        let classicFX: Bool
        let atlasParams: SIMD4<Float>?
        let materialHandle: UInt32
    }

    @MainActor
    func worldOwnerMaterialHandle(for draw: Q3MetalWorldDrawCmd,
                                          stageIndex: Int,
                                          stage: Q3MetalWorldStage) -> UInt32 {
        let currentHandle = stage.textureHandle
        if (draw.flags & UInt32(Q3_METAL_WORLD_DRAWFLAG_CLASSIC_ANIMMAP_LAYERS)) != 0 {
            return currentHandle
        }
        guard stage.useLightmap == 0 else { return currentHandle }

        let explicitOwner = stage.pbrMaterialHandle
        if explicitOwner != 0 && explicitOwner != currentHandle {
            let logKey = (UInt64(currentHandle) << 32) | UInt64(explicitOwner)
            if loggedWorldOwnerMaterialRoutes.insert(logKey).inserted {
                pbrLog("[Q3-PBR] world FX owner-material handle=\(currentHandle) name='\(textureNameForLog(currentHandle))' materialHandle=\(explicitOwner) material='\(textureNameForLog(explicitOwner))'")
            }
            return explicitOwner
        }

        let currentName = textureNameForLog(currentHandle).lowercased()
        let isClassicEffectLayer =
            currentName.hasPrefix("textures/sfx/") ||
            currentName.hasPrefix("textures/liquids/")
        guard isClassicEffectLayer else { return currentHandle }

        let count = min(Int(draw.stageCount), Int(Q3_METAL_MAX_STAGES))
        guard count > 1 else { return currentHandle }

        for i in stride(from: count - 1, through: 0, by: -1) where i != stageIndex {
            let candidate = Self.worldStage(draw, i)
            guard candidate.useLightmap == 0,
                  candidate.textureHandle != 0,
                  candidate.textureHandle != currentHandle else { continue }
            let candidateName = textureNameForLog(candidate.textureHandle).lowercased()
            guard !candidateName.hasPrefix("textures/sfx/"),
                  !candidateName.hasPrefix("textures/liquids/") else { continue }
            guard let info = pbrMaterialInfo(for: candidate.textureHandle),
                  info.albedo != nil,
                  info.hasAuxSlots else { continue }

            let logKey = (UInt64(currentHandle) << 32) | UInt64(candidate.textureHandle)
            if loggedWorldOwnerMaterialRoutes.insert(logKey).inserted {
                pbrLog("[Q3-PBR] world FX owner-material handle=\(currentHandle) name='\(textureNameForLog(currentHandle))' materialHandle=\(candidate.textureHandle) material='\(textureNameForLog(candidate.textureHandle))'")
            }
            return candidate.textureHandle
        }

        if currentName.contains("fireswirl2blue") {
            let logKey = UInt64(currentHandle) << 32
            if loggedWorldOwnerMaterialRoutes.insert(logKey).inserted {
                var candidates: [String] = []
                for i in 0..<count {
                    let s = Self.worldStage(draw, i)
                    candidates.append("#\(i):h\(s.textureHandle):\(textureNameForLog(s.textureHandle)):lm\(s.useLightmap)")
                }
                let candidateList = candidates.joined(separator: ",")
                pbrLog("[Q3-PBR] world FX owner-material miss handle=\(currentHandle) name='\(textureNameForLog(currentHandle))' stageIndex=\(stageIndex) count=\(count) candidates=\(candidateList)")
            }
        }

        return currentHandle
    }

    @MainActor
    func worldTextureSelectionForPBRDebug(handle: UInt32,
                                                  fallback: MTLTexture,
                                                  stage: Q3MetalWorldStage,
                                                  materialHandle: UInt32? = nil) -> WorldTextureSelection {
        guard pbrMaterialsEnabled else {
            return WorldTextureSelection(texture: fallback, useWorldPBR: false,
                                         classicFX: false, atlasParams: nil, materialHandle: handle)
        }
        let name = textureNameForLog(handle)
        let pbrHandle = materialHandle ?? handle
        let isFXStage = stage.blendMode != 0 ||
                        stage.alphaFunc != 0 ||
                        shouldPreferClassicTextureForAlphaFX(name, isEntity: false)
        if isFXStage {
            // Most blended/FX stages must stay classic, but Remix animation atlases
            // (launchpads/jumppads/etc.) are authored as replacement PBR strips.
            // Let those use PBR albedo so the atlas remap can animate while the
            // existing pass/blend state still comes from the Q3 shader stage.
            let fxAtlasParams = pbrSpriteAtlasParams(for: handle, atlasTime: sceneAnimationClock)
            if fxAtlasParams.x > 0.5, let pbr = pbrAlbedoTexture(for: handle) {
                if loggedPBROnlyWorldMisses.insert(handle).inserted {
                    pbrLog("[Q3-PBR] world FX atlas override handle=\(handle) name='\(name)' cols=\(fxAtlasParams.x) rows=\(fxAtlasParams.y) fps=\(fxAtlasParams.z)")
                }
                // FX atlas stages need the replacement atlas texture and
                // atlas frame remap, but MUST keep classic Q3 semantics:
                // authored rgbGen/alphaGen/blendFunc/luminance-alpha and
                // zero PBR IBL/ambient contribution. Enabling world PBR
                // here lights black atlas padding, exposing carrier quads.
                return WorldTextureSelection(texture: pbr,
                                             useWorldPBR: false,
                                             classicFX: true,
                                             atlasParams: fxAtlasParams,
                                             materialHandle: handle)
            }
            // RTX-Remix authored emissive/PBR floor + wall shaders
            // (q3dm1 textures/gothic_floor/largerblock3b_ow,
            // textures/gothic_block/killblockgeomtrn) have alpha-blend
            // stages but carry full PBR sidecars (normal/height/
            // roughness/metallic/emissive) keyed off the same material
            // entry. The plain FX path returns useWorldPBR:false which
            // skips loading and binding those sidecars — the surface
            // reads as flat color even though the assets ship.
            // Promote to useWorldPBR:true ONLY for FX stages where the
            // material has real authored sidecar maps; pure FX sprites
            // without sidecars stay on the classic path.
            if pbrMaterialHasAuxSlots(pbrHandle), let pbr = pbrAlbedoTexture(for: pbrHandle) {
                if loggedPBROnlyWorldMisses.insert(handle).inserted {
                    let materialName = (pbrHandle != handle) ? " materialHandle=\(pbrHandle) material='\(textureNameForLog(pbrHandle))'" : ""
                    pbrLog("[Q3-PBR] world FX-stage + PBR-sidecars handle=\(handle) name='\(name)'\(materialName)")
                }
                return WorldTextureSelection(texture: pbr,
                                             useWorldPBR: true,
                                             classicFX: true,
                                             atlasParams: nil,
                                             materialHandle: pbrHandle)
            }
            if Q3_PBROnlyTextures() != 0 && loggedPBROnlyWorldMisses.insert(handle).inserted {
                pbrLog("[Q3-PBR-ONLY] world FX/classic fallback handle=\(handle) name='\(name)'")
            }
            return WorldTextureSelection(texture: fallback, useWorldPBR: false, classicFX: true, atlasParams: nil, materialHandle: handle)
        }
        if let pbr = pbrAlbedoTexture(for: pbrHandle) {
            return WorldTextureSelection(texture: pbr, useWorldPBR: true, classicFX: false, atlasParams: nil, materialHandle: pbrHandle)
        }
        // Some bridge entries intentionally have no authored albedo but do
        // carry useful PBR side data (normal/roughness/metalness constants
        // or maps). Keep the original Q3 diffuse as base color, but still
        // enable the world PBR/IBL path so those surfaces do not fall all
        // the way back to flat classic lighting.
        if pbrMaterialHasAuxSlots(pbrHandle) {
            if loggedPBROnlyWorldMisses.insert(handle).inserted {
                let materialName = (pbrHandle != handle) ? " materialHandle=\(pbrHandle) material='\(textureNameForLog(pbrHandle))'" : ""
                pbrLog("[Q3-PBR] world classic-albedo + PBR-sidecars handle=\(handle) name='\(name)'\(materialName)")
            }
            return WorldTextureSelection(texture: fallback, useWorldPBR: true, classicFX: false, atlasParams: nil, materialHandle: pbrHandle)
        }
        if Q3_PBROnlyTextures() != 0 {
            if shouldAllowClassicFallbackInPBROnly(name, isEntity: false) {
                if loggedPBROnlyWorldMisses.insert(handle).inserted {
                    pbrLog("[Q3-PBR-ONLY] world FX/classic fallback handle=\(handle) name='\(name)'")
                }
                return WorldTextureSelection(texture: fallback, useWorldPBR: false, classicFX: true, atlasParams: nil, materialHandle: handle)
            }
            if loggedPBROnlyWorldMisses.insert(handle).inserted {
                pbrLog("[Q3-PBR-ONLY] world missing PBR handle=\(handle) name='\(name)' -> classic fallback")
            }
            return WorldTextureSelection(texture: fallback,
                                         useWorldPBR: false,
                                         classicFX: true,
                                         atlasParams: nil,
                                         materialHandle: handle)
        }
        return WorldTextureSelection(texture: fallback, useWorldPBR: false, classicFX: false, atlasParams: nil, materialHandle: handle)
    }

    @MainActor
    func entityBaseTextureForPBRDebug(handle: UInt32, fallback: MTLTexture) -> MTLTexture {
        if let pbr = pbrAlbedoTexture(for: handle) { return pbr }
        if Q3_PBROnlyTextures() != 0 {
            let name = textureNameForLog(handle)
            if shouldAllowClassicFallbackInPBROnly(name, isEntity: true) {
                if loggedPBROnlyEntityMisses.insert(handle).inserted {
                    pbrLog("[Q3-PBR-ONLY] entity FX/classic fallback handle=\(handle) name='\(name)'")
                }
                return fallback
            }
            if loggedPBROnlyEntityMisses.insert(handle).inserted {
                pbrLog("[Q3-PBR-ONLY] entity missing PBR handle=\(handle) name='\(name)' -> classic fallback")
            }
            return fallback
        }
        return fallback
    }

    @MainActor
    func encodeRTOverlay(commandBuffer: MTLCommandBuffer,
                                 rasterTexture: MTLTexture,
                                 outputDrawableTexture: MTLTexture,
                                 device: MTLDevice,
                                 sceneView: Q3MetalSceneView,
                                 worldGeneration: UInt32,
                                 renderW: Int,
                                 renderH: Int,
                                 perfFrame: RTPerfFrame? = nil) -> MTLTexture? {
        let mixValue = Q3_RTMix()
        guard mixValue > 0 else { return nil }
        guard device.supportsRaytracing else {
            if !rtLogPrintedOnce { print("[RT] disabled: current device/simulator does not support acceleration structures"); rtLogPrintedOnce = true }
            return nil
        }
        guard worldASBuilt, let worldAS = worldAccelerationStructure else { return nil }
        guard refitRTWorldGeometry(device: device, commandBuffer: commandBuffer, accelerationStructure: worldAS) else { return nil }
        let rtNow = sceneAnimationClock
        let animatedMaterialGeneration = Q3MetalRenderer_GetAnimatedMaterialGeneration()
        /* Cap material refresh at 30 Hz regardless of animation state.
         * Animated maps (animMap UVs) visually need only 30 Hz; refreshing
         * at the full display rate (60–120 Hz) doubled the CPU cost for no
         * perceptible gain on slow-scrolling textures. The 30 ms gate alone
         * also keeps non-animated maps on the same cadence. */
        if rtNow - rtLastMaterialRefreshTime >= (1.0 / 30.0) {
            let sig = rtWorldMaterialSignature(worldGeneration: worldGeneration)
            if sig != 0 && sig != rtLastMaterialSignature {
                // Restore animated records together with their texture routing.
                // Entity slots and the argument buffer are populated afterwards.
                if restoreRTAnimatedMaterialState(signature: sig, device: device) {
                    rtLastMaterialSignature = sig
                } else if !rtHasClassicAnimMapMaterials, let cached = rtPrimitiveMaterialBufferCache[sig] {
                    rtPrimitiveMaterialBuffer = cached
                    rtLastMaterialSignature = sig
                    if let lightCache = rtEmissiveLightCache[sig] {
                        applyRTEmissiveLightCache(lightCache, device: device)
                    } else {
                        let primitiveCount = Int(Q3MetalRenderer_GetWorldIndexCount()) / 3
                        if primitiveCount > 0 {
                            buildRTPrimitiveMaterials(device: device,
                                                      primitiveCount: primitiveCount,
                                                      log: false,
                                                      cacheSignature: sig)
                            if !rtHasClassicAnimMapMaterials, let buf = rtPrimitiveMaterialBuffer {
                                rtPrimitiveMaterialBufferCache[sig] = buf
                            }
                        }
                    }
                } else {
                    let primitiveCount = Int(Q3MetalRenderer_GetWorldIndexCount()) / 3
                    if primitiveCount > 0 {
                        let t0 = CACurrentMediaTime()
                        buildRTPrimitiveMaterials(device: device,
                                                  primitiveCount: primitiveCount,
                                                  log: false,
                                                  cacheSignature: sig)
                        rtLastMaterialSignature = sig
                        if !rtHasClassicAnimMapMaterials, let buf = rtPrimitiveMaterialBuffer {
                            if rtPrimitiveMaterialBufferCache.count > 96 {
                                rtPrimitiveMaterialBufferCache.removeAll(keepingCapacity: true)
                            }
                            rtPrimitiveMaterialBufferCache[sig] = buf
                        }
                        let refreshMs = (CACurrentMediaTime() - t0) * 1000.0
                        if refreshMs > 5.0 {
                            print(String(format: "[RT] material refresh %.2f ms sig=%016llx cache=%d", refreshMs, sig, rtPrimitiveMaterialBufferCache.count))
                        }
                    }
                }
            }
            rtLastMaterialRefreshTime = rtNow
            rtLastAnimatedMaterialGeneration = animatedMaterialGeneration
        }
        guard let primitiveMaterialBuffer = rtPrimitiveMaterialBuffer else { return nil }
        guard let rtPSO = ensureRTPipeline(device: device),
              let accumPSO = ensureRTAccumPipeline(device: device),
              let blendPSO = ensureRTBlendPipeline(device: device) else { return nil }
        let rtResolutionScale = Q3_RTTraceScale()
        let rtDenoiseRequested = Q3_RTDenoise() != 0
        var rtDenoiseEnabled = rtDenoiseRequested
        /* Batch3: r_rt_denoise_metalfx4 1 force-tries the MTL4FX denoiser
         * even on Catalyst so the MTL4 backend can be A/B'd against the
         * iOS26 MetalFX/ANE assertion the Stage54 policy exists to avoid.
         * At the default 0 the Stage54 policy below is unchanged. */
        let rtDenoiseMetalFX4Forced = Q3_RTDenoiseMetalFX4() != 0
        #if targetEnvironment(macCatalyst)
        if rtDenoiseEnabled, !rtDenoiseMetalFX4Forced {
            rtDenoiseEnabled = false
            if !rtDenoiseCatalystDisabledLogPrinted {
                print("[RT-DENOISE] Catalyst MetalFX backend disabled reason=metalfx-ane-assertion using legacy path")
                rtDenoiseCatalystDisabledLogPrinted = true
            }
        } else {
            rtDenoiseCatalystDisabledLogPrinted = false
        }
        #endif
        let rtBounceCount = Q3_RTBounces()
        let rtTAAEnabled = Q3_RTTAA() > 0.5
        let rtTAAAlpha = Q3_RTTAAAlpha()
        let rtEMAAlpha = Q3_RTEMAAlpha()
        let rtEMAActive = !rtTAAEnabled && rtEMAAlpha > 0.0
        let rtDebugView = Q3_RTDebugView()
        let rtDebugGBuffer = Q3_RTDebugGBuffer()
        let traceW = max(1, Int((Float(renderW) * rtResolutionScale).rounded(.toNearestOrAwayFromZero)))
        let traceH = max(1, Int((Float(renderH) * rtResolutionScale).rounded(.toNearestOrAwayFromZero)))
        guard ensureRTTextures(device: device,
                               traceWidth: traceW,
                               traceHeight: traceH,
                               compositeWidth: renderW,
                               compositeHeight: renderH,
                               pixelFormat: rasterTexture.pixelFormat,
                               denoiseEnabled: rtDenoiseEnabled),
              let rtTex = rtTexture,
              let accumTex = rtAccumTexture,
              let historyTex = rtHistoryTexture,
              let compositeTex = rtCompositeTexture,
              let gNormalTex = rtGNormalTexture,
              let gDepthTex = rtGDepthTexture,
              let gAlbedoTex = rtGAlbedoTexture,
              let gRoughnessTex = rtGRoughnessTexture,
              let denoiseMaskTex = rtDenoiseMaskTexture,
              let reactiveMaskTex = rtReactiveMaskTexture,
              let motionTex = rtMotionTexture else { return nil }

        func halton(_ index: UInt32, _ base: UInt32) -> Float {
            var i = index
            var f: Float = 1
            var r: Float = 0
            while i > 0 {
                f /= Float(base)
                r += f * Float(i % base)
                i /= base
            }
            return r
        }
        #if canImport(MetalFX) && !os(visionOS)
        let rtDenoiseScaler4: MTL4FXTemporalDenoisedScaler?
        let rtDenoiseScaler: MTLFXTemporalDenoisedScaler?
        if rtDenoiseEnabled, #available(iOS 26.0, macOS 26.0, *) {
            /* MTL4FX first. The MTLFX scaler is only built when the MTL4
             * backend declines, so a successful MTL4FX adoption creates
             * exactly one scaler object. */
            rtDenoiseScaler4 = ensureRTTemporalDenoisedScaler4(device: device,
                                                               inputW: traceW,
                                                               inputH: traceH,
                                                               outputW: renderW,
                                                               outputH: renderH,
                                                               colorFormat: rtTex.pixelFormat)
            #if targetEnvironment(macCatalyst)
            /* Stage54 stays the final fallback on Catalyst: the iOS26
             * MetalFX/ANE backend asserts there, so a declined MTL4FX
             * denoiser drops straight to the legacy accumulate path rather
             * than re-arming the backend Stage54 disabled. */
            rtDenoiseScaler = nil
            #else
            rtDenoiseScaler = rtDenoiseScaler4 == nil
                ? ensureRTTemporalDenoisedScaler(device: device,
                                                 inputW: traceW,
                                                 inputH: traceH,
                                                 outputW: renderW,
                                                 outputH: renderH,
                                                 colorFormat: rtTex.pixelFormat)
                : nil
            #endif
        } else {
            rtDenoiseScaler4 = nil
            rtDenoiseScaler = nil
        }
        let rtDenoiseActive = rtDenoiseScaler4 != nil || rtDenoiseScaler != nil
        if rtDenoiseEnabled, !rtDenoiseActive {
            metal4LogBackend("denoiser", "legacy", rtDenoiseMetalFX4Forced ? "no-mtl4fx-scaler" : "no-metalfx-scaler")
        }
        #else
        let rtDenoiseActive = false
        #endif
        let rtDenoiseFence = rtDenoiseActive ? ensureRTDenoiseFence(device: device) : nil

        let viewProj = makeWorldViewProjection(sceneView)
        let cameraPos = SIMD3<Float>(sceneView.viewOrigin.0, sceneView.viewOrigin.1, sceneView.viewOrigin.2)
        let forward = SIMD3<Float>(sceneView.viewAxis.0, sceneView.viewAxis.1, sceneView.viewAxis.2)
        let right = SIMD3<Float>(-sceneView.viewAxis.3, -sceneView.viewAxis.4, -sceneView.viewAxis.5)
        let up = SIMD3<Float>(sceneView.viewAxis.6, sceneView.viewAxis.7, sceneView.viewAxis.8)
        let forwardLen = max(simd_length(forward), 0.0001)
        let forwardNorm = forward / forwardLen
        var gbufferCut = false
        if let lastPos = rtLastCameraPos, let lastForward = rtLastCameraForward {
            // Stage 17 G-buffer MVs should persist through normal camera
            // motion; only true cuts/teleports reset prev=current so MV=0.
            gbufferCut = simd_length_squared(cameraPos - lastPos) > (256.0 * 256.0) ||
                simd_dot(forwardNorm, lastForward) < 0.5
        }
        rtLastCameraPos = cameraPos
        rtLastCameraForward = forwardNorm
        let prevGeneration = rtPrevViewProjectionWorldGeneration
        let generationChanged = prevGeneration.map { $0 != worldGeneration } ?? false
        if !rtDenoiseActive && (gbufferCut || generationChanged) {
            rtHistoryValid = false
        }
        let prevWasMissing = rtPrevViewProjection == nil
        let forcePrevCurrentForMV = prevWasMissing || gbufferCut || generationChanged
        let prevViewProjectionForMV = forcePrevCurrentForMV ? viewProj : (rtPrevViewProjection ?? viewProj)

        rtJitterFrame &+= 1
        /* Always jitter: on Catalyst the denoiser is off (MetalFX/ANE
         * assertion) and the Performance preset disables TAA, leaving no
         * temporal filter. Halton sub-pixel jitter provides temporal
         * dithering — different pixels are noisy each frame — which the
         * human eye integrates even without an explicit accumulator.
         * Motion vectors already compensate (cur+jitter−prev), so the
         * jitter never appears as geometric motion. */
        let jitter = SIMD2<Float>((halton(rtJitterFrame, 2) - 0.5) / Float(max(traceW, 1)),
                                  (halton(rtJitterFrame, 3) - 0.5) / Float(max(traceH, 1)))
        let entityPrimaryRequested = Q3_RTEntities() != 0
        let entityReflectionRequested = Q3_RTEntityReflections() != 0
        let entityShadowRequested = Q3_RTEntityShadows() != 0
        let entityASMaintenanceRequested = entityPrimaryRequested || entityReflectionRequested || entityShadowRequested
        let entityASMaintenanceSuspended = entityASMaintenanceRequested && entityASDemandMaintenanceSuspended()
        if !entityASMaintenanceRequested {
            resetEntityASCache()
            rtEntityPrimitiveMaterialBuffer = nil
        }
        let entityASAvailable = entityASMaintenanceRequested &&
                                entityAccelerationStructure != nil &&
                                !entityASMaintenanceSuspended
        var entityASMode: Float = 0
        var entityPrimitiveMaterialBufferForRT: MTLBuffer? = nil
        let entitySlot = max(0, min(entityASBufferSlot, Self.maxInflightFrames - 1))
        let entityIndexBufferForRT = entityIndexBuffers[entitySlot]
        let entityVertexBufferForRT = entityVertexBuffers[entitySlot]
        var entityReflectionActive = entityASAvailable &&
                                     entityReflectionRequested &&
                                     entityIndexBufferForRT != nil &&
                                     entityVertexBufferForRT != nil
        var entityShadowActive = entityASAvailable && entityShadowRequested &&
                                 entityIndexBufferForRT != nil && entityVertexBufferForRT != nil
        if entityReflectionActive || entityShadowActive {
            let materialCPUStart = CACurrentMediaTime()
            entityPrimitiveMaterialBufferForRT = buildRTEntityPrimitiveMaterials(device: device,
                                                                                 active: true)
            perfFrame?.cpuEntityMaterialMs = (CACurrentMediaTime() - materialCPUStart) * 1000.0
            if entityPrimitiveMaterialBufferForRT == nil {
                entityReflectionActive = false
                entityShadowActive = false
            }
        } else if entityASMaintenanceSuspended {
            rtEntityPrimitiveMaterialBuffer = nil
            perfFrame?.cpuEntityMaterialMs = 0
            perfFrame?.entityASDemandSuspended = true
        } else if !entityASMaintenanceRequested {
            perfFrame?.cpuEntityMaterialMs = 0
        } else {
            let materialCPUStart = CACurrentMediaTime()
            _ = buildRTEntityPrimitiveMaterials(device: device, active: false)
            perfFrame?.cpuEntityMaterialMs = (CACurrentMediaTime() - materialCPUStart) * 1000.0
        }
        if entityASAvailable {
            if entityPrimaryRequested && entityReflectionActive {
                entityASMode = 3
            } else if entityPrimaryRequested {
                entityASMode = 1
            } else if entityReflectionActive {
                entityASMode = 2
            }
        }
        var uniforms = RayTracingUniforms(viewProjection: viewProj,
                                          invViewProjection: simd_inverse(viewProj),
                                          cameraPos: SIMD4<Float>(cameraPos.x, cameraPos.y, cameraPos.z, 0),
                                          cameraForward: SIMD4<Float>(forward.x, forward.y, forward.z, 0),
                                          cameraRight: SIMD4<Float>(right.x, right.y, right.z, 0),
                                          cameraUp: SIMD4<Float>(up.x, up.y, up.z, 0),
                                          jitterNearFar: SIMD4<Float>(jitter.x, jitter.y, 4.0, 8192.0),
                                          fovParams: SIMD4<Float>(tan(sceneView.fovX * .pi / 360.0), tan(sceneView.fovY * .pi / 360.0), offlineActive ? Float(offlineFrame * offlineSamples + offlineSample + 1) / 60 : sceneAnimationClock, entityASMode),
                                          rtToneParams: SIMD4<Float>(Q3_RTExposure(), Q3_RTGamma(), Q3_RTAmbient(), Q3_RTNormalMix()),
                                          rtControlParams: SIMD4<Float>(rtResolutionScale, rtBounceCount, rtTAAAlpha, (rtDenoiseActive || rtTAAEnabled) ? 1.0 : 0.0))
        uniforms.rtEntityShadowParams.x = entityShadowActive ? 1 : 0
        // Skip 5 of 7 G-buffer writes when neither denoise nor TAA consumes them.
        uniforms.rtGBufferSkip.x = (rtDenoiseEnabled || rtTAAEnabled) ? 0 : 1
        // Multi-sample NEE: r_rt_emissive_nee_samples controls evaluation
        // count per pixel. 1 = original cost; higher values improve colored-GI.
        uniforms.rtNEESampleParams.x = Float(Q3_RTEmissiveNEESamples())
        // Pass r_rt_mix so the sky/miss branch knows whether to be opaque
        // (pure RT) or transparent (hybrid, preserve raster sky).
        uniforms.rtModeParams.x = mixValue
        let frameSnapshot = Q3MetalRenderer_GetFrameSnapshot()?.pointee.shaderTime ?? 0
        uniforms.sceneAnimationTime.x = frameSnapshot
        // Reuse the exact live clock already sampled above. The diagnostic
        // freezes atlas animation without freezing RT stochastic sampling.
        uniforms.sceneAnimationTime.y = Q3MetalRenderer_DiagnosticShaderTime(offlineActive ? offlineSceneTime : uniforms.fovParams.z)
        // P1/P3: per-map authored light set + reflection controls.
        // Light count is forced to 0 when the buffer alloc failed so
        // the kernel never reads an unbound/empty buffer(6).
        let lightInfo = ensureRTLightBuffer(device: device)
        uniforms.rtLightParams = SIMD4<Float>(
            lightInfo.buffer != nil ? Float(lightInfo.count) : 0,
            Q3_RTLightScale(),
            Q3_RTReflections() != 0 ? 1.0 : 0.0,
            Q3_RTReflRoughnessMax())
        uniforms.rtAtmosphereParams = SIMD4<Float>(
            Q3_RTAtmosphereDensity(),
            Q3_RTAtmosphereGrey(),
            Q3_RTAtmosphereSkyAlpha(),
            Q3_RTAtmosphereMax())
        // rtPBRGlobal: x=normal scale (Step 2c), y=r_rt_debug_gbuffer,
        // z=lightmap scale, w=direct-light scale (RT lighting rebalance; both 1=current).
        uniforms.rtPBRGlobal = SIMD4<Float>(Q3_RTNormalScale(), Float(rtDebugGBuffer),
                                            Q3_RTLightmapScale(), Q3_RTDirectScale())
        uniforms.prevViewProjection = prevViewProjectionForMV
        let emissiveInfo = ensureRTEmissiveLightBuffer(device: device)
        let emissiveNEEEnabled = Q3_RTEmissiveNEE() != 0 && Q3_RTEmissive() > 0 &&
            emissiveInfo.buffer != nil && emissiveInfo.count > 0
        // rtBudgetParams append-only use:
        // x = local-light shadow budget, y = emissive light count,
        // z = r_rt_emissive_nee enable, w = r_rt_debug_view.
        uniforms.rtBudgetParams = SIMD4<Float>(Float(Q3_RTShadowBudget()),
                                               emissiveNEEEnabled ? Float(emissiveInfo.count) : 0,
                                               emissiveNEEEnabled ? 1.0 : 0.0,
                                               Float(rtDebugView))
        let entityDemandCounterEnabled = entityASDemandEnabled()
        uniforms.rtEntityReflectionParams = SIMD4<Float>(Q3_RTEntityReflRoughnessMax(),
                                                         (Q3_RTPerfHUD() > 1 || entityDemandCounterEnabled) ? 1.0 : 0.0,
                                                         entityReflectionRequested ? 1.0 : 0.0,
                                                         rtSunShadowCountersEnabled ? 1.0 : 0.0)
        uniforms.rtGIParams = SIMD4<Float>(Q3_RTGI(), Q3_RTGICeiling(),
                                           Q3_RTDarkDesatStrength(), Q3_RTDarkDesatLuma())
        uniforms.rtGIExtraParams = SIMD4<Float>(Float(Q3_RTGIBounces()), 0, 0, 0)
        annotateEntityASDemandPerf(perfFrame)
        if rtDebugView != 0 {
            let debugMap = currentRTMapName()
            let sig = "\(debugMap):\(worldGeneration):\(rtDebugView)"
            if sig != rtDebugViewLogSignature {
                rtDebugViewLogSignature = sig
                print("[RT-DEBUG-VIEW] map=\(debugMap) mode=\(rtDebugView) cvar=r_rt_debug_view views=1:albedo 2:lightmap 3:slot 4:geometric-normal 5:mapped-normal(Debug-only)")
                if rtDebugView == 3 {
                    for (slot, handle) in rtAlbedoHandles.enumerated() where handle != 0 {
                        let c = Self.rtDebugSlotColor(slot: UInt32(slot))
                        print("[RT-DEBUG-SLOT] slot=\(slot) handle=\(handle) color=(\(String(format: "%.3f", Double(c.x))),\(String(format: "%.3f", Double(c.y))),\(String(format: "%.3f", Double(c.z)))) name='\(textureNameForLog(handle))'")
                    }
                }
            }
        } else if !rtDebugViewLogSignature.isEmpty {
            rtDebugViewLogSignature = ""
        }
        rtPrevViewProjection = viewProj
        rtPrevViewProjectionWorldGeneration = worldGeneration
        fiLastRTMotionWasReset = forcePrevCurrentForMV
        fiLastRTTraceWidth = traceW
        fiLastRTTraceHeight = traceH
        let fiMotionResetReason = generationChanged ? "map-generation-change" : (prevWasMissing ? "first-frame" : (gbufferCut ? "camera-cut" : "none"))
        fiLastRTMotionResetReason = fiMotionResetReason
        if forcePrevCurrentForMV && (!rtGBufferPrevCurrentLogPrinted || generationChanged) {
            let reason = fiMotionResetReason
            if generationChanged, let prevGeneration {
                print("[Q3-GBUFFER] prev=current (MV=0) reason=\(reason) generation=\(prevGeneration)->\(worldGeneration)")
            } else {
                print("[Q3-GBUFFER] prev=current (MV=0) reason=\(reason)")
            }
            rtGBufferPrevCurrentLogPrinted = true
        }
        if !rtOverlayLogPrintedOnce {
            print("[RT] overlay active mix=\(mixValue) trace=\(traceW)x\(traceH) scale=\(rtResolutionScale) bounces=\(rtBounceCount) taa=\(rtTAAEnabled ? 1 : 0) denoise=\(rtDenoiseRequested ? 1 : 0) composite=\(renderW)x\(renderH) camera=\(cameraPos)")
            rtOverlayLogPrintedOnce = true
        }
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let traceGroups = MTLSize(width: (traceW + 15) / 16, height: (traceH + 15) / 16, depth: 1)
        let compositeGroups = MTLSize(width: (renderW + 15) / 16, height: (renderH + 15) / 16, depth: 1)
        guard let shadowCounterBuffer = nextRTShadowCounterBuffer(device: device) else { return nil }
        attachEntityASDemandCounterCompletion(commandBuffer: commandBuffer,
                                              counterBuffer: shadowCounterBuffer,
                                              frame: perfFrame)
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.label = "Q3.RT.clearSunShadowCounters"
            blit.fill(buffer: shadowCounterBuffer,
                      range: 0..<shadowCounterBuffer.length,
                      value: 0)
            blit.endEncoding()
        }
        if let enc = makeRTPerfComputeEncoder(commandBuffer: commandBuffer,
                                              frame: perfFrame,
                                              start: .traceStart,
                                              end: .traceEnd,
                                              label: "Q3.RT.trace") {
            enc.setComputePipelineState(rtPSO)
            enc.setTexture(rtTex, index: 0)
            let envCube = ensurePBREnvCube()
            enc.setTexture(gNormalTex, index: 2)
            enc.setTexture(gDepthTex, index: 3)
            enc.setTexture(gAlbedoTex, index: 4)
            enc.setTexture(motionTex, index: 5)
            enc.setTexture(gRoughnessTex, index: 6)
            enc.setTexture(denoiseMaskTex, index: 7)
            enc.setTexture(reactiveMaskTex, index: 8)
            let envLabel = envCube?.label ?? "<nil>"
            if rtLastEnvCubeLabel != envLabel {
                print("[RT] skybox env source=\(envLabel) stem=\(currentPBRSkyboxStem() ?? "<procedural>")")
                rtLastEnvCubeLabel = envLabel
                rtHistoryValid = false
            }
            enc.setTexture(envCube, index: 1)
            // Step 2a: encode the RT texture table into an argument buffer
            // (buffer 8) instead of direct setTexture binds. Frees the
            // 128-binding cap for albedo/lightmap/sidecar tables. The MSL
            // RTTexTable lays out albedo at id 0..175, lightmap at id 176..239,
            // then parallel sidecar arrays.
            if let argEnc = rtTexArgEncoder, let fallbackTex = ensureRTWhiteTexture(device: device) {
                var rtTexResident: [MTLTexture] = []
                rtTexResident.reserveCapacity(rtMaxAlbedoSlots * 6 + rtMaxLightmapSlots)
                // Order MUST match RTTexTable id layout: albedo(0..175),
                // lightmap(176..239), normal(240..415), height(416..591),
                // emissive(592..767), roughness(768..943), metallic(944..1119).
                for i in 0..<rtMaxAlbedoSlots {
                    let h = rtAlbedoHandles[i]
                    rtTexResident.append(((rtClassicLayerHandles.contains(h) || rtPostLightmapLayerHandles.contains(h) || rtClassicAnimMapHandles.contains(h)) ? nil : pbrAlbedoTexture(for: h)) ?? texture(for: h, device: device) ?? fallbackTex)
                }
                for i in 0..<rtMaxLightmapSlots {
                    rtTexResident.append(texture(for: rtLightmapHandles[i], device: device) ?? fallbackTex)
                }
                // PBR sidecars parallel to albedo. sidecar[i] resolves from
                // the SAME handle as albedo[i].
                let flatNormal = pbrFlatNormalDefault() ?? fallbackTex
                // Match the kernel's normal-map sampling gate. Disabled
                // normals need no sidecar allocation; enabling the cvar
                // later still resolves the texture through the same cache.
                let rtNormalMapsActive = uniforms.rtPBRGlobal.x > 0
                for i in 0..<rtMaxAlbedoSlots {
                    let h = rtAlbedoHandles[i]
                    // The kernel falls back from an invalid normal slot to
                    // the albedo slot. Keep original animMap bindings flat
                    // there too: the replacement sidecar bakes a static glyph.
                    let normal = rtNormalMapsActive && !rtClassicAnimMapHandles.contains(h) &&
                        (!rtClassicLayerHandles.contains(h) || rtClassicReliefHandles.contains(h))
                        ? pbrNormalTexture(for: h, allowGenericFallback: false) : nil
                    rtTexResident.append(normal ?? flatNormal)
                }
                // Material construction loads only eligible authored heights.
                // Missing/disabled heights have invalid pbrSlots.w, so the
                // fallback binding cannot introduce artificial relief.
                for i in 0..<rtMaxAlbedoSlots {
                    let h = rtAlbedoHandles[i]
                    rtTexResident.append(pbrHeightCache[h] ?? fallbackTex)
                }
                let emissiveDefault = pbrEmissiveDefault() ?? fallbackTex
                let rtEmissiveMapActive = Q3_RTEmissive() > 0
                var rtEmissiveResolved = 0
                for i in 0..<rtMaxAlbedoSlots {
                    let h = rtAlbedoHandles[i]
                    if rtEmissiveMapActive, let emissiveTex = pbrEmissiveTexture(for: h) {
                        rtTexResident.append(emissiveTex)
                        rtEmissiveResolved += 1
                    } else {
                        // Missing authored emissive maps must contribute black,
                        // not white, when the kernel samples texTable.emissive.
                        rtTexResident.append(emissiveDefault)
                    }
                }
                if rtEmissiveMapActive && !rtEmissiveTableLogPrintedOnce &&
                    rtAlbedoHandles.contains(where: { $0 != 0 }) {
                    print("[RT] emissive table ready count=\(rtEmissiveResolved)/\(rtMaxAlbedoSlots)")
                    rtEmissiveTableLogPrintedOnce = true
                }
                let roughnessDefault = pbrRoughnessDefault() ?? fallbackTex
                let metallicDefault = pbrMetallicDefault() ?? fallbackTex
                var rtRoughnessResolved = 0
                var rtMetallicResolved = 0
                for i in 0..<rtMaxAlbedoSlots {
                    let h = rtAlbedoHandles[i]
                    if let roughnessTex = pbrAuthoredRoughnessTexture(for: h) {
                        rtTexResident.append(roughnessTex)
                        rtRoughnessResolved += 1
                    } else {
                        rtTexResident.append(roughnessDefault)
                    }
                }
                for i in 0..<rtMaxAlbedoSlots {
                    let h = rtAlbedoHandles[i]
                    if let metallicTex = pbrAuthoredMetallicTexture(for: h) {
                        rtTexResident.append(metallicTex)
                        rtMetallicResolved += 1
                    } else {
                        rtTexResident.append(metallicDefault)
                    }
                }
                if rtAlbedoHandles.contains(where: { $0 != 0 }) {
                    let mapName = currentRTMapName()
                    let sig = "\(mapName):\(rtRoughnessResolved):\(rtMetallicResolved):\(rtMaxAlbedoSlots)"
                    if sig != rtRoughMetalTableLogSignature {
                        rtRoughMetalTableLogSignature = sig
                        print("[RT] roughmetal table ready roughness=\(rtRoughnessResolved)/\(rtMaxAlbedoSlots) metallic=\(rtMetallicResolved)/\(rtMaxAlbedoSlots) map=\(mapName)")
                    }
                }
                // Fresh arg buffer each frame (avoids GPU-in-flight aliasing;
                // 1120 texture refs = 8960 bytes). Metal refcounts it until
                // the dispatch drains.
                let argBuf = device.makeBuffer(length: argEnc.encodedLength, options: .storageModeShared)
                argBuf?.label = "Q3.RT.texTableArgBuffer"
                if let argBuf {
                    argEnc.setArgumentBuffer(argBuf, offset: 0)
                    for (i, t) in rtTexResident.enumerated() { argEnc.setTexture(t, index: i) }
                    enc.setBuffer(argBuf, offset: 0, index: 8)
                    // CRITICAL: every texture referenced by the arg buffer must be
                    // made resident or the GPU faults/hangs on access.
                    for t in rtTexResident { enc.useResource(t, usage: .read) }
                }
            }
            enc.setBytes(&uniforms, length: MemoryLayout<RayTracingUniforms>.stride, index: 0)
            enc.setAccelerationStructure(worldAS, bufferIndex: 1)
            enc.setBuffer(rtASIndexBuffer, offset: 0, index: 2)
            enc.setBuffer(rtASVertexBuffer, offset: 0, index: 3)
            enc.setBuffer(primitiveMaterialBuffer, offset: 0, index: 4)
            let entityASForTrace = (entityASMode != 0 || entityShadowActive) ? entityAccelerationStructure : nil
            enc.setAccelerationStructure(entityASForTrace ?? worldAS, bufferIndex: 5)
            enc.setBuffer(lightInfo.buffer, offset: 0, index: 6)
            enc.setBuffer(shadowCounterBuffer, offset: 0, index: 7)
            enc.setBuffer(emissiveInfo.buffer, offset: 0, index: 9)
            enc.setBuffer(entityIndexBufferForRT ?? rtASIndexBuffer, offset: 0, index: 10)
            enc.setBuffer(entityVertexBufferForRT ?? rtASVertexBuffer, offset: 0, index: 11)
            enc.setBuffer(entityPrimitiveMaterialBufferForRT ?? primitiveMaterialBuffer, offset: 0, index: 12)
            enc.setBuffer(forcePrevCurrentForMV ? rtASVertexBuffer : (rtPreviousWorldVertexBuffer ?? rtASVertexBuffer), offset: 0, index: 13)
            enc.dispatchThreadgroups(traceGroups, threadsPerThreadgroup: tg)
            if let rtDenoiseFence {
                enc.updateFence(rtDenoiseFence)
            }
            enc.endEncoding()
        }
        if auditCaptureActive, let path = ProcessInfo.processInfo.environment["Q3_GPU_TRACE_PATH"] {
            // Read actual GPU outputs, before denoising, alongside exact material inputs.
            for (name, source) in [("rawRT", rtTex), ("albedo", gAlbedoTex), ("motion", motionTex)] {
                let bytesPerPixel = source.pixelFormat == .rg16Float ? 4 : 8
                let rowBytes = ((source.width * bytesPerPixel + 255) / 256) * 256
                let byteCount = rowBytes * source.height
                if let readback = device.makeBuffer(length: byteCount, options: .storageModeShared),
                   let blit = commandBuffer.makeBlitCommandEncoder() {
                    blit.label = "Q3.audit.\(name).readback"
                    blit.copy(from: source, sourceSlice: 0, sourceLevel: 0,
                              sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
                              to: readback, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                              destinationBytesPerImage: byteCount)
                    blit.endEncoding()
                    let meta: [String: Any] = ["width": source.width, "height": source.height,
                                              "rowBytes": rowBytes, "format": source.pixelFormat == .rg16Float ? "rg16Float" : "rgba16Float",
                                              "sceneTime": uniforms.sceneAnimationTime.x]
                    let metadata = try? JSONSerialization.data(withJSONObject: meta, options: .sortedKeys)
                    commandBuffer.addCompletedHandler { cb in
                        guard cb.status == .completed else { return }
                        try? Data(bytes: readback.contents(), count: byteCount).write(to: URL(fileURLWithPath: path + "." + name + ".bin"))
                        try? metadata?.write(to: URL(fileURLWithPath: path + "." + name + ".json"))
                    }
                }
            }
            try? Data(bytes: primitiveMaterialBuffer.contents(), count: primitiveMaterialBuffer.length)
                .write(to: URL(fileURLWithPath: path + ".materials.bin"))
            let meta: [String: Any] = ["stride": MemoryLayout<RTPrimitiveMaterial>.stride,
                                      "primitiveCount": Q3MetalRenderer_GetWorldIndexCount() / 3,
                                      "albedoHandles": rtAlbedoHandles,
                                      "albedoNames": rtAlbedoHandles.map { textureNameForLog($0) },
                                      "sceneTime": uniforms.sceneAnimationTime.x,
                                      "materialAtlasTime": uniforms.sceneAnimationTime.y,
                                      "samplingTime": uniforms.fovParams.z]
            if let data = try? JSONSerialization.data(withJSONObject: meta, options: .sortedKeys) {
                try? data.write(to: URL(fileURLWithPath: path + ".materials.json"))
            }
        }
        var rtColorForBlend: MTLTexture = accumTex
        var rtAlphaForBlend: MTLTexture = accumTex
        var rtDenoiseMode = "legacy"
        let denoiseShouldResetHistory = forcePrevCurrentForMV || !rtHistoryValid
        encodeRTPerfPoint(commandBuffer: commandBuffer, frame: perfFrame, sample: .denoiseStart)
        #if canImport(MetalFX) && !os(visionOS)
        /* MTL4FX first. Its encode runs in a separate MTL4 command buffer,
         * so a failure there must fall through to the legacy accumulate
         * path instead of leaving rtDenoisedTexture unwritten. */
        var rtDenoiseMTL4Encoded = false
        if rtDenoiseEnabled,
           let scaler4 = rtDenoiseScaler4,
           let denoisedTex = rtDenoisedTexture {
            applyRTDenoiseInputs(scaler4,
                                 rtTex: rtTex,
                                 gDepthTex: gDepthTex,
                                 gNormalTex: gNormalTex,
                                 gAlbedoTex: gAlbedoTex,
                                 gRoughnessTex: gRoughnessTex,
                                 denoiseMaskTex: denoiseMaskTex,
                                 motionTex: motionTex,
                                 denoisedTex: denoisedTex,
                                 jitter: jitter,
                                 traceW: traceW,
                                 traceH: traceH,
                                 resetHistory: denoiseShouldResetHistory,
                                 viewProj: viewProj)
            /* MTLFence only orders resources inside a single command
             * buffer. The MTL4FX backend encodes into an MTL4 command
             * buffer submitted on a different queue, where a fence created
             * for the classic frame command buffer does not apply, so
             * encodeMetal4Effect orders the trace -> denoise -> blend
             * dependency with the produce/consume shared events instead. */
            scaler4.fence = nil
            rtDenoiseMTL4Encoded = encodeMetal4Effect(effect: "denoiser",
                                                      device: device,
                                                      commandBuffer: commandBuffer,
                                                      resources: [rtTex, gDepthTex, gNormalTex,
                                                                  gAlbedoTex, gRoughnessTex,
                                                                  denoiseMaskTex, reactiveMaskTex, motionTex, denoisedTex],
                                                      encode: { scaler4.encode(commandBuffer: $0) })
            if rtDenoiseMTL4Encoded {
                rtColorForBlend = denoisedTex
                rtAlphaForBlend = rtTex
                rtDenoiseMode = "mtl4fx"
                rtHistoryValid = true
            } else {
                metal4LogFallback("denoiser", "mtl4-encode-failed")
            }
        }
        if !rtDenoiseMTL4Encoded,
           rtDenoiseEnabled,
           #available(iOS 26.0, macOS 26.0, *),
           let scaler = rtDenoiseScaler,
           let denoisedTex = rtDenoisedTexture {
            applyRTDenoiseInputs(scaler,
                                 rtTex: rtTex,
                                 gDepthTex: gDepthTex,
                                 gNormalTex: gNormalTex,
                                 gAlbedoTex: gAlbedoTex,
                                 gRoughnessTex: gRoughnessTex,
                                 denoiseMaskTex: denoiseMaskTex,
                                 motionTex: motionTex,
                                 denoisedTex: denoisedTex,
                                 jitter: jitter,
                                 traceW: traceW,
                                 traceH: traceH,
                                 resetHistory: denoiseShouldResetHistory,
                                 viewProj: viewProj)
            // MetalFX documents this fence as the synchronization point
            // for untracked resources. The Catalyst denoiser/ANE path was
            // asserting when it consumed the just-written RT G-buffer in
            // the same command buffer; make the trace -> denoise -> blend
            // dependency explicit.
            scaler.fence = rtDenoiseFence
            scaler.encode(commandBuffer: commandBuffer)
            rtColorForBlend = denoisedTex
            rtAlphaForBlend = rtTex
            rtDenoiseMode = "metalfx"
            rtHistoryValid = true
        } else if !rtDenoiseMTL4Encoded {
            var accumAlpha: Float = offlineActive ? 1.0 / Float(offlineSample + 1) : ((!rtTAAEnabled && !rtEMAActive || !rtHistoryValid) ? 1.0 : (rtEMAActive ? rtEMAAlpha : rtTAAAlpha))
            var reactiveEnabled: UInt32 = offlineActive ? 2 : (rtEMAActive ? 2 : (rtReactiveFXEnabled ? 1 : 0))
            if let enc = commandBuffer.makeComputeCommandEncoder() {
                enc.label = "Q3.RT.accumulate"
                enc.setComputePipelineState(accumPSO)
                enc.setTexture(rtTex, index: 0)
                enc.setTexture(historyTex, index: 1)
                enc.setTexture(accumTex, index: 2)
                enc.setTexture(motionTex, index: 3)
                enc.setTexture(reactiveMaskTex, index: 4)
                enc.setBytes(&accumAlpha, length: MemoryLayout<Float>.stride, index: 0)
                enc.setBytes(&reactiveEnabled, length: MemoryLayout<UInt32>.stride, index: 1)
                enc.dispatchThreadgroups(traceGroups, threadsPerThreadgroup: tg)
                enc.endEncoding()
            }
            if rtTAAEnabled || rtEMAActive, let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.label = "Q3.RT.copyAccumToHistory"
                blit.copy(from: accumTex, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: traceW, height: traceH, depth: 1),
                          to: historyTex, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
                rtHistoryValid = true
            }
        }
        #else
        var accumAlpha: Float = offlineActive ? 1.0 / Float(offlineSample + 1) : ((!rtTAAEnabled && !rtEMAActive || !rtHistoryValid) ? 1.0 : (rtEMAActive ? rtEMAAlpha : rtTAAAlpha))
        var reactiveEnabled: UInt32 = offlineActive ? 2 : (rtEMAActive ? 2 : (rtReactiveFXEnabled ? 1 : 0))
        if let enc = commandBuffer.makeComputeCommandEncoder() {
            enc.label = "Q3.RT.accumulate"
            enc.setComputePipelineState(accumPSO)
            enc.setTexture(rtTex, index: 0)
            enc.setTexture(historyTex, index: 1)
            enc.setTexture(accumTex, index: 2)
            enc.setTexture(motionTex, index: 3)
            enc.setTexture(reactiveMaskTex, index: 4)
            enc.setBytes(&accumAlpha, length: MemoryLayout<Float>.stride, index: 0)
            enc.setBytes(&reactiveEnabled, length: MemoryLayout<UInt32>.stride, index: 1)
            enc.dispatchThreadgroups(traceGroups, threadsPerThreadgroup: tg)
            enc.endEncoding()
        }
        if rtTAAEnabled || rtEMAActive, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.label = "Q3.RT.copyAccumToHistory"
            blit.copy(from: accumTex, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: traceW, height: traceH, depth: 1),
                      to: historyTex, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            rtHistoryValid = true
        }
        #endif
        encodeRTPerfPoint(commandBuffer: commandBuffer, frame: perfFrame, sample: .denoiseEnd)
        var blendUniforms = RTBlendUniforms(mixAmount: mixValue,
                                            bloomIntensity: (rtDebugView != 0 || rtDebugGBuffer != 0) ? 0 : Q3_RTBloom(),
                                            bloomThreshold: Q3_RTBloomThreshold(),
                                            bloomRadius: Q3_RTBloomRadius())
        if let enc = makeRTPerfComputeEncoder(commandBuffer: commandBuffer,
                                              frame: perfFrame,
                                              start: .blendStart,
                                              end: .blendEnd,
                                              label: "Q3.RT.blend") {
            if rtDenoiseMode == "metalfx", let rtDenoiseFence {
                enc.waitForFence(rtDenoiseFence)
            }
            enc.setComputePipelineState(blendPSO)
            enc.setTexture(rtColorForBlend, index: 0)
            enc.setTexture(rasterTexture, index: 1)
            enc.setTexture(compositeTex, index: 2)
            enc.setTexture(rtAlphaForBlend, index: 3)
            enc.setBytes(&blendUniforms, length: MemoryLayout<RTBlendUniforms>.stride, index: 0)
            enc.dispatchThreadgroups(compositeGroups, threadsPerThreadgroup: tg)
            enc.endEncoding()
        }
        offlineDidTrace = true
        rtMetricsFrame &+= 1
        let metricsNow = CACurrentMediaTime()
        if metricsNow - rtLastMetricsLogTime >= 2.0 {
            rtLastMetricsLogTime = metricsNow
            let frameId = rtMetricsFrame
            let scaleText = String(format: "%.2f", rtResolutionScale)
            let taaText = rtTAAEnabled ? "1" : "0"
            let denoiseText = rtDenoiseRequested ? "1" : "0"
            let alphaText = String(format: "%.2f", rtTAAAlpha)
            let bloomText = String(format: "%.2f", blendUniforms.bloomIntensity)
            print("[RT] metrics frame=\(frameId) trace=\(traceW)x\(traceH) composite=\(renderW)x\(renderH) scale=\(scaleText) bounces=\(Int(rtBounceCount)) taa=\(taaText) denoise=\(denoiseText) denoiseMode=\(rtDenoiseMode) taaAlpha=\(alphaText) hdr=\(Q3_RTHDR()) bloom=\(bloomText) groups=\(traceGroups.width)x\(traceGroups.height)")
            commandBuffer.addCompletedHandler { cb in
                let gpuMs = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
                if gpuMs > 0.0 {
                    print(String(format: "[RT] metrics frame=%llu gpuCommandMs=%.3f", frameId, gpuMs))
                }
            }
        }
        if rasterTexture === outputDrawableTexture, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.label = "Q3.RT.copyCompositeToDrawable"
            blit.copy(from: compositeTex, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: renderW, height: renderH, depth: 1),
                      to: outputDrawableTexture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            return nil
        }
        return compositeTex
    }

}
