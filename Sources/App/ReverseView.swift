import SwiftUI
import AVFoundation

struct ReverseView: View {
    @Binding var curve: RemapCurve
    let video: URL?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var scrubber = Scrubber()
    @State private var settings = ReverseSettings()
    @State private var duration = 0.0
    @State private var fps = 30.0
    @State private var thumbs: [CGImage] = []
    @State private var movingStart: Bool?

    private let turnarounds: [(String, Bezier)] = [
        ("Linear (Sharp)", .linear),
        ("Smooth Ease", .easyEase),
        ("Whip Rewind", Bezier(x1: 0.1, y1: 0.9, x2: 0.3, y2: 1)),
        ("Ramp Rewind", Bezier(x1: 0.7, y1: 0, x2: 0.9, y2: 0.1))
    ]

    private var result: RemapCurve { settings.compile(curve, duration: duration) }
    private var oneFrame: Double { duration > 0 ? 1 / (fps * duration) : 0.01 }

    var body: some View {
        Form {
            previewSection
            segmentSection
            modeSection
            timingSection
            curveSection
            flowSection
        }
        .navigationTitle("Reverse")
        .toolbar {
            Button("Apply") { curve = result; dismiss() }.disabled(duration <= 0)
        }
        .task { await load() }
        .task(id: settings) { await preview() }
    }

    private var previewSection: some View {
            Section("Preview") {
                PlayerView(player: scrubber.player).frame(height: 160)
                Canvas { context, size in
                    let compiled = result
                    let points: [CGPoint] = (0...150).map { (i: Int) -> CGPoint in
                        let t = Double(i) / 150
                        return CGPoint(x: t * Double(size.width),
                                       y: (1 - compiled.value(at: t)) * Double(size.height))
                    }
                    var line = Path()
                    line.addLines(points)
                    context.stroke(line, with: .color(.yellow), lineWidth: 2)
                }.frame(height: 90)
                Text("Output \(timecode(duration * result.lengthScale))").font(.caption)
            }
    }

    private var segmentSection: some View {
            Section("Segment") {
                strip.frame(height: 48)
                trim("Start", value: settings.start) { setStart(settings.start + $0 * oneFrame) }
                trim("End", value: settings.end) { setEnd(settings.end + $0 * oneFrame) }
            }
    }

    private var modeSection: some View {
            Section("Mode") {
                Picker("Mode", selection: $settings.mode) {
                    ForEach(ReverseSettings.Mode.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if settings.mode == .pingPong {
                    Stepper("Repeat \(settings.repeats)×", value: $settings.repeats, in: 1...5)
                }
            }
    }

    private var timingSection: some View {
            Section("Timing") {
                Text(String(format: "Reverse speed %.2f×", settings.speed))
                Slider(value: $settings.speed, in: 0.1...4)
                Text("Peak hold \(Int(settings.holdMS)) ms")
                Slider(value: $settings.holdMS, in: 0...500, step: 10)
            }
    }

    private var curveSection: some View {
            Section("Turnaround curve") {
                ForEach(turnarounds.indices, id: \.self) { i in
                    let item = turnarounds[i]
                    Button { settings.ease = item.1 } label: {
                        HStack {
                            Text(item.0)
                            Spacer()
                            if settings.ease == item.1 { Image(systemName: "checkmark") }
                        }
                    }
                }
                handle("x1", $settings.ease.x1)
                handle("y1", $settings.ease.y1)
                handle("x2", $settings.ease.x2)
                handle("y2", $settings.ease.y2)
            }
    }

    private var flowSection: some View {
            Section(footer: Text("The export has no audio track.")) {
                Toggle("Optical Flow (RIFE)", isOn: $settings.useRIFE)
            }
    }

    private func setStart(_ v: Double) { settings.start = min(max(v, 0), settings.end - oneFrame) }
    private func setEnd(_ v: Double) { settings.end = max(min(v, 1), settings.start + oneFrame) }

    private func handle(_ name: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(String(format: "%@ %.2f", name, value.wrappedValue)).font(.caption.monospacedDigit())
            Slider(value: value, in: 0...1)
        }
    }

    private func trim(_ name: String, value: Double, nudge: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(String(format: "%@ %.3f s", name, value * duration)).font(.caption.monospacedDigit())
            Spacer()
            Button("-1f") { nudge(-1) }
            Button("+1f") { nudge(1) }
        }.buttonStyle(.bordered)
    }

    private var strip: some View {
        GeometryReader { geo in
            let width = Double(geo.size.width)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(thumbs.indices, id: \.self) { i in
                        Image(decorative: thumbs[i], scale: 1).resizable().scaledToFill()
                            .frame(width: width / 8, height: 48).clipped()
                    }
                }
                Rectangle().stroke(Color.yellow, lineWidth: 3)
                    .frame(width: (settings.end - settings.start) * width)
                    .offset(x: settings.start * width)
            }
            .frame(width: width, height: 48, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    let t: Double = min(max(Double(gesture.location.x) / width, 0), 1)
                    let isStart = movingStart ?? (abs(t - settings.start) < abs(t - settings.end))
                    movingStart = isStart
                    if isStart { setStart(t) } else { setEnd(t) }
                    scrubber.show(t * duration)
                }
                .onEnded { _ in movingStart = nil })
        }
    }

    private func load() async {
        guard let video else { return }
        let asset = AVURLAsset(url: video)
        duration = (try? await asset.load(.duration).seconds) ?? 0
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let rate = try? await track.load(.nominalFrameRate), rate > 0 {
            fps = Double(rate)
        }
        scrubber.load(video)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        var images: [CGImage] = []
        for i in 0..<8 {
            let time = CMTime(seconds: duration * (Double(i) + 0.5) / 8, preferredTimescale: 600)
            if let found = try? await generator.image(at: time) { images.append(found.image) }
        }
        thumbs = images
    }

    /// Loops the selected segment as it will play: the compiled curve, forward and back.
    private func preview() async {
        try? await Task.sleep(nanoseconds: 400_000_000)
        while !Task.isCancelled {
            if duration > 0, movingStart == nil {
                let compiled = result
                let length = duration * compiled.lengthScale
                var t = compiled.firstTime(reaching: settings.start)
                let begin = Date()
                let first = t
                while !Task.isCancelled, t < 1, movingStart == nil {
                    scrubber.show(compiled.value(at: t) * duration)
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    t = first + Date().timeIntervalSince(begin) / length
                }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }
}
