import SwiftUI
import AVFoundation

struct CurveShape: Shape {
    let ease: Bezier
    func path(in r: CGRect) -> Path {
        let w = Double(r.width), h = Double(r.height), x = Double(r.minX), y = Double(r.maxY)
        var p = Path()
        p.move(to: CGPoint(x: x, y: y))
        p.addCurve(to: CGPoint(x: x + w, y: y - h),
                   control1: CGPoint(x: x + ease.x1 * w, y: y - ease.y1 * h),
                   control2: CGPoint(x: x + ease.x2 * w, y: y - ease.y2 * h))
        return p
    }
}

/// Seeks one at a time so playback and scrubbing (including backwards) stay responsive.
final class Scrubber: ObservableObject {
    let player = AVPlayer()
    private var wanted: Double?
    private var busy = false
    private var loaded: URL?

    func load(_ url: URL?) {
        guard let url, url != loaded else { return }
        loaded = url
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
    }

    func show(_ seconds: Double) {
        wanted = seconds
        step()
    }

    private func step() {
        guard !busy, let seconds = wanted, player.currentItem != nil else { return }
        wanted = nil
        busy = true
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 60_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.busy = false
                self?.step()
            }
        }
    }
}

struct PlayerView: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        (view.layer as? AVPlayerLayer)?.player = player
        return view
    }
    func updateUIView(_ view: Surface, context: Context) {}
}

func timecode(_ seconds: Double) -> String {
    let frames = Int((seconds * 30).rounded())
    return String(format: "%d:%02d:%02d", frames / 1800, (frames / 30) % 60, frames % 30)
}

/// After Effects-style graph with a Node Video-style keyframe timeline.
struct TimeRemapView: View {
    @Binding var curve: RemapCurve
    let video: URL?

    private enum Target { case playhead, key(Int), handle1, handle2 }
    @StateObject private var scrubber = Scrubber()
    @State private var duration = 0.0
    @State private var playhead = 0.0
    @State private var playing = false
    @State private var selected = 0
    @State private var speedMode = false
    @State private var target: Target?
    @State private var showPresets = false
    private let pad = 20.0

    private var segment: Int { max(0, min(selected, curve.keys.count - 2)) }
    private var outputSeconds: Double { duration * curve.lengthScale }

    var body: some View {
        VStack(spacing: 6) {
            PlayerView(player: scrubber.player).frame(height: 170).background(Color.black)
            transport
            timeline.frame(height: 46)
            GeometryReader { geo in
                Canvas { context, size in draw(context, size) }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { drag($0, geo.size) }
                        .onEnded { _ in target = nil })
            }
            .background(Color(white: 0.13))
            keyToolbar
            bottomBar
        }
        .padding(.horizontal, 10)
        .navigationTitle("Time Remap")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Reset") { curve = RemapCurve(); selected = 0; playhead = 0 } }
        .sheet(isPresented: $showPresets) { presetGrid }
        .task {
            guard let video else { return }
            duration = (try? await AVURLAsset(url: video).load(.duration).seconds) ?? 0
            scrubber.load(video)
            refresh()
        }
        .task(id: playing) { await play() }
        .onChange(of: curve.value(at: playhead)) { _ in refresh() }
        .onDisappear { playing = false }
    }

    private var bottomBar: some View {
            HStack {
                Button { showPresets = true } label: {
                    HStack {
                        CurveShape(ease: curve.keys[segment].ease).stroke(.yellow, lineWidth: 2)
                            .frame(width: 34, height: 34).padding(4).background(Color.black).border(.gray)
                        VStack(alignment: .leading) {
                            Text("GRAPH VALUE").foregroundColor(.orange)
                            Text(curve.keys[segment].ease.label).foregroundColor(.white)
                        }.font(.system(size: 9, weight: .bold))
                    }
                }
                Spacer()
                Stepper(String(format: "%.2f× length", curve.lengthScale),
                        value: $curve.lengthScale, in: 0.25...40, step: 0.25)
                    .font(.caption).fixedSize()
            }
    }

    private func refresh() { scrubber.show(curve.value(at: playhead) * duration) }

    private func play() async {
        guard playing, outputSeconds > 0 else { return }
        if playhead >= 1 { playhead = 0 }
        var last = Date()
        while playing, !Task.isCancelled, playhead < 1 {
            try? await Task.sleep(nanoseconds: 33_000_000)
            let now = Date()
            playhead = min(1, playhead + now.timeIntervalSince(last) / outputSeconds)
            last = now
        }
        if playhead >= 1 { playing = false }
    }

    private var transport: some View {
        HStack(spacing: 22) {
            Text(timecode(playhead * outputSeconds)).foregroundColor(.cyan).font(.caption.monospacedDigit())
            Spacer()
            Button { playhead = curve.keys.last { $0.time < playhead - 0.001 }?.time ?? 0 } label: {
                Image(systemName: "backward.end.fill")
            }
            Button { playing.toggle() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.title2)
            }.disabled(duration <= 0)
            Button { playhead = curve.keys.first { $0.time > playhead + 0.001 }?.time ?? 1 } label: {
                Image(systemName: "forward.end.fill")
            }
            Spacer()
            Picker("", selection: $speedMode) {
                Text("Value").tag(false); Text("Speed").tag(true)
            }.pickerStyle(.segmented).frame(width: 120)
        }
    }

    private var timeline: some View {
        GeometryReader { geo in
            Canvas { context, size in
                let w = Double(size.width) - 12
                var dashes = Path()
                dashes.move(to: CGPoint(x: 6, y: 11)); dashes.addLine(to: CGPoint(x: 6 + w, y: 11))
                context.stroke(dashes, with: .color(.gray), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                for (i, key) in curve.keys.enumerated() {
                    let x = 6 + key.time * w
                    var diamond = Path()
                    diamond.addLines([CGPoint(x: x, y: 4), CGPoint(x: x + 7, y: 11),
                                      CGPoint(x: x, y: 18), CGPoint(x: x - 7, y: 11)])
                    diamond.closeSubpath()
                    context.fill(diamond, with: .color(i == selected ? .yellow : .white))
                }
                context.fill(Path(CGRect(x: 0, y: 22, width: Double(size.width), height: 24)),
                             with: .color(Color(red: 0.3, green: 0.36, blue: 0.14)))
                for i in 0...20 {
                    let x = 6 + Double(i) / 20 * w
                    context.fill(Path(CGRect(x: x, y: i % 10 == 0 ? 36 : 40, width: 1, height: 10)),
                                 with: .color(.white))
                }
                for f in [0.0, 0.5, 1.0] {
                    context.draw(Text(timecode(f * outputSeconds)).font(.system(size: 9)).foregroundColor(.white),
                                 at: CGPoint(x: 28 + f * (w - 44), y: 29))
                }
                context.fill(Path(CGRect(x: 5 + playhead * w, y: 0, width: 2, height: 46)), with: .color(.cyan))
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                let w = Double(geo.size.width) - 12
                let t: Double = min(max((Double(gesture.location.x) - 6) / w, 0), 1)
                playing = false
                if let i = curve.keys.indices.first(where: { abs(curve.keys[$0].time - t) * w < 10 }) {
                    selected = i
                    playhead = curve.keys[i].time
                } else {
                    playhead = t
                }
            })
        }
    }

    private var keyToolbar: some View {
        HStack(spacing: 5) {
            Button {
                curve.addKey(at: playhead)
                selected = curve.segment(at: playhead)
            } label: { Image(systemName: "plus.diamond") }
            Button {
                if selected > 0, selected < curve.keys.count - 1 {
                    curve.keys.remove(at: selected)
                    selected -= 1
                }
            } label: { Image(systemName: "minus.diamond") }
            NavigationLink {
                ReverseView(curve: $curve, video: video)
            } label: { Label("Reverse", systemImage: "arrow.triangle.2.circlepath") }
            Spacer(minLength: 0)
            Button("Easy Ease") { curve.keys[segment].ease = .easyEase }
            Button("Linear") { curve.keys[segment].ease = .linear }
        }
        .font(.caption).lineLimit(1).buttonStyle(.bordered)
    }

    private var presetGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 12) {
                ForEach(Bezier.presets, id: \.self) { preset in
                    Button {
                        curve.keys[segment].ease = preset
                        showPresets = false
                    } label: {
                        VStack {
                            CurveShape(ease: preset).stroke(.yellow, lineWidth: 2)
                                .frame(width: 80, height: 80).padding(5).background(Color.black)
                                .border(curve.keys[segment].ease == preset ? Color.cyan : .gray)
                            Text(preset.label).font(.system(size: 9)).foregroundColor(.white)
                        }
                    }
                }
            }.padding()
        }
        .presentationDetents([.medium, .large])
    }

    private func point(_ t: Double, _ v: Double, _ size: CGSize) -> CGPoint {
        let w = Double(size.width), h = Double(size.height)
        return CGPoint(x: pad + t * (w - 2 * pad), y: h - pad - v * (h - 2 * pad))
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
        let samples: [Double] = (0...200).map { Double($0) / 200 }
        var values: [Double] = samples.map { curve.value(at: $0) }
        if speedMode {
            // middle line = freeze, below it = reverse
            let factor: Double = 200.0 / curve.lengthScale
            var speeds: [Double] = []
            for i in 0..<200 {
                let change: Double = values[i + 1] - values[i]
                speeds.append(change * factor)
            }
            speeds.append(speeds[199])
            let peak: Double = speeds.map { abs($0) }.max() ?? 2
            let top: Double = min(8, max(2, peak))
            values = speeds.map { (s: Double) -> Double in 0.5 + 0.5 * min(max(s / top, -1), 1) }
            context.draw(Text(String(format: "±%.0f%%", top * 100)).font(.caption2).foregroundColor(.gray),
                         at: CGPoint(x: 28, y: 10))
        }
        var line = Path()
        line.addLines(zip(samples, values).map { point($0.0, $0.1, size) })
        context.stroke(line, with: .color(speedMode ? .green : .white), lineWidth: 2)

        var head = Path()
        head.move(to: point(playhead, 0, size)); head.addLine(to: point(playhead, 1, size))
        context.stroke(head, with: .color(.cyan), lineWidth: 1.5)
        guard !speedMode else { return }

        let (h1, h2) = handles(size)
        let startKey = curve.keys[segment], endKey = curve.keys[segment + 1]
        let pairs: [(CGPoint, CGPoint)] = [(point(startKey.time, startKey.value, size), h1),
                                           (point(endKey.time, endKey.value, size), h2)]
        for (key, handle) in pairs {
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
            else { target = .playhead; playing = false }
        }
        let a = curve.keys[segment], b = curve.keys[segment + 1]
        let x: Double = min(max((t - a.time) / (b.time - a.time), 0), 1)
        let y: Double? = b.value != a.value ? min(max((v - a.value) / (b.value - a.value), 0), 1) : nil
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
}
