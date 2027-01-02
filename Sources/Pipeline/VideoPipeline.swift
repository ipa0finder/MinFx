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

        let pixels: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true]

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

        guard writer.startWriting() else {
            throw writer.error ?? PipelineError("Could not start.")
        }
        writer.startSession(atSourceTime: .zero)

        // Ring buffer of decoded frames: about 200 MB, so backward spans don't re-decode every frame.
        let frameBytes = max(1, Int(size.width) * Int(size.height) * 4)
        let frames = FrameSource(asset: asset, track: track, pixels: pixels, config: config,
                                 fps: sourceFPS, capacity: min(48, max(8, 200_000_000 / frameBytes)))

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
        let first = try frames.pair(at: 0).0
        workWidth = max(64, Int(Float(CVPixelBufferGetWidth(first.buffer)) * scale))
        let start = first.pts
        let total = max(2, Int((duration * curve.lengthScale * renderRate).rounded()))
        var pairStart = -1.0
        status(3, 0)
        for n in 0..<total {
            try Task.checkCancellation()
            try autoreleasepool {
                let u = Double(n) / Double(total)
                let position = start + duration * curve.value(at: u)
                let (a, b) = try frames.pair(at: position)
                if a.pts != pairStart {
                    midpoints.removeAll()
                    compositor.flush()
                    pairStart = a.pts
                }
                let gap = b.pts - a.pts
                let t = gap > 0 ? Float(min(max((position - a.pts) / gap, 0), 1)) : 0
                var mid = a.buffer
                if !curve.keys[curve.segment(at: u)].flow || a.gate.isCut(to: b.gate) {
                    if t >= 0.5 { mid = b.buffer }   // stepped, or never blend across a cut
                } else if t > 0.999 {
                    mid = b.buffer
                } else if t > 0.001 {
                    mid = try interpolate(a.buffer, b.buffer, t)
                }
                try emit(a: a.buffer, b: b.buffer, mid: mid, t: t)
            }
            status(3, Double(n + 1) / Double(total))
        }
        status(4, 1)
        sink.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? PipelineError("Export failed.") }
    }
}

/// Decoded frames around any source time. Going backwards re-opens the reader one window earlier;
/// AVAssetReader decodes from the previous sync frame itself.
private final class FrameSource {
    private let asset: AVAsset
    private let track: AVAssetTrack
    private let pixels: [String: Any]
    private let config: FlowConfig
    private let fps: Double
    private let capacity: Int
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var ring: [Frame] = []
    private var openedAt = 0.0
    private var skipFirst = false
    private var ended = false
    private var dead = 0

    init(asset: AVAsset, track: AVAssetTrack, pixels: [String: Any], config: FlowConfig,
         fps: Double, capacity: Int) {
        self.asset = asset
        self.track = track
        self.pixels = pixels
        self.config = config
        self.fps = fps
        self.capacity = capacity
    }

    func pair(at s: Double) throws -> (Frame, Frame) {
        let window = Double(capacity - 4) * Double(max(1, config.decimation)) / fps
        let behind = openedAt > 0 && s < (ring.first?.pts ?? 0) - 0.0001
        let farAhead = !ended && s > (ring.last?.pts ?? 0) + window
        if reader == nil || behind || farAhead { try open(at: s - window) }
        while (ring.last?.pts ?? -Double.infinity) <= s, let frame = try next() {
            ring.append(frame)
            if ring.count > capacity { ring.removeFirst() }
        }
        guard !ring.isEmpty else { throw PipelineError("Could not decode a frame.") }
        let i = ring.lastIndex { $0.pts <= s } ?? 0
        return (ring[i], ring[min(i + 1, ring.count - 1)])
    }

    private func open(at time: Double) throws {
        reader?.cancelReading()
        ring = []
        let newReader = try AVAssetReader(asset: asset)
        let newOutput = AVAssetReaderTrackOutput(track: track, outputSettings: pixels)
        newOutput.alwaysCopiesSampleData = true
        newReader.add(newOutput)
        let from = max(0, time - 1 / fps)
        if from > 0 {
            newReader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 60_000),
                                              duration: .positiveInfinity)
        }
        guard newReader.startReading() else { throw newReader.error ?? PipelineError("Decode failed.") }
        reader = newReader
        output = newOutput
        openedAt = from
        skipFirst = from > 0   // its timestamp is clipped to the range start
        ended = false
        dead = 0
    }

    private func next() throws -> Frame? {
        while let sample = output?.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            if skipFirst { skipFirst = false; continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if config.decimation > 1, Int((pts * fps).rounded()) % config.decimation != 0 { continue }
            let gate = FrameGate(buffer)
            if config.removeDeadFrames, dead < config.maxDeadRun,
               let last = ring.last, last.gate.isDuplicate(of: gate) {
                dead += 1
                continue
            }
            dead = 0
            return Frame(buffer: buffer, pts: pts, gate: gate)
        }
        if reader?.status == .failed { throw reader?.error ?? PipelineError("Decode failed.") }
        ended = true
        return nil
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
