import SwiftUI

/// Digital-rain render screen with a live step list.
struct RenderView: View {
    static let steps = ["Reading video", "Loading RIFE model", "Preparing GPU",
                        "Interpolating frames", "Writing file"]
    let step: Int
    let progress: Double
    let cancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            rain.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(Self.steps.enumerated()), id: \.offset) { i, name in
                    Text("\(i < step ? "✓" : i == step ? ">" : "·") \(name)")
                        .foregroundColor(i <= step ? .green : .gray)
                }
                ProgressView(value: progress).tint(.green)
                Text("\(Int(progress * 100))%").foregroundColor(.green)
                Button("Cancel", role: .destructive, action: cancel)
            }
            .font(.system(.body, design: .monospaced))
            .padding(20)
            .background(Color.black.opacity(0.85))
            .border(Color.green)
            .padding(30)
        }
    }

    private var rain: some View {
        TimelineView(.periodic(from: .now, by: 0.08)) { timeline in
            Canvas { context, size in
                let glyphs = Array("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789@#$%&*^").map {
                    context.resolve(Text(String($0)).font(.system(size: 14, design: .monospaced))
                        .foregroundColor(.green))
                }
                let time = timeline.date.timeIntervalSinceReferenceDate
                let rows = Int(size.height / 16) + 1
                for column in 0..<Int(size.width / 16) {
                    let speed = Double(8 + (column * 7) % 11)
                    let head = Int(time * speed + Double(column * 13)) % (rows + 20)
                    for trail in 0..<18 {
                        let row = head - trail
                        guard row >= 0, row < rows else { continue }
                        var cell = context
                        cell.opacity = 1 - Double(trail) / 18
                        cell.draw(glyphs[(column * 31 + row * 17 + Int(time * 3) * (row % 3)) % glyphs.count],
                                  at: CGPoint(x: Double(column) * 16 + 8, y: Double(row) * 16 + 8))
                    }
                }
            }
        }
    }
}
