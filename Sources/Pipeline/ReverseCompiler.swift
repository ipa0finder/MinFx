/// Turns the Reverse page's settings into ordinary keyframes on the main curve.
struct ReverseSettings: Equatable {
    enum Mode: String, CaseIterable, Identifiable {
        case inPlace = "In-Place", pingPong = "Ping-Pong", reverseFirst = "Rev → Fwd"
        var id: Self { self }
    }
    var start = 0.25, end = 0.75   // source fractions
    var mode = Mode.pingPong
    var repeats = 1
    var speed = 1.0
    var holdMS = 0.0
    var ease = Bezier.linear
    var useRIFE = true

    func compile(_ curve: RemapCurve, duration: Double) -> RemapCurve {
        guard duration > 0, end > start else { return curve }
        var base = curve
        let t0 = base.firstTime(reaching: start)
        base.addKey(at: t0)
        let t1 = base.firstTime(reaching: end)
        base.addKey(at: t1)
        let total = duration * curve.lengthScale   // seconds
        let span = (end - start) * duration

        func seconds(_ key: RemapKey, shift: Double = 0) -> RemapKey {
            var k = key
            k.time = key.time * total + shift
            return k
        }
        var keys = base.keys.filter { $0.time <= t0 + 0.002 }.map { seconds($0) }
        if mode == .pingPong {
            keys += base.keys.filter { $0.time > t0 + 0.002 && $0.time <= t1 + 0.002 }.map { seconds($0) }
        }
        func add(_ value: Double, after length: Double, ease: Bezier = .linear, flow: Bool = true) {
            keys[keys.count - 1].ease = ease
            keys[keys.count - 1].flow = flow
            keys.append(RemapKey(time: keys[keys.count - 1].time + length, value: value))
        }
        func jump() { add(end, after: 0.001, flow: false) }
        func turnAndReverse() {
            if holdMS > 0 { add(end, after: holdMS / 1000, flow: false) }
            add(start, after: span / speed, ease: ease, flow: useRIFE)
        }
        switch mode {
        case .inPlace:
            jump(); turnAndReverse(); jump()
        case .reverseFirst:
            jump(); turnAndReverse(); add(end, after: span)
        case .pingPong:
            for _ in 0..<repeats { turnAndReverse(); add(end, after: span) }
        }
        let tail = base.keys.filter { $0.time >= t1 - 0.002 }
        if let first = tail.first {
            keys[keys.count - 1].ease = first.ease
            keys[keys.count - 1].flow = first.flow
            let shift = keys[keys.count - 1].time - first.time * total
            keys += tail.dropFirst().map { seconds($0, shift: shift) }
        }
        let length = keys[keys.count - 1].time
        var result = curve
        result.keys = keys.map { key in
            var k = key
            k.time = key.time / length
            return k
        }
        result.lengthScale = length / duration
        return result
    }
}
