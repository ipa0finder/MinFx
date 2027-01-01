import CoreVideo

/// Cheap 64x36 luma thumbnail used to gate RIFE. Thresholds are starting points; tune on real footage.
struct FrameGate {
    let luma: [Float]

    init(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        var out = [Float]()
        out.reserveCapacity(64 * 36)
        for y in 0..<36 {
            for x in 0..<64 {
                let i = (y * h / 36) * row + (x * w / 64) * 4
                let b = 0.0722 * Float(p[i]), g = 0.7152 * Float(p[i + 1]), r = 0.2126 * Float(p[i + 2])
                out.append((r + g + b) / 255)
            }
        }
        luma = out
    }

    private func diffs(_ o: FrameGate) -> (mean: Float, peak: Float) {
        var sum: Float = 0, peak: Float = 0
        for (a, b) in zip(luma, o.luma) { let d = abs(a - b); sum += d; peak = max(peak, d) }
        return (sum / Float(luma.count), peak)
    }

    func isDuplicate(of o: FrameGate) -> Bool {
        let d = diffs(o)
        return d.mean < 0.003 && d.peak < 0.03
    }

    func isCut(to o: FrameGate) -> Bool {
        var hist = [Float](repeating: 0, count: 32)
        for v in luma { hist[min(31, Int(v * 32))] += 1 }
        for v in o.luma { hist[min(31, Int(v * 32))] -= 1 }
        let distance = hist.reduce(0) { $0 + abs($1) } / Float(2 * luma.count)
        return distance > 0.5 && diffs(o).mean > 0.08
    }
}
