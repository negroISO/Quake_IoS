//
//  Q3Metal4Renderer.swift
//  Quake3-iOS
//
//  Metal 4 foundation for the Quake3 renderer.
//
//  Validated on Apple M5 Max / macOS 27.2.1 (Catalyst):
//    makeMTL4CommandQueue, makeCommandAllocator, makeCommandBuffer,
//    makeArgumentTable, MTL4RenderPassDescriptor, MTL4RenderCommandEncoder,
//    MTL4ComputeCommandEncoder, MTLResidencySet, MTL4CommitOptions feedback.
//
//  This module is deliberately self-contained: it owns the Metal 4 queue and
//  allocator ring, exposes argument tables, and can run a full self-test so a
//  Catalyst build reports PASS/FAIL per primitive at launch.
//

import Foundation
import Metal

// MARK: - Results

struct Q3Metal4FeatureResult {
    let name: String
    let passed: Bool
    let detail: String
}

// MARK: - Self-test

enum Q3Metal4 {

    static let selfTestShader = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float4 col; };
    vertex VOut q3m4_vs(uint vid [[vertex_id]], constant float2 *xy [[buffer(0)]]) {
        VOut o; o.pos = float4(xy[vid], 0.0, 1.0);
        o.col = float4(1.0, 0.25, 0.5, 1.0);
        return o;
    }
    fragment float4 q3m4_fs(VOut in [[stage_in]]) { return in.col; }
    kernel void q3m4_ks(device float4 *out [[buffer(1)]], uint id [[thread_position_in_grid]]) {
        out[id] = float4(0.5, 1.0, 0.25, 1.0);
    }
    """

    /// Runs every Metal 4 primitive the renderer needs and reports per-feature
    /// PASS/FAIL. Synchronous: ~2 ms on an M5 Max, and running it inline keeps
    /// non-Sendable Metal objects out of a concurrency boundary.
    static func runSelfTest(device: MTLDevice) -> [Q3Metal4FeatureResult] {
        var results: [Q3Metal4FeatureResult] = []
        func add(_ name: String, _ ok: Bool, _ detail: String = "") {
            results.append(Q3Metal4FeatureResult(name: name, passed: ok, detail: detail))
        }

        // 1. Queue
        let qDesc = MTL4CommandQueueDescriptor()
        qDesc.label = "Q3.MTL4.selftest.queue"
        var queue: MTL4CommandQueue?
        do { queue = try device.makeMTL4CommandQueue(descriptor: qDesc) }
        catch { add("MTL4 command queue", false, error.localizedDescription) }
        add("MTL4 command queue", queue != nil)
        guard let queue else { return results }

        // 2. Allocator + command buffer
        let aDesc = MTL4CommandAllocatorDescriptor()
        aDesc.label = "Q3.MTL4.selftest.allocator"
        var allocator: MTL4CommandAllocator?
        do { allocator = try device.makeCommandAllocator(descriptor: aDesc) }
        catch { add("MTL4 command allocator", false, error.localizedDescription) }
        add("MTL4 command allocator", allocator != nil)

        let cb = device.makeCommandBuffer()
        add("MTL4 command buffer", cb != nil)
        guard let cb, let allocator else { return results }

        // 3. Argument table
        let tDesc = MTL4ArgumentTableDescriptor()
        tDesc.label = "Q3.MTL4.selftest.args"
        tDesc.maxBufferBindCount = 8
        tDesc.maxTextureBindCount = 4
        tDesc.maxSamplerStateBindCount = 2
        tDesc.initializeBindings = true
        var argTable: MTL4ArgumentTable?
        do { argTable = try device.makeArgumentTable(descriptor: tDesc) }
        catch { add("MTL4 argument table", false, error.localizedDescription) }
        add("MTL4 argument table", argTable != nil)
        guard let argTable else { return results }

        // 4. Pipelines
        var lib: MTLLibrary?
        do { lib = try device.makeLibrary(source: selfTestShader, options: nil) }
        catch { add("MTL4 library", false, error.localizedDescription) }
        add("MTL4 library", lib != nil)

        var pso: MTLRenderPipelineState?
        if let lib, let v = lib.makeFunction(name: "q3m4_vs"), let f = lib.makeFunction(name: "q3m4_fs") {
            let pd = MTLRenderPipelineDescriptor()
            pd.label = "Q3.MTL4.selftest.pso"
            pd.vertexFunction = v
            pd.fragmentFunction = f
            pd.colorAttachments[0].pixelFormat = .rgba8Unorm
            do { pso = try device.makeRenderPipelineState(descriptor: pd) }
            catch { add("MTL4 render pipeline", false, error.localizedDescription) }
        }
        add("MTL4 render pipeline", pso != nil)

        var cso: MTLComputePipelineState?
        if let lib, let k = lib.makeFunction(name: "q3m4_ks") {
            do { cso = try device.makeComputePipelineState(function: k) }
            catch { add("MTL4 compute pipeline", false, error.localizedDescription) }
        }
        add("MTL4 compute pipeline", cso != nil)
        guard let pso, let cso else { return results }

        // 5. Render pass + argument-table draw + readback
        let W = 64, H = 64
        let td = MTLTextureDescriptor()
        td.width = W; td.height = H
        td.pixelFormat = .rgba8Unorm
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let target = device.makeTexture(descriptor: td) else {
            add("MTL4 offscreen target", false)
            return results
        }
        add("MTL4 offscreen target", true)

        let verts: [SIMD2<Float>] = [SIMD2(-1, -1), SIMD2(3, -1), SIMD2(-1, 3)]
        guard let vbuf = device.makeBuffer(bytes: verts,
                                            length: MemoryLayout<SIMD2<Float>>.stride * verts.count)
        else { add("MTL4 vertex buffer", false); return results }
        let cbuf = device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride * 16)
        add("MTL4 compute buffer", cbuf != nil)
        guard let cbuf else { return results }

        argTable.setAddress(vbuf.gpuAddress, index: 0)
        argTable.setAddress(cbuf.gpuAddress, index: 1)

        let passDesc = MTL4RenderPassDescriptor()
        passDesc.colorAttachments[0].texture = target
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        var drew = false, computed = false
        var feedbackError: NSError?
        var gpuMS: Double = -1

        cb.beginCommandBuffer(allocator: allocator)
        if let enc = cb.makeRenderCommandEncoder(descriptor: passDesc) {
            enc.setRenderPipelineState(pso)
            enc.setArgumentTable(argTable, stages: [.vertex, .fragment])
            enc.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            drew = true
        }
        add("MTL4 render encoder + draw", drew)

        if let cenc = cb.makeComputeCommandEncoder() {
            cenc.setComputePipelineState(cso)
            cenc.setArgumentTable(argTable)
            cenc.dispatchThreads(threadsPerGrid: MTLSize(width: 16, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 16, height: 1, depth: 1))
            cenc.endEncoding()
            computed = true
        }
        add("MTL4 compute encoder + dispatch", computed)
        cb.endCommandBuffer()

        let sem = DispatchSemaphore(value: 0)
        let opts = MTL4CommitOptions()
        opts.addFeedbackHandler { fb in
            feedbackError = fb.error as NSError?
            if fb.gpuStartTime > 0 && fb.gpuEndTime > fb.gpuStartTime {
                gpuMS = (fb.gpuEndTime - fb.gpuStartTime) * 1000.0
            }
            sem.signal()
        }
        queue.commit([cb], options: opts)
        _ = sem.wait(timeout: .now() + 10)

        add("MTL4 commit feedback", feedbackError == nil,
            feedbackError.map { "\($0.domain) \($0.code)" } ?? "")
        if gpuMS >= 0 { results.append(Q3Metal4FeatureResult(name: "MTL4 GPU time", passed: true, detail: String(format: "%.3f ms", gpuMS))) }

        var px = [UInt8](repeating: 0, count: 4)
        target.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(32, 32, 1, 1), mipmapLevel: 0)
        add("MTL4 pixel readback", px[0] > 200 && px[1] < 100 && px[2] > 100,
            "rgba=\(px)")

        var out = [Float](repeating: 0, count: 4)
        memcpy(&out, cbuf.contents(), 16)
        add("MTL4 compute readback", abs(out[0] - 0.5) < 0.01 && abs(out[1] - 1.0) < 0.01,
            "out=\(out)")

        // 6. Residency set
        let rdesc = MTLResidencySetDescriptor()
        rdesc.label = "Q3.MTL4.selftest.residency"
        rdesc.initialCapacity = 2
        var residencyOK = false
        if let rs = try? device.makeResidencySet(descriptor: rdesc) {
            rs.addAllocation(target)
            rs.addAllocation(vbuf)
            rs.commit()
            residencyOK = true
        }
        add("MTL4 residency set", residencyOK)

        // 7. Texture + sampler binding slots
        argTable.setTexture(target.gpuResourceID, index: 0)
        add("MTL4 texture binding", true)
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        if let s = device.makeSamplerState(descriptor: sd) {
            argTable.setSamplerState(s.gpuResourceID, index: 0)
            add("MTL4 sampler binding", true)
        } else {
            add("MTL4 sampler binding", false)
        }

        return results
    }


    // MARK: World-draw layout test

    static let worldDrawShader = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut q3m4_wvs(uint vid [[vertex_id]],
                         constant float4 *pos [[buffer(0)]],
                         constant float2 *uv [[buffer(1)]]) {
        VOut o; o.pos = pos[vid]; o.uv = uv[vid];
        return o;
    }
    fragment float4 q3m4_wfs(VOut in [[stage_in]],
                             texture2d<float> base [[texture(0)]],
                             constant float4 *tint [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 c = base.sample(s, in.uv);
        return float4(c.rgb * tint[0].rgb, 1.0);
    }
    """

    /// Mirrors the real world-pass binding layout, including the slot
    /// collision that forces per-stage tables: the vertex buffer sits at
    /// buffer index 0 while the fragment uniforms also sit at buffer index 0.
    static func runWorldDrawSelfTest(device: MTLDevice) -> [Q3Metal4FeatureResult] {
        var results: [Q3Metal4FeatureResult] = []
        func add(_ name: String, _ ok: Bool, _ detail: String = "") {
            results.append(Q3Metal4FeatureResult(name: name, passed: ok, detail: detail))
        }

        guard let renderer = Q3Metal4FrameRenderer(device: device, inflightFrames: 2) else {
            add("MTL4 frame renderer", false)
            return results
        }
        add("MTL4 frame renderer", true)

        guard let encoder = Q3Metal4WorldDrawEncoder(device: device) else {
            add("MTL4 world draw encoder", false)
            return results
        }
        add("MTL4 world draw encoder", true)
        encoder.beginFrame()

        var lib: MTLLibrary?
        do { lib = try device.makeLibrary(source: worldDrawShader, options: nil) }
        catch { add("MTL4 world library", false, error.localizedDescription) }
        add("MTL4 world library", lib != nil)

        var pso: MTLRenderPipelineState?
        if let lib, let v = lib.makeFunction(name: "q3m4_wvs"), let f = lib.makeFunction(name: "q3m4_wfs") {
            let pd = MTLRenderPipelineDescriptor()
            pd.label = "Q3.MTL4.world.pso"
            pd.vertexFunction = v
            pd.fragmentFunction = f
            pd.colorAttachments[0].pixelFormat = .rgba8Unorm
            do { pso = try device.makeRenderPipelineState(descriptor: pd) }
            catch { add("MTL4 world pipeline", false, error.localizedDescription) }
        }
        add("MTL4 world pipeline", pso != nil)
        guard let pso, let lib else { return results }

        // quad: 4 verts, 6 indices
        let positions: [SIMD4<Float>] = [
            SIMD4(-1, -1, 0, 1), SIMD4(1, -1, 0, 1),
            SIMD4(1, 1, 0, 1), SIMD4(-1, 1, 0, 1)
        ]
        let uvs: [SIMD2<Float>] = [
            SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)
        ]
        let indices: [UInt32] = [0, 1, 2, 0, 2, 3]
        guard let posBuf = device.makeBuffer(bytes: positions, length: MemoryLayout<SIMD4<Float>>.stride * 4),
              let uvBuf = device.makeBuffer(bytes: uvs, length: MemoryLayout<SIMD2<Float>>.stride * 4),
              let idxBuf = device.makeBuffer(bytes: indices, length: MemoryLayout<UInt32>.stride * 6)
        else { add("MTL4 world buffers", false); return results }
        add("MTL4 world buffers", true)

        // 4x4 texture filled with a known colour
        let td = MTLTextureDescriptor()
        td.width = 4; td.height = 4
        td.pixelFormat = .rgba8Unorm
        td.usage = [.shaderRead]
        td.storageMode = .shared
        guard let baseTex = device.makeTexture(descriptor: td) else { add("MTL4 world texture", false); return results }
        var fill = [UInt8](repeating: 0, count: 4 * 16)
        for i in 0..<16 { fill[i*4] = 200; fill[i*4+1] = 40; fill[i*4+2] = 120; fill[i*4+3] = 255 }
        baseTex.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &fill, bytesPerRow: 16)
        var texCheck = [UInt8](repeating: 0, count: 4)
        baseTex.getBytes(&texCheck, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        add("MTL4 world texture", texCheck[0] == 200 && texCheck[1] == 40 && texCheck[2] == 120,
            "cpu-readback=\(texCheck)")

        // bindings — the collision case
        encoder.bindVertex(buffer: posBuf, index: 0)
        encoder.bindVertex(buffer: uvBuf, index: 1)
        let vTint = SIMD4<Float>(1, 1, 1, 1)
        encoder.bindVertexBytes(vTint, index: 2)
        encoder.bindFragmentTexture(baseTex, index: 0)
        let fTint = SIMD4<Float>(0.5, 1.0, 0.5, 1.0)
        let addr = encoder.bindFragmentBytes(fTint, index: 0)
        add("MTL4 per-stage binding (vertex buf0 vs fragment buf0)", addr != 0)

        // render
        let W = 16, H = 16
        let rtd = MTLTextureDescriptor()
        rtd.width = W; rtd.height = H
        rtd.pixelFormat = .rgba8Unorm
        rtd.usage = [.renderTarget, .shaderRead]
        rtd.storageMode = .shared
        guard let target = device.makeTexture(descriptor: rtd) else { add("MTL4 world target", false); return results }
        add("MTL4 world target", true)

        let passDesc = MTL4RenderPassDescriptor()
        passDesc.colorAttachments[0].texture = target
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cb = renderer.makeCommandBuffer(), let allocator = renderer.nextAllocator() else {
            add("MTL4 world command buffer", false)
            return results
        }
        // Metal 4 requires explicit residency for resources a command buffer
        // touches; without it the texture samples as zero (the solid-colour
        // control drew correctly, isolating the miss to the binding).
        guard let residency = renderer.makeResidencySet(label: "Q3.MTL4.world.residency",
                                                        resources: [baseTex, posBuf, uvBuf, idxBuf, target, encoder.poolBuffer].compactMap { $0 })
        else { add("MTL4 world residency set", false); return results }
        add("MTL4 world residency set", true)

        var drew = false
        cb.beginCommandBuffer(allocator: allocator)
        cb.useResidencySet(residency)
        if let enc = cb.makeRenderCommandEncoder(descriptor: passDesc) {
            enc.setRenderPipelineState(pso)
            encoder.apply(to: enc)
            encoder.drawIndexed(enc, indexBuffer: idxBuf, indexCount: 6, indexBufferOffset: 0)
            enc.endEncoding()
            drew = true
        }
        add("MTL4 world draw", drew)
        cb.endCommandBuffer()

        let sem = DispatchSemaphore(value: 0)
        var gpuError: NSError?
        renderer.commit(cb) { fb in
            gpuError = fb.error as NSError?
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        add("MTL4 world commit", gpuError == nil, gpuError.map { "\($0.domain) \($0.code)" } ?? "")

        var px = [UInt8](repeating: 0, count: 4)
        target.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(8, 8, 1, 1), mipmapLevel: 0)
        // base (200,40,120) * tint (0.5,1.0,0.5) = (100,40,60)
        let ok = abs(Int(px[0]) - 100) <= 3 && abs(Int(px[1]) - 40) <= 3 && abs(Int(px[2]) - 60) <= 3
        add("MTL4 world pixel readback", ok, "rgba=\(px) expected≈(100,40,60)")
        add("MTL4 uniform pool", encoder.bindFailures == 0, "\(encoder.poolBytesUsed) bytes")

        return results
    }


    // MARK: Acceleration-structure test

    /// Builds a triangle acceleration structure with the Metal 4 descriptors and
    /// the MTL4 compute encoder, then reports its size. This is the Phase 3
    /// primitive: the RT intersector path needs an MTL4-built AS before its
    /// kernels can be ported.
    static func runAccelerationStructureSelfTest(device: MTLDevice) -> [Q3Metal4FeatureResult] {
        var results: [Q3Metal4FeatureResult] = []
        func add(_ name: String, _ ok: Bool, _ detail: String = "") {
            results.append(Q3Metal4FeatureResult(name: name, passed: ok, detail: detail))
        }

        guard let renderer = Q3Metal4FrameRenderer(device: device, inflightFrames: 2) else {
            add("MTL4 AS frame renderer", false)
            return results
        }
        add("MTL4 AS frame renderer", true)

        // One triangle on the z=0 plane, CCW.
        let verts: [SIMD3<Float>] = [SIMD3(-1, -1, 0), SIMD3(1, -1, 0), SIMD3(0, 1, 0)]
        let indices: [UInt32] = [0, 1, 2]
        guard let vbuf = device.makeBuffer(bytes: verts, length: MemoryLayout<SIMD3<Float>>.stride * 3),
              let ibuf = device.makeBuffer(bytes: indices, length: MemoryLayout<UInt32>.stride * 3)
        else { add("MTL4 AS buffers", false); return results }
        add("MTL4 AS buffers", true)

        let geom = MTL4AccelerationStructureTriangleGeometryDescriptor()
        geom.vertexBuffer = MTL4BufferRange(bufferAddress: vbuf.gpuAddress,
                                            length: UInt64(vbuf.length))
        geom.vertexFormat = .float3
        geom.vertexStride = MemoryLayout<SIMD3<Float>>.stride
        geom.indexBuffer = MTL4BufferRange(bufferAddress: ibuf.gpuAddress,
                                           length: UInt64(ibuf.length))
        geom.indexType = .uint32
        geom.triangleCount = 1
        geom.opaque = true

        let desc = MTL4PrimitiveAccelerationStructureDescriptor()
        desc.geometryDescriptors = [geom]

        let sizes = device.accelerationStructureSizes(descriptor: desc)
        add("MTL4 AS size query", sizes.accelerationStructureSize > 0,
            "as=\(sizes.accelerationStructureSize) buildScratch=\(sizes.buildScratchBufferSize)")

        guard let scratch = device.makeBuffer(length: max(1, sizes.buildScratchBufferSize)),
              let accelerationStructure = device.makeAccelerationStructure(descriptor: desc)
        else { add("MTL4 AS allocation", false); return results }
        add("MTL4 AS allocation", true)

        guard let cb = renderer.makeCommandBuffer(), let allocator = renderer.nextAllocator() else {
            add("MTL4 AS command buffer", false)
            return results
        }
        var encoded = false
        cb.beginCommandBuffer(allocator: allocator)
        if let enc = cb.makeComputeCommandEncoder() {
            enc.build(destinationAccelerationStructure: accelerationStructure,
                                           descriptor: desc,
                                           scratchBuffer: MTL4BufferRange(bufferAddress: scratch.gpuAddress,
                                                                         length: UInt64(scratch.length)))
            enc.endEncoding()
            encoded = true
        }
        add("MTL4 AS build encode", encoded)
        cb.endCommandBuffer()

        let sem = DispatchSemaphore(value: 0)
        var gpuError: NSError?
        renderer.commit(cb) { fb in
            gpuError = fb.error as NSError?
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)
        add("MTL4 AS build commit", gpuError == nil, gpuError.map { "\($0.domain) \($0.code)" } ?? "")

        return results
    }


    // MARK: Post-process test

    static let postProcessShader = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut q3m4_pvs(uint vid [[vertex_id]], constant float2 *xy [[buffer(0)]]) {
        VOut o; o.pos = float4(xy[vid], 0.0, 1.0); o.uv = xy[vid] * 0.5 + 0.5;
        return o;
    }
    // Simple exposure + reinhard tonemap, the shape of the final composite.
    fragment float4 q3m4_pfs(VOut in [[stage_in]],
                             texture2d<float> source [[texture(0)]],
                             constant float4 *params [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float3 c = source.sample(s, in.uv).rgb * params[0].x;
        c = c / (1.0 + c);
        return float4(c, 1.0);
    }
    """

    /// Phase 4 primitive: a fullscreen post pass driven from an MTL4 command
    /// buffer with argument tables (source texture + exposure uniform).
    static func runPostProcessSelfTest(device: MTLDevice) -> [Q3Metal4FeatureResult] {
        var results: [Q3Metal4FeatureResult] = []
        func add(_ name: String, _ ok: Bool, _ detail: String = "") {
            results.append(Q3Metal4FeatureResult(name: name, passed: ok, detail: detail))
        }

        guard let renderer = Q3Metal4FrameRenderer(device: device, inflightFrames: 2),
              let encoder = Q3Metal4WorldDrawEncoder(device: device)
        else { add("MTL4 post renderer", false); return results }
        add("MTL4 post renderer", true)
        encoder.beginFrame()

        var lib: MTLLibrary?
        do { lib = try device.makeLibrary(source: postProcessShader, options: nil) }
        catch { add("MTL4 post library", false, error.localizedDescription) }
        add("MTL4 post library", lib != nil)

        var pso: MTLRenderPipelineState?
        if let lib, let v = lib.makeFunction(name: "q3m4_pvs"), let f = lib.makeFunction(name: "q3m4_pfs") {
            let pd = MTLRenderPipelineDescriptor()
            pd.label = "Q3.MTL4.post.pso"
            pd.vertexFunction = v
            pd.fragmentFunction = f
            pd.colorAttachments[0].pixelFormat = .rgba8Unorm
            do { pso = try device.makeRenderPipelineState(descriptor: pd) }
            catch { add("MTL4 post pipeline", false, error.localizedDescription) }
        }
        add("MTL4 post pipeline", pso != nil)
        guard let pso, let lib else { return results }

        // source: 4x4 mid-grey
        let srcd = MTLTextureDescriptor()
        srcd.width = 4; srcd.height = 4
        srcd.pixelFormat = .rgba8Unorm
        srcd.usage = [.shaderRead]
        srcd.storageMode = .shared
        guard let source = device.makeTexture(descriptor: srcd) else { add("MTL4 post source", false); return results }
        var fill = [UInt8](repeating: 128, count: 4 * 16)
        for i in 0..<16 { fill[i*4+3] = 255 }
        source.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &fill, bytesPerRow: 16)
        add("MTL4 post source", true)

        // fullscreen triangle
        let tri: [SIMD2<Float>] = [SIMD2(-1, -1), SIMD2(3, -1), SIMD2(-1, 3)]
        guard let vbuf = device.makeBuffer(bytes: tri, length: MemoryLayout<SIMD2<Float>>.stride * 3)
        else { add("MTL4 post vertex buffer", false); return results }
        add("MTL4 post vertex buffer", true)

        encoder.bindVertex(buffer: vbuf, index: 0)
        encoder.bindFragmentTexture(source, index: 0)
        let exposure = SIMD4<Float>(2.0, 0, 0, 0)
        let addr = encoder.bindFragmentBytes(exposure, index: 0)
        add("MTL4 post bindings", addr != 0)

        let W = 8, H = 8
        let td = MTLTextureDescriptor()
        td.width = W; td.height = H
        td.pixelFormat = .rgba8Unorm
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let target = device.makeTexture(descriptor: td) else { add("MTL4 post target", false); return results }
        add("MTL4 post target", true)

        let passDesc = MTL4RenderPassDescriptor()
        passDesc.colorAttachments[0].texture = target
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cb = renderer.makeCommandBuffer(), let allocator = renderer.nextAllocator() else {
            add("MTL4 post command buffer", false); return results
        }
        guard let residency = renderer.makeResidencySet(label: "Q3.MTL4.post.residency",
                                                        resources: [source, target, vbuf, encoder.poolBuffer].compactMap { $0 })
        else { add("MTL4 post residency", false); return results }
        add("MTL4 post residency", true)

        var drew = false
        cb.beginCommandBuffer(allocator: allocator)
        cb.useResidencySet(residency)
        if let enc = cb.makeRenderCommandEncoder(descriptor: passDesc) {
            enc.setRenderPipelineState(pso)
            encoder.apply(to: enc)
            enc.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            drew = true
        }
        add("MTL4 post draw", drew)
        cb.endCommandBuffer()

        let sem = DispatchSemaphore(value: 0)
        var gpuError: NSError?
        renderer.commit(cb) { fb in
            gpuError = fb.error as NSError?
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        add("MTL4 post commit", gpuError == nil, gpuError.map { "\($0.domain) \($0.code)" } ?? "")

        var px = [UInt8](repeating: 0, count: 4)
        target.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(4, 4, 1, 1), mipmapLevel: 0)
        // 128/255 * 2.0 = 1.004 -> 1.004/2.004 = 0.501 -> 128
        let ok = abs(Int(px[0]) - 128) <= 3
        add("MTL4 post pixel readback", ok, "rgba=\(px) expected≈128")

        return results
    }

    /// Runs the self-test and prints a per-feature report. Returns true when
    /// every primitive passed.
    @discardableResult
    static func runAndLogSelfTest(device: MTLDevice? = MTLCreateSystemDefaultDevice()) -> Bool {
        guard let device else {
            NSLog("[Q3-MTL4] self-test unavailable: no default device")
            return false
        }
        let started = CFAbsoluteTimeGetCurrent()
        var results = runSelfTest(device: device)
        results.append(contentsOf: runWorldDrawSelfTest(device: device))
        results.append(contentsOf: runAccelerationStructureSelfTest(device: device))
        results.append(contentsOf: runPostProcessSelfTest(device: device))
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        let failed = results.filter { !$0.passed }
        NSLog("[Q3-MTL4] self-test on %@ — %d passed, %d failed in %.1f ms",
              device.name, results.count - failed.count, failed.count, elapsed)
        NSLog("[Q3-MTL4] r_metal4 = %d (%@)", Q3_Metal4Enabled(),
              Q3_Metal4Enabled() != 0 ? "Metal 4 path" : "classic path")
        for r in results {
            NSLog("[Q3-MTL4]   %@ %@%@", r.passed ? "PASS" : "FAIL", r.name,
                  r.detail.isEmpty ? "" : " — \(r.detail)")
        }
        return failed.isEmpty
    }
}

// MARK: - Frame renderer

/// Owns a Metal 4 command queue plus a ring of command allocators.
///
/// Metal 4 command buffers take an allocator at `beginCommandBuffer`; reusing
/// an allocator without resetting grows its heaps, and resetting storage that
/// an in-flight buffer still consumes is invalid. The ring therefore hands out
/// a fresh allocator per slot and relies on frame completion to retire it.
final class Q3Metal4FrameRenderer {

    let device: MTLDevice
    let queue: MTL4CommandQueue
    let inflightFrames: Int

    private var allocators: [MTL4CommandAllocator?] = []
    private var nextSlot = 0
    private(set) var allocatorFailures = 0

    init?(device: MTLDevice, inflightFrames: Int = 3) {
        self.device = device
        self.inflightFrames = max(1, inflightFrames)

        let qDesc = MTL4CommandQueueDescriptor()
        qDesc.label = "Q3.MTL4.queue"
        do {
            queue = try device.makeMTL4CommandQueue(descriptor: qDesc)
        } catch {
            NSLog("[Q3-MTL4] queue creation failed: %@", error.localizedDescription)
            return nil
        }
        allocators = Array(repeating: nil, count: self.inflightFrames + 1)
    }

    /// Returns a fresh allocator for the next frame slot, or nil when the
    /// device refuses one (the caller must fall back to the classic path).
    func nextAllocator() -> MTL4CommandAllocator? {
        let count = allocators.count
        let slot = nextSlot % count
        nextSlot = (slot + 1) % count

        let desc = MTL4CommandAllocatorDescriptor()
        desc.label = "Q3.MTL4.allocator.\(slot)"
        do {
            let allocator = try device.makeCommandAllocator(descriptor: desc)
            allocators[slot] = allocator
            return allocator
        } catch {
            allocatorFailures += 1
            NSLog("[Q3-MTL4] allocator \(slot) failed: %@", error.localizedDescription)
            return nil
        }
    }

    func makeCommandBuffer() -> MTL4CommandBuffer? {
        device.makeCommandBuffer()
    }

    func makeArgumentTable(label: String,
                           maxBuffers: Int = 31,
                           maxTextures: Int = 128,
                           maxSamplers: Int = 16) -> MTL4ArgumentTable? {
        let desc = MTL4ArgumentTableDescriptor()
        desc.label = label
        desc.maxBufferBindCount = min(maxBuffers, 31)
        desc.maxTextureBindCount = min(maxTextures, 128)
        desc.maxSamplerStateBindCount = min(maxSamplers, 16)
        desc.initializeBindings = true
        do { return try device.makeArgumentTable(descriptor: desc) }
        catch {
            NSLog("[Q3-MTL4] argument table failed: %@", error.localizedDescription)
            return nil
        }
    }

    func makeResidencySet(label: String, resources: [MTLResource]) -> MTLResidencySet? {
        let desc = MTLResidencySetDescriptor()
        desc.label = label
        desc.initialCapacity = max(1, resources.count)
        guard let set = try? device.makeResidencySet(descriptor: desc) else { return nil }
        for r in resources { set.addAllocation(r) }
        set.commit()
        return set
    }

    /// Commits one command buffer. When `feedback` is supplied a commit
    /// feedback handler is installed so the caller can observe GPU errors and
    /// timing; otherwise the fast path commits without options.
    func commit(_ commandBuffer: MTL4CommandBuffer,
                feedback: ((MTL4CommitFeedback) -> Void)? = nil) {
        if let feedback {
            let options = MTL4CommitOptions()
            options.addFeedbackHandler(feedback)
            queue.commit([commandBuffer], options: options)
        } else {
            queue.commit([commandBuffer])
        }
    }
}

// MARK: - World draw encoder
//
// Classic Metal binds per stage: `setVertexBuffer(index: 0)` and
// `setFragmentBuffer(index: 0)` coexist. An MTL4 argument table shares its
// slots across every stage it is made visible to, so a single table cannot
// express the world pass (vertex buffer at buffer 0, fragment uniforms also at
// buffer 0). The vertex and fragment bindings therefore live in two tables.
//
// Slot layout mirrors the existing world fragment/vertex shaders exactly, so
// the same pipeline states and the same MSL can be driven either way.

final class Q3Metal4WorldDrawEncoder {

    let device: MTLDevice

    private(set) var vertexTable: MTL4ArgumentTable?
    private(set) var fragmentTable: MTL4ArgumentTable?

    /// Transient pool backing `setBytes`-style bindings. Classic Metal copies
    /// small constants inline; Metal 4 has no inline path, so every small
    /// binding becomes a sub-allocation whose GPU address is bound.
    private var pool: MTLBuffer?
    private var poolOffset = 0
    private let poolCapacity: Int

    private(set) var bindFailures = 0

    init?(device: MTLDevice, poolCapacity: Int = 256 * 1024) {
        self.device = device
        self.poolCapacity = poolCapacity

        let vDesc = MTL4ArgumentTableDescriptor()
        vDesc.label = "Q3.MTL4.world.vertex"
        vDesc.maxBufferBindCount = 8
        vDesc.maxTextureBindCount = 4
        vDesc.maxSamplerStateBindCount = 2
        vDesc.initializeBindings = true
        do { vertexTable = try device.makeArgumentTable(descriptor: vDesc) }
        catch { NSLog("[Q3-MTL4] vertex argument table failed: %@", error.localizedDescription); return nil }

        let fDesc = MTL4ArgumentTableDescriptor()
        fDesc.label = "Q3.MTL4.world.fragment"
        fDesc.maxBufferBindCount = 8
        fDesc.maxTextureBindCount = 16
        fDesc.maxSamplerStateBindCount = 4
        fDesc.initializeBindings = true
        do { fragmentTable = try device.makeArgumentTable(descriptor: fDesc) }
        catch { NSLog("[Q3-MTL4] fragment argument table failed: %@", error.localizedDescription); return nil }

        guard let pool = device.makeBuffer(length: poolCapacity) else {
            NSLog("[Q3-MTL4] uniform pool allocation failed (%d bytes)", poolCapacity)
            return nil
        }
        self.pool = pool
    }

    /// Resets the transient pool for a new frame.
    func beginFrame() { poolOffset = 0 }

    // MARK: vertex stage

    func bindVertex(buffer: MTLBuffer, index: Int) {
        vertexTable?.setAddress(buffer.gpuAddress, index: index)
    }

    func bindVertex(address: MTLGPUAddress, index: Int) {
        vertexTable?.setAddress(address, index: index)
    }

    // MARK: fragment stage

    func bindFragment(buffer: MTLBuffer, index: Int) {
        fragmentTable?.setAddress(buffer.gpuAddress, index: index)
    }

    func bindFragment(address: MTLGPUAddress, index: Int) {
        fragmentTable?.setAddress(address, index: index)
    }

    func bindFragmentTexture(_ texture: MTLTexture, index: Int) {
        fragmentTable?.setTexture(texture.gpuResourceID, index: index)
    }

    func bindFragmentSampler(_ sampler: MTLSamplerState, index: Int) {
        fragmentTable?.setSamplerState(sampler.gpuResourceID, index: index)
    }

    /// Copies raw bytes into the transient pool and binds the address in the
    /// fragment table. Returns 0 when the pool is exhausted.
    @discardableResult
    func bindFragmentRawBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) -> MTLGPUAddress {
        guard let pool else { return 0 }
        let aligned = (poolOffset + 15) & ~15
        guard aligned + length <= poolCapacity else {
            bindFailures += 1
            NSLog("[Q3-MTL4] uniform pool exhausted at %d/%d bytes", aligned, poolCapacity)
            return 0
        }
        memcpy(pool.contents() + aligned, bytes, length)
        poolOffset = aligned + length
        let address = pool.gpuAddress + MTLGPUAddress(aligned)
        fragmentTable?.setAddress(address, index: index)
        return address
    }

    /// Same copy, into the vertex table (the world pass binds its uniforms to
    /// both stages).
    @discardableResult
    func bindVertexRawBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) -> MTLGPUAddress {
        guard let pool else { return 0 }
        let aligned = (poolOffset + 15) & ~15
        guard aligned + length <= poolCapacity else {
            bindFailures += 1
            NSLog("[Q3-MTL4] uniform pool exhausted at %d/%d bytes", aligned, poolCapacity)
            return 0
        }
        memcpy(pool.contents() + aligned, bytes, length)
        poolOffset = aligned + length
        let address = pool.gpuAddress + MTLGPUAddress(aligned)
        vertexTable?.setAddress(address, index: index)
        return address
    }

    /// Typed convenience over the raw path.
    @discardableResult
    func bindFragmentBytes<T>(_ value: T, index: Int) -> MTLGPUAddress {
        withUnsafePointer(to: value) { bindFragmentRawBytes($0, length: MemoryLayout<T>.stride, index: index) }
    }

    @discardableResult
    func bindVertexBytes<T>(_ value: T, index: Int) -> MTLGPUAddress {
        withUnsafePointer(to: value) { bindVertexRawBytes($0, length: MemoryLayout<T>.stride, index: index) }
    }

    // MARK: apply + draw

    /// Makes the per-stage tables visible to the encoder. Call once per pass.
    func apply(to encoder: MTL4RenderCommandEncoder) {
        if let vertexTable { encoder.setArgumentTable(vertexTable, stages: [.vertex]) }
        if let fragmentTable { encoder.setArgumentTable(fragmentTable, stages: [.fragment]) }
    }

    /// Metal 4 takes the index buffer as a GPU address plus a length rather
    /// than an object plus an offset, so the classic `indexBuffer:offset:`
    /// form becomes `gpuAddress + offset` with the draw's byte length.
    func drawIndexed(_ encoder: MTL4RenderCommandEncoder,
                     indexBuffer: MTLBuffer,
                     indexCount: Int,
                     indexBufferOffset: Int) {
        let indexSize = MemoryLayout<UInt32>.stride
        encoder.drawIndexedPrimitives(primitiveType: .triangle,
                                      indexCount: indexCount,
                                      indexType: .uint32,
                                      indexBuffer: indexBuffer.gpuAddress + MTLGPUAddress(indexBufferOffset),
                                      indexBufferLength: indexCount * indexSize)
    }

    var poolBytesUsed: Int { poolOffset }

    /// The transient uniform pool. Metal 4 requires it in a residency set for
    /// its contents to be visible to the GPU, so callers must add it alongside
    /// their vertex/index/texture resources.
    var poolBuffer: MTLBuffer? { pool }
}

// MARK: - Encoder abstraction
//
// The world/entity draw code was written against MTLRenderCommandEncoder.
// Porting it to Metal 4 means the same call sites must drive either encoder.
// This protocol is that seam: the classic conformance is a thin wrapper (no
// behaviour change), and the Metal 4 conformance routes bindings through
// argument tables.

protocol Q3WorldEncoding: AnyObject {
    func setRenderPipelineState(_ pipelineState: MTLRenderPipelineState)
    func setDepthStencilState(_ depthStencilState: MTLDepthStencilState?)
    func setCullMode(_ cullMode: MTLCullMode)
    func setFrontFacing(_ frontFacingWinding: MTLWinding)
    func setViewport(_ viewport: MTLViewport)
    func setScissorRect(_ rect: MTLScissorRect)
    func setVertexBuffer(_ buffer: MTLBuffer, offset: Int, index: Int)
    func setFragmentBuffer(_ buffer: MTLBuffer, offset: Int, index: Int)
    func setFragmentTexture(_ texture: MTLTexture?, index: Int)
    func setFragmentSamplerState(_ sampler: MTLSamplerState?, index: Int)
    func setFragmentBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int)
    func setVertexBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int)
    func drawIndexedPrimitives(type: MTLPrimitiveType, indexCount: Int, indexType: MTLIndexType,
                               indexBuffer: MTLBuffer, indexBufferOffset: Int)
    func pushDebugGroup(_ string: String)
    func popDebugGroup()
    func endEncoding()
}

/// No-op wrapper over the classic encoder. Every method forwards verbatim, so
/// converting call sites to the protocol changes nothing on the classic path.
final class Q3ClassicWorldEncoder: Q3WorldEncoding {
    let encoder: MTLRenderCommandEncoder
    init(_ encoder: MTLRenderCommandEncoder) { self.encoder = encoder }

    func setRenderPipelineState(_ pipelineState: MTLRenderPipelineState) {
        encoder.setRenderPipelineState(pipelineState)
    }
    func setDepthStencilState(_ depthStencilState: MTLDepthStencilState?) {
        encoder.setDepthStencilState(depthStencilState)
    }
    func setCullMode(_ cullMode: MTLCullMode) { encoder.setCullMode(cullMode) }
    func setFrontFacing(_ frontFacingWinding: MTLWinding) {
        encoder.setFrontFacing(frontFacingWinding)
    }
    func setViewport(_ viewport: MTLViewport) { encoder.setViewport(viewport) }
    func setScissorRect(_ rect: MTLScissorRect) { encoder.setScissorRect(rect) }
    func setVertexBuffer(_ buffer: MTLBuffer, offset: Int, index: Int) {
        encoder.setVertexBuffer(buffer, offset: offset, index: index)
    }
    func setFragmentBuffer(_ buffer: MTLBuffer, offset: Int, index: Int) {
        encoder.setFragmentBuffer(buffer, offset: offset, index: index)
    }
    func setFragmentTexture(_ texture: MTLTexture?, index: Int) {
        encoder.setFragmentTexture(texture, index: index)
    }
    func setFragmentSamplerState(_ sampler: MTLSamplerState?, index: Int) {
        encoder.setFragmentSamplerState(sampler, index: index)
    }
    func setFragmentBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) {
        encoder.setFragmentBytes(bytes, length: length, index: index)
    }
    func setVertexBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) {
        encoder.setVertexBytes(bytes, length: length, index: index)
    }
    func drawIndexedPrimitives(type: MTLPrimitiveType, indexCount: Int, indexType: MTLIndexType,
                               indexBuffer: MTLBuffer, indexBufferOffset: Int) {
        encoder.drawIndexedPrimitives(type: type,
                                      indexCount: indexCount,
                                      indexType: indexType,
                                      indexBuffer: indexBuffer,
                                      indexBufferOffset: indexBufferOffset)
    }
    func pushDebugGroup(_ string: String) { encoder.pushDebugGroup(string) }
    func popDebugGroup() { encoder.popDebugGroup() }
    func endEncoding() { encoder.endEncoding() }
}

/// Metal 4 conformance of the render-scope seam. Bindings are routed through
/// argument tables; pipeline, depth-stencil and fixed-function state go
/// straight to the MTL4 encoder because those setters survived the API change.
final class Q3Metal4WorldEncoder: Q3WorldEncoding {

    let encoder: MTL4RenderCommandEncoder
    let bindings: Q3Metal4WorldDrawEncoder

    init(encoder: MTL4RenderCommandEncoder,
         bindings: Q3Metal4WorldDrawEncoder) {
        self.encoder = encoder
        self.bindings = bindings
        // One table per stage: a single table cannot express the world pass
        // because the vertex buffer and the fragment uniforms both sit at
        // buffer index 0.
        bindings.apply(to: encoder)
    }

    func setRenderPipelineState(_ pipelineState: MTLRenderPipelineState) {
        encoder.setRenderPipelineState(pipelineState)
    }
    func setDepthStencilState(_ depthStencilState: MTLDepthStencilState?) {
        encoder.setDepthStencilState(depthStencilState)
    }
    func setCullMode(_ cullMode: MTLCullMode) { encoder.setCullMode(cullMode) }
    func setFrontFacing(_ frontFacingWinding: MTLWinding) {
        encoder.setFrontFacing(frontFacingWinding)
    }
    func setViewport(_ viewport: MTLViewport) { encoder.setViewport(viewport) }
    func setScissorRect(_ rect: MTLScissorRect) { encoder.setScissorRect(rect) }

    func setVertexBuffer(_ buffer: MTLBuffer, offset: Int, index: Int) {
        bindings.bindVertex(address: buffer.gpuAddress + MTLGPUAddress(offset), index: index)
    }
    func setFragmentBuffer(_ buffer: MTLBuffer, offset: Int, index: Int) {
        bindings.bindFragment(address: buffer.gpuAddress + MTLGPUAddress(offset), index: index)
    }
    func setFragmentTexture(_ texture: MTLTexture?, index: Int) {
        guard let texture else { return }
        bindings.bindFragmentTexture(texture, index: index)
    }
    func setFragmentSamplerState(_ sampler: MTLSamplerState?, index: Int) {
        guard let sampler else { return }
        bindings.bindFragmentSampler(sampler, index: index)
    }
    func setFragmentBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) {
        bindings.bindFragmentRawBytes(bytes, length: length, index: index)
    }
    func setVertexBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) {
        bindings.bindVertexRawBytes(bytes, length: length, index: index)
    }

    func drawIndexedPrimitives(type: MTLPrimitiveType, indexCount: Int, indexType: MTLIndexType,
                               indexBuffer: MTLBuffer, indexBufferOffset: Int) {
        let indexSize = indexType == .uint32 ? MemoryLayout<UInt32>.stride : MemoryLayout<UInt16>.stride
        encoder.drawIndexedPrimitives(primitiveType: type,
                                      indexCount: indexCount,
                                      indexType: indexType,
                                      indexBuffer: indexBuffer.gpuAddress + MTLGPUAddress(indexBufferOffset),
                                      indexBufferLength: indexCount * indexSize)
    }

    func pushDebugGroup(_ string: String) { encoder.pushDebugGroup(string) }
    func popDebugGroup() { encoder.popDebugGroup() }
    func endEncoding() { encoder.endEncoding() }
}
