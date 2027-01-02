import AVFoundation
import Metal

struct PipelineError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Frame {
    let buffer: CVPixelBuffer
    let pts: Double
    let gate: FrameGate
}

/// AVAssetReader -> pre-pass -> ncnn RIFE -> Metal rgba16Float -> AVAssetWriter.
/// Streams frame by frame. Video only (audio is dropped).
enum VideoPipeline {
    static func render(input: URL, output: URL, modelDir: URL, config: FlowConfig, curve: RemapCurve,
                       status: @escaping (_ step: Int, _ progress: Double) -> Void) async throws {
        status(0, 0)
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw PipelineError("No video track.")
        }
        let (size, transform, nominalFPS) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let duration = try await asset.load(.duration).seconds

        let sourceFPS = nominalFPS > 0 ? Double(nominalFPS) : 30
        let renderRate = sourceFPS * Double(max(1, config.multiplier))   // frames per source second at 1x
        let playbackFPS = config.slowmoTargetFPS ?? renderRate

        let reader = try AVAssetReader(asset: asset)
        let pixels: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true]
        let source = AVAssetReaderTrackOutput(track: track, outputSettings: pixels)
        source.alwaysCopiesSampleData = false
        reader.add(source)

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let sink = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)])
        sink.transform = transform
        sink.expectsMediaDataInRealTime = false
        var poolAttrs = pixels
        poolAttrs[kCVPixelBufferWidthKey as String] = Int(size.width)
        poolAttrs[kCVPixelBufferHeightKey as String] = Int(size.height)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: sink,
                                                           sourcePixelBufferAttributes: poolAttrs)
        writer.add(sink)

        // One model resident at a time; released when this render ends.
        status(1, 0)
        let engine = try FlowEngine(modelDirectory: modelDir)
        defer { engine.unload() }
        status(2, 0)
        let compositor = try MetalCompositor(width: Int(size.width), height: Int(size.height))

        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? PipelineError("Could not start.")
        }
        writer.startSession(atSourceTime: .zero)

        // MARK: Pre-pass
        var readCount = 0
        func read() -> Frame? {
            autoreleasepool {
                guard let sample = source.copyNextSampleBuffer(),
                      let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
                readCount += 1
                return Frame(buffer: buffer, pts: CMSampleBufferGetPresentationTimeStamp(sample).seconds,
                             gate: FrameGate(buffer))
            }
        }
        // Skipped frames keep their timestamps' gap, so RIFE interpolates across it.
        // The last skipped frame is returned at end of file so the clip is not cut short.
        func nextKept(after a: Frame) -> Frame? {
            var held: Frame?
            var dead = 0
            while let f = read() {
                if (readCount - 1) % max(1, config.decimation) != 0 { held = f; continue }
                if config.removeDeadFrames, dead < config.maxDeadRun, a.gate.isDuplicate(of: f.gate) {
                    dead += 1
                    held = f
                    continue
                }
                return f
            }
            return held
        }

        // MARK: Flow
        // The flow pass is capped at a 1920 px long side to limit memory on 4K sources.
        let scale = min(max(config.workingScale, 0.5), 1, 1920 / Float(max(size.width, size.height)))
        var workWidth = 0
        var midpoints: [Int: CVPixelBuffer] = [:]   // doubling-stage cache for the current pair

        func rife(_ x: CVPixelBuffer, _ y: CVPixelBuffer, _ t: Float) throws -> CVPixelBuffer {
            // Same working size whether x is a source frame or an intermediate.
            let s = (Float(workWidth) + 0.5) / Float(CVPixelBufferGetWidth(x))
            guard let frame = engine.interpolate(x, y, timestep: t, scale: s) else {
                throw PipelineError("Interpolation failed (GPU or memory).")
            }
            return frame
        }
        func interpolate(_ a: CVPixelBuffer, _ b: CVPixelBuffer, _ time: Float) throws -> CVPixelBuffer {
            var lo = a, hi = b, t = time, node = 1
            for _ in 0..<config.doublingStages {
                let mid = try midpoints[node] ?? rife(lo, hi, 0.5)
                midpoints[node] = mid
                if t < 0.5 { hi = mid; t *= 2; node = node * 2 }
                else { lo = mid; t = t * 2 - 1; node = node * 2 + 1 }
                if t < 0.001 { return lo }
                if t > 0.999 { return hi }
            }
            return try rife(lo, hi, t)
        }

        // MARK: Encode
        var written: Int64 = 0
        func emit(a: CVPixelBuffer, b: CVPixelBuffer, mid: CVPixelBuffer, t: Float) throws {
            while !sink.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? PipelineError("Encoder failed.") }
                try Task.checkCancellation()
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard let pool = adaptor.pixelBufferPool else { throw PipelineError("No buffer pool.") }
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
            guard let out else { throw PipelineError("Out of video buffers.") }
            try compositor.process(a: a, b: b, mid: mid, out: out, t: t)
            let time = CMTime(seconds: Double(written) / playbackFPS, preferredTimescale: 60_000)
            guard adaptor.append(out, withPresentationTime: time) else {
                throw writer.error ?? PipelineError("Append failed.")
            }
            written += 1
        }

        // MARK: Loop
        guard var a = read() else { throw PipelineError("Video has no frames.") }
        workWidth = max(64, Int(Float(CVPixelBufferGetWidth(a.buffer)) * scale))
        let start = a.pts
        let total = max(2, Int((duration * curve.lengthScale * renderRate).rounded()))
        var n = 0   // output frame index
        status(3, 0)
        var next = nextKept(after: a)
        while let b = next {
            let cut = a.gate.isCut(to: b.gate)
            while n < total {
                let position = start + duration * curve.value(at: Double(n) / Double(total))
                if position >= b.pts { break }
                try Task.checkCancellation()
                try autoreleasepool {
                    let t = Float(max(0, (position - a.pts) / (b.pts - a.pts)))
                    var mid = a.buffer
                    if cut {
                        if t >= 0.5 { mid = b.buffer }   // never blend across a cut
                    } else if t > 0.999 {
                        mid = b.buffer
                    } else if t > 0.001 {
                        mid = try interpolate(a.buffer, b.buffer, t)
                    }
                    try emit(a: a.buffer, b: b.buffer, mid: mid, t: t)
                }
                n += 1
                status(3, Double(n) / Double(total))
            }
            if n >= total { break }
            midpoints.removeAll()
            a = b                  // drop the older frame before reading the next
            compositor.flush()
            next = nextKept(after: a)
        }
        if reader.status == .failed { throw reader.error ?? PipelineError("Decode failed.") }
        while n < total {   // hold the last frame for whatever the curve still asks for
            try Task.checkCancellation()
            try autoreleasepool { try emit(a: a.buffer, b: a.buffer, mid: a.buffer, t: 0) }
            n += 1
        }
        reader.cancelReading()
        status(4, 1)
        sink.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? PipelineError("Export failed.") }
    }
}

/// processFrame writes an rgba16Float working image; encodeFrame turns it into the 8-bit writer buffer.
final class MetalCompositor {
    private let queue: MTLCommandQueue
    private let effect, encode: MTLComputePipelineState
    private let working: MTLTexture
    private let cache: CVMetalTextureCache

    init(width: Int, height: Int) throws {
        let failure = PipelineError("Metal setup failed.")
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let effectFunction = library.makeFunction(name: "processFrame"),
              let encodeFunction = library.makeFunction(name: "encodeFrame") else { throw failure }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        var made: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &made)
        guard let made, let working = device.makeTexture(descriptor: descriptor) else { throw failure }
        self.queue = queue
        self.working = working
        cache = made
        effect = try device.makeComputePipelineState(function: effectFunction)
        encode = try device.makeComputePipelineState(function: encodeFunction)
    }

    func process(a: CVPixelBuffer, b: CVPixelBuffer, mid: CVPixelBuffer, out: CVPixelBuffer, t: Float) throws {
        let usage = [kCVMetalTextureUsage as String:
                     MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue] as CFDictionary
        let refs: [CVMetalTexture] = try [a, b, mid, out].map { pb in
            var ref: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, usage, .bgra8Unorm,
                CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &ref)
            guard let ref else { throw PipelineError("Texture creation failed.") }
            return ref
        }
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw PipelineError("Metal encoder failed.") }
        let grid = MTLSize(width: working.width, height: working.height, depth: 1)
        func dispatch(_ state: MTLComputePipelineState, _ textures: [MTLTexture?]) {
            encoder.setComputePipelineState(state)
            for (i, texture) in textures.enumerated() { encoder.setTexture(texture, index: i) }
            encoder.dispatchThreads(grid, threadsPerThreadgroup:
                MTLSize(width: state.threadExecutionWidth, height: 8, depth: 1))
        }
        var t = t
        encoder.setBytes(&t, length: MemoryLayout<Float>.size, index: 0)
        dispatch(effect, refs[0..<3].map { CVMetalTextureGetTexture($0) } + [working])
        dispatch(encode, [working, CVMetalTextureGetTexture(refs[3])])
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime(refs) {}
        if let error = commands.error { throw error }
    }

    func flush() { CVMetalTextureCacheFlush(cache, 0) }
}
