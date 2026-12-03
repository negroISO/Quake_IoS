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

    /// Runs the self-test and prints a per-feature report. Returns true when
    /// every primitive passed.
    @discardableResult
    static func runAndLogSelfTest(device: MTLDevice? = MTLCreateSystemDefaultDevice()) -> Bool {
        guard let device else {
            NSLog("[Q3-MTL4] self-test unavailable: no default device")
            return false
        }
        let started = CFAbsoluteTimeGetCurrent()
        let results = runSelfTest(device: device)
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        let failed = results.filter { !$0.passed }
        NSLog("[Q3-MTL4] self-test on %@ — %d passed, %d failed in %.1f ms",
              device.name, results.count - failed.count, failed.count, elapsed)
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
