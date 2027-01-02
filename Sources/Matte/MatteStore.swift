import AVFoundation
import Metal
import Vision
import CoreImage
import VideoToolbox
import SwiftUI

struct MatteSettings: Codable, Equatable {
    var engine = 0   // 0 anime (IS-Net), 1 live action (Apple, iOS 17+)
    var feather = 0.1, choke = 0.0, snap = 0.6, temporal = 0.3
    var invert = false
}

/// Matte settings and the cached matte, shared with Depth & Light.
final class MatteStore: ObservableObject {
    static let shared = MatteStore()
    private static let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MinFx-matte.json")

    @Published var settings: MatteSettings = (try? JSONDecoder().decode(MatteSettings.self, from: Data(contentsOf: MatteStore.file)))
        ?? MatteSettings() {
        didSet { try? JSONEncoder().encode(settings).write(to: Self.file) }
    }
    @Published private(set) var clip: DepthClip?
    private var signature = ""

    private static func sign(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return url.lastPathComponent + "-\(size)"
    }
    func matte(for url: URL) -> DepthClip? { Self.sign(url) == signature ? clip : nil }
    func store(_ new: DepthClip?, for url: URL) {
        signature = Self.sign(url)
        clip = new
    }
}

private let side = 1024

private func appleMatte(_ frame: CVPixelBuffer) throws -> [Float] {
    var values = [Float](repeating: 0, count: side * side)
    guard #available(iOS 17.0, *) else { throw PipelineError("The Apple engine needs iOS 17 or later.") }
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cvPixelBuffer: frame, options: [:])
    try handler.perform([request])
    guard let found = request.results?.first else { return values }
    let mask = try found.generateScaledMaskForImage(forInstances: found.allInstances, from: handler)
    CVPixelBufferLockBaseAddress(mask, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
    let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
    let row = CVPixelBufferGetBytesPerRow(mask)
    guard let base = CVPixelBufferGetBaseAddress(mask) else { return values }
    for y in 0..<side {
        let line = base + (y * h / side) * row
        for x in 0..<side {
            values[y * side + x] = line.load(fromByteOffset: (x * w / side) * 4, as: Float.self)
        }
    }
    return values
}

func generateMatte(video: URL, settings: MatteSettings, progress: @escaping (Double) -> Void) async throws -> DepthClip {
    var anime: MatteEngine?
    if settings.engine == 0 {
        anime = try MatteEngine(modelDirectory: Bundle.main.bundleURL.appendingPathComponent("Matte"))
    }
    let source = try await ClipReader(video)
    let duration = try await AVURLAsset(url: video).load(.duration).seconds
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("matte")
    try? FileManager.default.removeItem(at: folder)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var clip = DepthClip(folder: folder)
    var previous: [Float16] = []
    var previousLuma: [Float] = []
    while let sample = source.output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        try autoreleasepool {
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
            let raw: [Float]
            if let anime {
                guard let data = anime.matte(for: frame), data.count == side * side * 4 else {
                    throw PipelineError("Matting failed. Try the Apple engine.")
                }
                raw = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            } else {
                raw = try appleMatte(frame)
            }
            var values: [Float16] = raw.map { (v: Float) -> Float16 in Float16(min(max(v, 0), 1)) }
            let luma = DepthEngine.luma(frame, width: side, height: side)
            if settings.temporal > 0, previous.count == values.count {
                let keep = Float16(settings.temporal * 0.7)
                // Motion gate: never carry an old matte over something that moved.
                for i in values.indices
                where abs(values[i] - previous[i]) < 0.25 && abs(luma[i] - previousLuma[i]) < 0.08 {
                    values[i] = previous[i] * keep + values[i] * (1 - keep)
                }
            }
            previous = values
            previousLuma = luma
            let map = DepthMap(width: side, height: side, values: values)
            try map.data().write(to: folder.appendingPathComponent("\(clip.count).bin"))
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            clip.times.append(time)
            clip.count += 1
            clip.width = side
            clip.height = side
            progress(min(1, time / max(duration, 0.001)))
        }
    }
    guard clip.count > 0 else { throw PipelineError("No frames decoded.") }
    return clip
}

private func makeTexture(_ device: MTLDevice, _ format: MTLPixelFormat, _ w: Int, _ h: Int) throws -> MTLTexture {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
    d.usage = [.shaderRead, .shaderWrite]
    guard let t = device.makeTexture(descriptor: d) else { throw PipelineError("Out of GPU memory.") }
    return t
}

/// Fast guided filter, choke, feather and invert, encoded into the caller's compute encoder.
final class MatteRefiner {
    private let device: MTLDevice
    private let states: [MTLComputePipelineState]

    init(device: MTLDevice) throws {
        self.device = device
        guard let library = device.makeDefaultLibrary() else { throw PipelineError("Metal setup failed.") }
        states = try ["matteCoefficients", "matteRefine", "matteFinish"].map { name in
            guard let function = library.makeFunction(name: name) else { throw PipelineError("Metal setup failed.") }
            return try device.makeComputePipelineState(function: function)
        }
    }

    func encode(_ encoder: MTLComputeCommandEncoder, image: MTLTexture, matte: DepthMap,
                settings: MatteSettings, width: Int, height: Int) throws -> MTLTexture {
        let low = try makeTexture(device, .r16Float, matte.width, matte.height)
        matte.values.withUnsafeBytes { bytes in
            low.replace(region: MTLRegionMake2D(0, 0, matte.width, matte.height), mipmapLevel: 0,
                        withBytes: bytes.baseAddress!, bytesPerRow: matte.width * 2)
        }
        let coefficients = try makeTexture(device, .rg16Float, max(1, width / 2), max(1, height / 2))
        let refined = try makeTexture(device, .r16Float, width, height)
        let final = try makeTexture(device, .r16Float, width, height)
        var params = SIMD4<Float>(Float(settings.snap), Float(settings.choke), Float(settings.feather),
                                  settings.invert ? 1 : 0)
        encoder.setBytes(&params, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        func run(_ state: MTLComputePipelineState, _ textures: [MTLTexture], _ output: MTLTexture) {
            encoder.setComputePipelineState(state)
            for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
            encoder.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        }
        run(states[0], [image, low, coefficients], coefficients)
        run(states[1], [image, coefficients, refined, low], refined)
        run(states[2], [image, refined, final], final)
        return final
    }
}

/// Overlay previews and the black-and-white matte export.
final class MatteRenderer {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let refiner: MatteRefiner
    private let overlay: MTLComputePipelineState
    private let context = CIContext()
    private var cache: CVMetalTextureCache?

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let function = device.makeDefaultLibrary()?.makeFunction(name: "matteOverlay")
        else { throw PipelineError("Metal setup failed.") }
        self.device = device
        self.queue = queue
        refiner = try MatteRefiner(device: device)
        overlay = try device.makeComputePipelineState(function: function)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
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

    func render(frame: CVPixelBuffer, matte: DepthMap, settings: MatteSettings, mode: Int, out: CVPixelBuffer) throws {
        let input = try wrap(frame), target = try wrap(out)
        guard let image = CVMetalTextureGetTexture(input), let output = CVMetalTextureGetTexture(target),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw PipelineError("Metal encoder failed.") }
        let refined = try refiner.encode(encoder, image: image, matte: matte, settings: settings,
                                         width: output.width, height: output.height)
        var selected = Int32(mode)
        encoder.setComputePipelineState(overlay)
        encoder.setTexture(image, index: 0)
        encoder.setTexture(refined, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setBytes(&selected, length: 4, index: 0)
        encoder.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime((input, target)) {}
        if let error = commands.error { throw error }
    }

    func preview(_ picture: CGImage, matte: DepthMap, settings: MatteSettings, mode: Int) throws -> CGImage {
        let source = try makeFrameBuffer(picture.width, picture.height)
        context.render(CIImage(cgImage: picture), to: source)
        let out = try makeFrameBuffer(picture.width, picture.height)
        try render(frame: source, matte: matte, settings: settings, mode: mode, out: out)
        var result: CGImage?
        VTCreateCGImageFromCVPixelBuffer(out, options: nil, imageOut: &result)
        guard let result else { throw PipelineError("Preview failed.") }
        return result
    }
}
