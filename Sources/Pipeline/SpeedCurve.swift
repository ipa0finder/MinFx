/// `time` is the 0...1 position in the SOURCE clip. Handles are flat (AE Easy Ease);
/// influence is the handle length.
struct SpeedKey {
    var time, speed: Double
    var inInfluence = 0.33, outInfluence = 0.33
}

struct SpeedCurve {
    var keys: [SpeedKey]   // sorted by time

    func speed(at t: Double) -> Double {
        guard let first = keys.first, let last = keys.last else { return 1 }
        if t <= first.time { return max(first.speed, 0.05) }
        if t >= last.time { return max(last.speed, 0.05) }
        let i = keys.lastIndex { $0.time <= t }!
        let a = keys[i], b = keys[i + 1]
        let x = (t - a.time) / (b.time - a.time)
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let u = (lo + hi) / 2
            if bezier(u, a.outInfluence, 1 - b.inInfluence) < x { lo = u } else { hi = u }
        }
        return max(a.speed + (b.speed - a.speed) * bezier(lo, 0, 1), 0.05)
    }

    private func bezier(_ u: Double, _ p1: Double, _ p2: Double) -> Double {
        let v = 1 - u
        return 3 * v * v * u * p1 + 3 * v * u * u * p2 + u * u * u
    }
}
