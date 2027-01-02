import SwiftUI
import AVFoundation

struct CurveShape: Shape {
    let ease: Bezier
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addCurve(to: CGPoint(x: r.maxX, y: r.minY),
                   control1: CGPoint(x: r.minX + ease.x1 * r.width, y: r.maxY - ease.y1 * r.height),
                   control2: CGPoint(x: r.minX + ease.x2 * r.width, y: r.maxY - ease.y2 * r.height))
        return p
    }
}

/// After Effects-style editor: preview, value/speed graph, keyframes, bezier handles, presets.
struct TimeRemapView: View {
    @Binding var curve: RemapCurve
    let video: URL?

    private enum Target { case playhead, key(Int), handle1, handle2 }
    @State private var playhead = 0.0
    @State private var selected = 0
    @State private var speedMode = false
    @State private var target: Target?
    @State private var preview: CGImage?
    private let pad = 20.0

    private var segment: Int { min(selected, curve.keys.count - 2) }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Color.black
                if let preview { Image(decorative: preview, scale: 1).resizable().scaledToFit() }
            }.frame(height: 180)

            HStack {
                Text(String(format: "out %.0f%%  →  source %.0f%%", playhead * 100, curve.value(at: playhead) * 100))
                    .font(.caption.monospacedDigit()).foregroundColor(.cyan)
                Spacer()
                Picker("", selection: $speedMode) {
                    Text("Value").tag(false); Text("Speed").tag(true)
                }.pickerStyle(.segmented).frame(width: 140)
            }

            GeometryReader { geo in
                Canvas { context, size in draw(context, size) }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { drag($0, geo.size) }
                        .onEnded { _ in target = nil })
            }
            .background(Color(white: 0.13))

            HStack {
                Button { curve.addKey(at: playhead); selected = curve.segment(at: playhead) } label: {
                    Label("Key", systemImage: "plus.diamond")
                }
                Button {
                    if selected > 0, selected < curve.keys.count - 1 {
                        curve.keys.remove(at: selected); selected -= 1
                    }
                } label: { Image(systemName: "minus.diamond") }
                Spacer()
                Button("Easy Ease") { curve.keys[segment].ease = .easyEase }
                Button("Linear") { curve.keys[segment].ease = .linear }
            }.font(.caption).buttonStyle(.bordered)

            Stepper(String(format: "Output length %.2f× source", curve.lengthScale),
                    value: $curve.lengthScale, in: 0.25...8, step: 0.25).font(.caption)

            ScrollView(.horizontal) {
                HStack {
                    ForEach(Bezier.presets, id: \.self) { preset in
                        Button { curve.keys[segment].ease = preset } label: {
                            VStack {
                                CurveShape(ease: preset).stroke(.yellow, lineWidth: 2)
                                    .frame(width: 56, height: 56).padding(4)
                                    .background(Color.black)
                                    .border(curve.keys[segment].ease == preset ? Color.cyan : .gray)
                                Text(preset.label).font(.system(size: 8)).foregroundColor(.white).frame(width: 70)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .navigationTitle("Time Remap")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Reset") { curve = RemapCurve(); selected = 0 } }
        .task(id: Int(curve.value(at: playhead) * 300)) { await loadPreview() }
    }

    private func point(_ t: Double, _ v: Double, _ size: CGSize) -> CGPoint {
        CGPoint(x: pad + t * (size.width - 2 * pad), y: size.height - pad - v * (size.height - 2 * pad))
    }

    private func handles(_ size: CGSize) -> (CGPoint, CGPoint) {
        let a = curve.keys[segment], b = curve.keys[segment + 1]
        let dt = b.time - a.time, dv = b.value - a.value
        return (point(a.time + a.ease.x1 * dt, a.value + a.ease.y1 * dv, size),
                point(a.time + a.ease.x2 * dt, a.value + a.ease.y2 * dv, size))
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        for i in 0...10 {
            let f = Double(i) / 10
            var grid = Path()
            grid.move(to: point(f, 0, size)); grid.addLine(to: point(f, 1, size))
            grid.move(to: point(0, f, size)); grid.addLine(to: point(1, f, size))
            context.stroke(grid, with: .color(.white.opacity(0.08)))
        }
        let samples = (0...200).map { Double($0) / 200 }
        var values = samples.map { curve.value(at: $0) }
        if speedMode {
            // percent of real time, scaled to fit
            let factor: Double = 200.0 / curve.lengthScale
            var speeds: [Double] = []
            for i in 0..<200 {
                let change: Double = values[i + 1] - values[i]
                speeds.append(change * factor)
            }
            let top = max(2, speeds.max() ?? 2)
            values = (speeds + [speeds[199]]).map { $0 / top }
            context.draw(Text(String(format: "%.0f%%", top * 100)).font(.caption2).foregroundColor(.gray),
                         at: CGPoint(x: 24, y: 10))
        }
        var line = Path()
        line.addLines(zip(samples, values).map { point($0.0, $0.1, size) })
        context.stroke(line, with: .color(speedMode ? .green : .white), lineWidth: 2)

        var head = Path()
        head.move(to: point(playhead, 0, size)); head.addLine(to: point(playhead, 1, size))
        context.stroke(head, with: .color(.cyan), lineWidth: 1.5)
        guard !speedMode else { return }

        let (h1, h2) = handles(size)
        let ends = [curve.keys[segment], curve.keys[segment + 1]].map { point($0.time, $0.value, size) }
        for (key, handle) in [(ends[0], h1), (ends[1], h2)] {
            var stem = Path()
            stem.move(to: key); stem.addLine(to: handle)
            context.stroke(stem, with: .color(.yellow))
            context.fill(Path(ellipseIn: CGRect(x: handle.x - 6, y: handle.y - 6, width: 12, height: 12)),
                         with: .color(.yellow))
        }
        for (i, key) in curve.keys.enumerated() {
            let c = point(key.time, key.value, size)
            context.fill(Path(CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)),
                         with: .color(i == selected ? .yellow : .gray))
        }
    }

    private func drag(_ gesture: DragGesture.Value, _ size: CGSize) {
        let width = Double(size.width), height = Double(size.height)
        let t: Double = min(max((Double(gesture.location.x) - pad) / (width - 2 * pad), 0), 1)
        let v: Double = min(max((height - pad - Double(gesture.location.y)) / (height - 2 * pad), 0), 1)
        if target == nil {
            func near(_ p: CGPoint) -> Bool {
                hypot(p.x - gesture.startLocation.x, p.y - gesture.startLocation.y) < 22
            }
            let (h1, h2) = handles(size)
            if !speedMode, near(h1) { target = .handle1 }
            else if !speedMode, near(h2) { target = .handle2 }
            else if !speedMode, let i = curve.keys.indices.first(where: {
                near(point(curve.keys[$0].time, curve.keys[$0].value, size))
            }) { target = .key(i); selected = i }
            else { target = .playhead }
        }
        let a = curve.keys[segment], b = curve.keys[segment + 1]
        let x = min(max((t - a.time) / (b.time - a.time), 0), 1)
        let y: Double? = b.value > a.value ? min(max((v - a.value) / (b.value - a.value), 0), 1) : nil
        switch target {
        case .playhead: playhead = t
        case .key(let i): curve.move(i, time: t, value: v)
        case .handle1:
            curve.keys[segment].ease.x1 = x
            if let y { curve.keys[segment].ease.y1 = y }
        case .handle2:
            curve.keys[segment].ease.x2 = x
            if let y { curve.keys[segment].ease.y2 = y }
        case nil: break
        }
    }

    private func loadPreview() async {
        guard let video else { return }
        let asset = AVURLAsset(url: video)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        guard let duration = try? await asset.load(.duration).seconds else { return }
        let seconds = min(curve.value(at: playhead) * duration, max(0, duration - 0.05))
        if let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) {
            preview = result.image
        }
    }
}
