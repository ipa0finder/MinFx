/// Cubic-bezier ease: the "x1, y1, x2, y2" graph values.
struct Bezier: Hashable {
    var x1, y1, x2, y2: Double

    private func cubic(_ u: Double, _ a: Double, _ b: Double) -> Double {
        let v = 1 - u
        return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
    }

    private func parameter(atX x: Double) -> Double {
        var lo = 0.0, hi = 1.0
        for _ in 0..<30 {
            let u = (lo + hi) / 2
            if cubic(u, x1, x2) < x { lo = u } else { hi = u }
        }
        return (lo + hi) / 2
    }

    func value(at x: Double) -> Double { cubic(parameter(atX: x), y1, y2) }

    /// De Casteljau split that keeps the curve's shape.
    func split(atX x: Double) -> (left: Bezier, right: Bezier, y: Double) {
        let u = parameter(atX: x)
        func mix(_ a: (Double, Double), _ b: (Double, Double)) -> (Double, Double) {
            (a.0 + (b.0 - a.0) * u, a.1 + (b.1 - a.1) * u)
        }
        let p01 = mix((0, 0), (x1, y1)), p12 = mix((x1, y1), (x2, y2)), p23 = mix((x2, y2), (1, 1))
        let p012 = mix(p01, p12), p123 = mix(p12, p23)
        let p = mix(p012, p123)
        func ratio(_ n: Double, _ d: Double) -> Double { abs(d) < 1e-9 ? 0 : n / d }
        let left = Bezier(x1: ratio(p01.0, p.0), y1: ratio(p01.1, p.1),
                          x2: ratio(p012.0, p.0), y2: ratio(p012.1, p.1))
        let right = Bezier(x1: ratio(p123.0 - p.0, 1 - p.0), y1: ratio(p123.1 - p.1, 1 - p.1),
                           x2: ratio(p23.0 - p.0, 1 - p.0), y2: ratio(p23.1 - p.1, 1 - p.1))
        return (left, right, p.1)
    }

    var label: String {
        [x1, y1, x2, y2].map { String((($0 * 100).rounded()) / 100) }.joined(separator: ", ")
    }

    static let linear = Bezier(x1: 0, y1: 0, x2: 1, y2: 1)
    static let easyEase = Bezier(x1: 0.33, y1: 0, x2: 0.67, y2: 1)

    /// All 22 graphs from the reference video, in the order shown.
    static let presets: [Bezier] = {
        let table: [[Double]] = [
            [0.00, 0.00, 1.00, 1.00], [0.27, 0.83, 0.33, 0.73], [0.18, 0.68, 0.00, 0.76],
            [0.28, 1.00, 0.00, 0.91], [0.23, 0.41, 0.00, 0.93], [0.26, 0.96, 0.00, 0.87],
            [0.24, 0.70, 0.00, 0.84], [0.17, 0.17, 0.83, 0.83], [0.21, 0.81, 0.00, 0.91],
            [0.34, 0.28, 0.00, 0.85], [0.48, 0.06, 0.00, 0.90], [0.40, 0.82, 0.00, 0.89],
            [0.33, 0.00, 0.67, 1.00], [0.07, 0.98, 0.00, 0.86], [0.25, 0.43, 0.00, 0.92],
            [0.32, 0.69, 0.00, 0.93], [0.32, 0.65, 0.19, 0.93], [0.62, 0.88, 0.12, 0.98],
            [0.27, 0.99, 0.00, 0.96], [0.10, 0.96, 0.00, 0.98], [0.16, 0.94, 0.84, 0.02],
            [0.06, 0.45, 0.00, 0.95]
        ]
        return table.map { Bezier(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]) }
    }()
}

/// time = 0...1 of the OUTPUT, value = 0...1 of the SOURCE. `ease` and `flow` apply up to the next key.
struct RemapKey: Equatable {
    var time, value: Double
    var ease = Bezier.linear
    var flow = true   // false = no RIFE, step to the nearest source frame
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

    func firstTime(reaching v: Double) -> Double {
        var previous = 0.0
        for i in 0...2000 {
            let t = Double(i) / 2000
            if value(at: t) >= v - 1e-6 {
                var lo = previous, hi = t
                for _ in 0..<20 {
                    let mid = (lo + hi) / 2
                    if value(at: mid) < v { lo = mid } else { hi = mid }
                }
                return hi
            }
            previous = t
        }
        return 1
    }

    mutating func addKey(at t: Double) {
        guard keys.allSatisfy({ abs($0.time - t) > 0.002 }) else { return }
        let i = segment(at: t), a = keys[i], b = keys[i + 1]
        let parts = a.ease.split(atX: (t - a.time) / (b.time - a.time))
        let v = a.value + (b.value - a.value) * parts.y
        keys[i].ease = parts.left
        keys.insert(RemapKey(time: t, value: v, ease: parts.right, flow: a.flow), at: i + 1)
    }

    /// Values may go down: that plays in reverse.
    mutating func move(_ i: Int, time: Double, value: Double) {
        keys[i].value = min(max(value, 0), 1)
        guard i > 0, i < keys.count - 1 else { return }
        let low = keys[i - 1].time + 0.0001, high = keys[i + 1].time - 0.0001
        if low < high { keys[i].time = min(max(time, low), high) }
    }
}
