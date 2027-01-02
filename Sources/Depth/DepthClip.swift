import AVFoundation
import Metal
import CoreImage
import VideoToolbox
import Vision

private struct ClipReader {
    let reader: AVAssetReader
    let output: AVAssetReaderVideoCompositionOutput
    let size: CGSize

    /// Frames come out upright, so depth, preview and export all share one orientation.
    init(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { throw PipelineError("No video track.") }
        let composition = AVVideoComposition(propertiesOf: asset)
        size = composition.renderSize
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true])
        output.videoComposition = composition
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? PipelineError("Decode failed.") }
    }
}

func makeFrameBuffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
    let attributes = [kCVPixelBufferMetalCompatibilityKey: true,
                      kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as [CFString: Any]
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
    guard let buffer else { throw PipelineError("Out of memory.") }
    return buffer
}

/// Per-clip depth sequence on disk.
struct DepthClip {
    let folder: URL
    var count = 0, width = 0, height = 0
    var times: [Double] = []

    func map(_ index: Int) throws -> DepthMap {
        let i = min(max(index, 0), count - 1)
        return try DepthMap.load(folder.appendingPathComponent("\(i).bin"), width: width, height: height)
    }

    func index(at seconds: Double) -> Int { times.lastIndex { $0 <= seconds + 0.001 } ?? 0 }

    static func generate(video: URL, smooth: Bool, progress: @escaping (Double) -> Void) async throws -> DepthClip {
        let engine = try DepthEngine()
        let source = try await ClipReader(video)
        let duration = try await AVURLAsset(url: video).load(.duration).seconds
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("depth")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var clip = DepthClip(folder: folder)
        while let sample = source.output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
                let map = try engine.depth(frame, smooth: smooth)
                try map.data().write(to: folder.appendingPathComponent("\(clip.count).bin"))
                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                clip.times.append(time)
                clip.count += 1
                clip.width = map.width
                clip.height = map.height
                progress(min(1, time / max(duration, 0.001)))
            }
        }
        if source.reader.status == .failed { throw source.reader.error ?? PipelineError("Decode failed.") }
        guard clip.count > 0 else { throw PipelineError("No frames decoded.") }
        return clip
    }

    func export(video: URL, settings: DepthSettings, view: Int, progress: @escaping (Double) -> Void) async throws -> URL {
        let source = try await ClipReader(video)
        let w = Int(source.size.width), h = Int(source.size.height)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("MinFx-depth.mp4")
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let sink = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: sink, sourcePixelBufferAttributes: nil)
        writer.add(sink)
        guard writer.startWriting() else { throw writer.error ?? PipelineError("Could not start.") }
        writer.startSession(atSourceTime: .zero)
        let relighter = try Relighter()
        var n = 0
        while let sample = source.output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            while !sink.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? PipelineError("Encoder failed.") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try autoreleasepool {
                guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
                let out = try makeFrameBuffer(w, h)
                var current = settings
                current.lights = settings.lights(at: CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                try relighter.render(frame: frame, depth: map(n), settings: current, view: view, out: out)
                guard adaptor.append(out, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample)) else {
                    throw writer.error ?? PipelineError("Append failed.")
                }
            }
            n += 1
            progress(Double(n) / Double(count))
        }
        sink.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? PipelineError("Export failed.") }
        return output
    }
}

private struct GPULight { var position, color, shape: SIMD4<Float> }
private struct GPUUniforms { var ambient, fog, fogShape, gray, info, mask: SIMD4<Float> }

private func float4(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> SIMD4<Float> {
    SIMD4<Float>(Float(a), Float(b), Float(c), Float(d))
}

final class Relighter {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let upsample, soften, relight: MTLComputePipelineState
    private var cache: CVMetalTextureCache?
    private let context = CIContext()
    private var maskedImage: CGImage?
    private var cachedMask: MTLTexture?

    init() throws {
        let failure = PipelineError("Metal setup failed.")
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let first = library.makeFunction(name: "depthUpsample"),
              let second = library.makeFunction(name: "relightFrame"),
              let middle = library.makeFunction(name: "depthSmooth") else { throw failure }
        self.device = device
        self.queue = queue
        upsample = try device.makeComputePipelineState(function: first)
        relight = try device.makeComputePipelineState(function: second)
        soften = try device.makeComputePipelineState(function: middle)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    private func texture(_ w: Int, _ h: Int) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        guard let t = device.makeTexture(descriptor: d) else { throw PipelineError("Out of GPU memory.") }
        return t
    }

    private func wrap(_ buffer: CVPixelBuffer) throws -> CVMetalTexture {
        let usage = [kCVMetalTextureUsage as String:
                     MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue] as CFDictionary
        var result: CVMetalTexture?
        if let cache {
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, usage, .bgra8Unorm,
                CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &result)
        }
        guard let result else { throw PipelineError("Texture creation failed.") }
        return result
    }

    private func byteTexture(_ w: Int, _ h: Int, _ bytes: [UInt8]) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        guard let t = device.makeTexture(descriptor: d) else { throw PipelineError("Out of GPU memory.") }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w)
        return t
    }

    /// Apple's on-device foreground mask (iOS 17+). Empty when no subject is found.
    private func subjectMask(_ frame: CVPixelBuffer) throws -> MTLTexture {
        if #available(iOS 17.0, *) {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: frame, options: [:])
            try handler.perform([request])
            if let found = request.results?.first {
                let mask = try found.generateScaledMaskForImage(forInstances: found.allInstances, from: handler)
                CVPixelBufferLockBaseAddress(mask, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
                let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
                let row = CVPixelBufferGetBytesPerRow(mask)
                if let base = CVPixelBufferGetBaseAddress(mask) {
                    var bytes = [UInt8](repeating: 0, count: w * h)
                    for y in 0..<h {
                        let line = base + y * row
                        for x in 0..<w {
                            let value = line.load(fromByteOffset: x * 4, as: Float.self)
                            bytes[y * w + x] = UInt8(min(max(value, 0), 1) * 255)
                        }
                    }
                    return try byteTexture(w, h, bytes)
                }
            }
        }
        return try byteTexture(1, 1, [0])
    }

    func render(frame: CVPixelBuffer, depth: DepthMap, settings s: DepthSettings, view: Int,
                out: CVPixelBuffer, maskKey: CGImage? = nil) throws {
        var maskMode = s.mask.mode
        if maskMode == 1, #unavailable(iOS 17.0) { maskMode = 2 }
        let subject: MTLTexture
        if maskMode != 1 {
            subject = try byteTexture(1, 1, [0])
        } else if let key = maskKey, key === maskedImage, let cached = cachedMask {
            subject = cached
        } else {
            subject = try subjectMask(frame)
            maskedImage = maskKey
            cachedMask = subject
        }
        let low = try texture(depth.width, depth.height)
        depth.values.withUnsafeBytes { bytes in
            low.replace(region: MTLRegionMake2D(0, 0, depth.width, depth.height), mipmapLevel: 0,
                        withBytes: bytes.baseAddress!, bytesPerRow: depth.width * 2)
        }
        let w = CVPixelBufferGetWidth(out), h = CVPixelBufferGetHeight(out)
        let full = try texture(w, h), soft = try texture(w, h)
        let input = try wrap(frame), target = try wrap(out)

        var uniforms = GPUUniforms(
            ambient: float4(s.ambient.r, s.ambient.g, s.ambient.b, s.ambientIntensity),
            fog: float4(s.fogColor.r, s.fogColor.g, s.fogColor.b, s.fogDensity),
            fogShape: float4(s.fogStart, s.fogFalloff, s.scatter, s.normalStrength),
            gray: float4(s.nearClip, s.farClip, s.gamma, s.invert ? 1 : 0),
            info: float4(Double(view), Double(min(s.lights.count, 4)), Double(w) / Double(h), 0),
            mask: float4(Double(maskMode), s.mask.background ? 1 : 0, s.mask.threshold,
                         max(s.mask.softness, 0.005)))
        var lights: [GPULight] = s.lights.prefix(4).map { l in
            GPULight(position: float4(l.x, l.y, l.z, l.directional ? 1 : 0),
                     color: float4(l.color.r, l.color.g, l.color.b, l.intensity),
                     shape: float4(l.radius, l.specular, l.rim, 0))
        }
        if lights.isEmpty { lights = [GPULight(position: .zero, color: .zero, shape: .zero)] }

        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw PipelineError("Metal encoder failed.") }
        let grid = MTLSize(width: w, height: h, depth: 1)
        let group = MTLSize(width: 16, height: 8, depth: 1)
        encoder.setComputePipelineState(upsample)
        encoder.setTexture(CVMetalTextureGetTexture(input), index: 0)
        encoder.setTexture(low, index: 1)
        encoder.setTexture(full, index: 2)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: group)
        encoder.setComputePipelineState(soften)
        encoder.setTexture(full, index: 1)
        encoder.setTexture(soft, index: 2)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: group)
        encoder.setComputePipelineState(relight)
        encoder.setTexture(soft, index: 3)
        encoder.setTexture(subject, index: 4)
        encoder.setTexture(full, index: 1)
        encoder.setTexture(CVMetalTextureGetTexture(target), index: 2)
        encoder.setBytes(&uniforms, length: MemoryLayout<GPUUniforms>.stride, index: 0)
        encoder.setBytes(&lights, length: MemoryLayout<GPULight>.stride * lights.count, index: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: group)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime((input, target)) {}
        if let error = commands.error { throw error }
    }

    /// One preview frame as a displayable image.
    func preview(_ image: CGImage, depth: DepthMap, settings: DepthSettings, view: Int) throws -> CGImage {
        let source = try makeFrameBuffer(image.width, image.height)
        context.render(CIImage(cgImage: image), to: source)
        let out = try makeFrameBuffer(image.width, image.height)
        try render(frame: source, depth: depth, settings: settings, view: view, out: out, maskKey: image)
        var result: CGImage?
        VTCreateCGImageFromCVPixelBuffer(out, options: nil, imageOut: &result)
        guard let result else { throw PipelineError("Preview failed.") }
        return result
    }
}
