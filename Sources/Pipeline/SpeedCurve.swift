/// Cubic-bezier ease, same numbers as the usual "x1, y1, x2, y2" graph values.
struct Bezier: Hashable {
    var x1, y1, x2, y2: Double

    func value(at x: Double) -> Double {
        var lo = 0.0, hi = 1.0
        for _ in 0..<30 {
            let u = (lo + hi) / 2
            if cubic(u, x1, x2) < x { lo = u } else { hi = u }
        }
        return cubic((lo + hi) / 2, y1, y2)
    }

    private func cubic(_ u: Double, _ a: Double, _ b: Double) -> Double {
        let v = 1 - u
        return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
    }

    var label: String {
        [x1, y1, x2, y2].map { String((($0 * 100).rounded()) / 100) }.joined(separator: ", ")
    }

    static let linear = Bezier(x1: 0, y1: 0, x2: 1, y2: 1)
    static let easyEase = Bezier(x1: 0.33, y1: 0, x2: 0.67, y2: 1)
    static let presets: [Bezier] = {
        let table: [[Double]] = [
        [0.27, 0.83, 0.33, 0.73], [0.28, 1, 0, 0.91], [0.23, 0.41, 0, 0.93], [0.26, 0.96, 0, 0.87],
        [0.24, 0.70, 0, 0.84], [0.34, 0.28, 0, 0.85], [0.40, 0.82, 0, 0.89], [0.07, 0.98, 0, 0.86],
        [0.25, 0.43, 0, 0.92], [0.32, 0.69, 0, 0.93], [0.62, 0.88, 0.12, 0.98], [0.27, 0.99, 0, 0.96],
        [0.10, 0.96, 0, 0.98], [0.16, 0.94, 0.84, 0.02], [0.06, 0.45, 0, 0.95]
        ]
        return [linear, easyEase] + table.map { Bezier(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]) }
    }()
}

/// time = 0...1 of the OUTPUT, value = 0...1 of the SOURCE. `ease` shapes the segment to the next key.
struct RemapKey: Equatable {
    var time, value: Double
    var ease = Bezier.linear
}

struct RemapCurve: Equatable {
    var keys = [RemapKey(time: 0, value: 0), RemapKey(time: 1, value: 1)]
    var lengthScale = 1.0   // output length relative to the source

    func segment(at t: Double) -> Int {
        min(keys.lastIndex { $0.time <= t } ?? 0, keys.count - 2)
    }

    func value(at t: Double) -> Double {
        let i = segment(at: t), a = keys[i], b = keys[i + 1]
        let x = min(max((t - a.time) / (b.time - a.time), 0), 1)
        return a.value + (b.value - a.value) * a.ease.value(at: x)
    }

    mutating func addKey(at t: Double) {
        guard keys.allSatisfy({ abs($0.time - t) > 0.02 }) else { return }
        let i = segment(at: t)
        keys.insert(RemapKey(time: t, value: value(at: t), ease: keys[i].ease), at: i + 1)
    }

    /// Values never go backwards: the decoder streams forward only.
    mutating func move(_ i: Int, time: Double, value: Double) {
        let low = i > 0 ? keys[i - 1].value : 0
        let high = i < keys.count - 1 ? keys[i + 1].value : 1
        keys[i].value = min(max(value, low), high)
        if i > 0, i < keys.count - 1 {
            keys[i].time = min(max(time, keys[i - 1].time + 0.02), keys[i + 1].time - 0.02)
        }
    }
}
