/// MinFx's own knobs. Each one is defined by what this pipeline does with it.
struct FlowConfig: Sendable {
    enum StagePlan: String, CaseIterable, Identifiable {
        case direct    // one inference per output frame at any timestep
        case doubling  // 2x midpoint stages (2x, 2x, ...), then direct for any remainder
        var id: Self { self }
    }

    // Flow
    var workingScale: Float = 1            // clamped to 0.5...1
    var multiplier = 2                     // 2, 4 or 8: rendered frames per source frame at 1x speed
    var stagePlan = StagePlan.direct
    var slowmoTargetFPS: Double? = nil     // playback rate; nil = sourceFPS * multiplier (real time)

    // Pre-pass (independent of each other)
    var removeDeadFrames = false           // off by default for live action
    var maxDeadRun = 3                     // longer holds are kept
    var decimation = 1                     // 1 = off; 2, 3, 4 = keep every Nth source frame

    var doublingStages: Int { stagePlan == .doubling ? multiplier.trailingZeroBitCount : 0 }
}
