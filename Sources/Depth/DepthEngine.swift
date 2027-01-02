import CoreML
import Vision

struct DepthMap {
    var width, height: Int
    var values: [Float16]   // 0 = far, 1 = near

    func data() throws -> Data {
        let raw = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return try (raw as NSData).compressed(using: .lzfse) as Data
    }
    static func load(_ url: URL, width: Int, height: Int) throws -> DepthMap {
        let raw = try (try Data(contentsOf: url) as NSData).decompressed(using: .lzfse) as Data
        var values = [Float16](repeating: 0, count: width * height)
        _ = values.withUnsafeMutableBytes { raw.copyBytes(to: $0) }
        return DepthMap(width: width, height: height, values: values)
    }
}

/// Depth Anything V2 Small, plus MinFx's own temporal smoothing.
final class DepthEngine {
    private let request: VNCoreMLRequest
    private var previous: [Float16] = []
    private var range: (low: Float, high: Float)?

    init() throws {
        guard let url = Bundle.main.url(forResource: "DepthAnythingV2SmallF16", withExtension: "mlmodelc",
                                        subdirectory: "DepthModel") else {
            throw PipelineError("The depth model is missing from this build.")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try VNCoreMLModel(for: MLModel(contentsOf: url, configuration: configuration))
        request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill
    }

    func depth(_ frame: CVPixelBuffer, smooth: Bool) throws -> DepthMap {
        try VNImageRequestHandler(cvPixelBuffer: frame, options: [:]).perform([request])
        guard let out = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer else {
            throw PipelineError("Depth model returned nothing.")
        }
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let w = CVPixelBufferGetWidth(out), h = CVPixelBufferGetHeight(out)
        let row = CVPixelBufferGetBytesPerRow(out)
        let isHalf = CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_OneComponent16Half
        guard let base = CVPixelBufferGetBaseAddress(out) else { throw PipelineError("No depth data.") }
        var raw = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let line = base + y * row
            for x in 0..<w {
                raw[y * w + x] = isHalf ? Float(line.load(fromByteOffset: x * 2, as: Float16.self))
                                        : line.load(fromByteOffset: x * 4, as: Float.self)
            }
        }
        var low = raw.min() ?? 0, high = raw.max() ?? 1
        if smooth, let old = range {
            low = old.low * 0.8 + low * 0.2
            high = old.high * 0.8 + high * 0.2
        }
        range = (low, high)
        let scale: Float = 1 / max(high - low, 0.0001)
        var values: [Float16] = raw.map { (v: Float) -> Float16 in Float16(min(max((v - low) * scale, 0), 1)) }
        if smooth, previous.count == values.count {
            for i in values.indices where abs(values[i] - previous[i]) < 0.12 {
                values[i] = previous[i] * 0.6 + values[i] * 0.4   // large changes are motion: keep them
            }
        }
        previous = values
        return DepthMap(width: w, height: h, values: values)
    }
}
