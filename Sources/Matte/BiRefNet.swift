import CoreML
import CoreImage

/// BiRefNet-lite (MIT), Core ML, 1024 px. CPU only, as the conversion's author recommends.
final class BiRefNet {
    private let model: MLModel
    private let context = CIContext(options: [.workingColorSpace: NSNull()])

    init() throws {
        guard #available(iOS 17.0, *) else { throw PipelineError("BiRefNet needs iOS 17 or later.") }
        guard let url = Bundle.main.url(forResource: "BiRefNetLite-1024-FP16Compute-FP32IO",
                                        withExtension: "mlmodelc", subdirectory: "Matte") else {
            throw PipelineError("BiRefNet is missing from this build.")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Soft matte, 0...1, row by row at 1024 x 1024.
    func matte(_ frame: CVPixelBuffer) throws -> [Float] {
        let side = 1024
        let small = try makeFrameBuffer(side, side)
        let image = CIImage(cvPixelBuffer: frame).transformed(by: CGAffineTransform(
            scaleX: CGFloat(side) / CGFloat(CVPixelBufferGetWidth(frame)),
            y: CGFloat(side) / CGFloat(CVPixelBufferGetHeight(frame))))
        context.render(image, to: small)

        let description = model.modelDescription
        guard let input = description.inputDescriptionsByName.first else { throw PipelineError("Bad model.") }
        let value: MLFeatureValue
        if input.value.type == .image {
            value = MLFeatureValue(pixelBuffer: small)
        } else {
            value = MLFeatureValue(multiArray: try tensor(small, side))
        }
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [input.key: value]))
        guard let array = result.featureNames.compactMap({ result.featureValue(for: $0)?.multiArrayValue }).first
        else { throw PipelineError("BiRefNet returned no matte.") }

        let strides = array.strides.map { $0.intValue }
        let rowStride = strides[strides.count - 2], step = strides[strides.count - 1]
        var out = [Float](repeating: 0, count: side * side)
        let half = array.dataType == .float16
        let pointer = array.dataPointer
        for y in 0..<side {
            for x in 0..<side {
                let i = y * rowStride + x * step
                out[y * side + x] = half ? Float(pointer.load(fromByteOffset: i * 2, as: Float16.self))
                                         : pointer.load(fromByteOffset: i * 4, as: Float.self)
            }
        }
        // Some conversions return logits rather than probabilities.
        if out.contains(where: { $0 < -0.01 || $0 > 1.01 }) {
            for i in out.indices { out[i] = 1 / (1 + exp(-out[i])) }
        }
        return out
    }

    private func tensor(_ buffer: CVPixelBuffer, _ side: Int) throws -> MLMultiArray {
        let shape = [1, 3, side, side].map { NSNumber(value: $0) }
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        let target = array.dataPointer.assumingMemoryBound(to: Float.self)
        let strides = array.strides.map { $0.intValue }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw PipelineError("No pixels.") }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        let mean: [Float] = [0.485, 0.456, 0.406], deviation: [Float] = [0.229, 0.224, 0.225]
        for c in 0..<3 {
            for y in 0..<side {
                for x in 0..<side {
                    let byte = Float(pixels[y * row + x * 4 + (2 - c)])   // BGRA -> RGB
                    target[c * strides[1] + y * strides[2] + x * strides[3]] = (byte / 255 - mean[c]) / deviation[c]
                }
            }
        }
        return array
    }
}
