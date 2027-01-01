import SwiftUI
import UniformTypeIdentifiers

@main
struct MinFxApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var models = ModelManager()
    @State private var tier = ModelTier.small
    @State private var slowest = 0.25
    @State private var config = FlowConfig()
    @State private var video: URL?
    @State private var result: URL?
    @State private var progress: Double?
    @State private var message: String?
    @State private var importingModel = false
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Model") {
                    Picker("Tier", selection: $tier) {
                        ForEach(ModelTier.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    Button(models.installed.contains(tier) ? "Replace model" : "Import model folder") { pick(model: true) }
                }
                Section("Clip") {
                    Button(video?.lastPathComponent ?? "Choose video") { pick(model: false) }
                    Text("Ramp 1× → \(slowest, specifier: "%.2f")× → 1×")
                    Slider(value: $slowest, in: 0.1...1)
                }
                Section("Flow") {
                    Picker("Multiplier", selection: $config.multiplier) {
                        ForEach([2, 4, 8], id: \.self) { Text("\($0)×").tag($0) }
                    }
                    Picker("Stage plan", selection: $config.stagePlan) {
                        ForEach(FlowConfig.StagePlan.allCases) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    Picker("Slow-mo target FPS", selection: $config.slowmoTargetFPS) {
                        Text("Off").tag(Double?.none)
                        ForEach([24.0, 30, 60], id: \.self) { Text("\(Int($0))").tag(Double?.some($0)) }
                    }
                    Picker("Flow scale", selection: $config.workingScale) {
                        Text("0.5").tag(Float(0.5)); Text("1.0").tag(Float(1))
                    }
                }
                Section("Pre-pass") {
                    Toggle("Remove dead frames", isOn: $config.removeDeadFrames)
                    Picker("Decimation", selection: $config.decimation) {
                        Text("Off").tag(1)
                        ForEach([2, 3, 4], id: \.self) { Text("\($0)s").tag($0) }
                    }
                }
                Section {
                    if let progress { ProgressView(value: progress) }
                    Button("Render", action: render).disabled(video == nil || progress != nil)
                    if let result { ShareLink("Share result", item: result) }
                }
                NavigationLink("Credits", destination: CreditsView())
            }
            .navigationTitle("MinFx")
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importingModel ? [.folder] : [.movie]) { outcome in
                do {
                    let url = try outcome.get()
                    if importingModel { try models.importModel(from: url, tier: tier) }
                    else { video = try copyToTemp(url); result = nil }
                } catch { message = error.localizedDescription }
            }
            .alert("MinFx", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") {}
            } message: { Text(message ?? "") }
        }
    }

    private func pick(model: Bool) {
        guard progress == nil else { return }
        importingModel = model
        showImporter = true
    }

    private func copyToTemp(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("input-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    private func render() {
        guard let video else { return }
        do {
            let dir = try models.directory(for: tier)
            let curve = SpeedCurve(keys: [
                SpeedKey(time: 0, speed: 1), SpeedKey(time: 0.5, speed: slowest), SpeedKey(time: 1, speed: 1)
            ])
            let config = config
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("MinFx.mp4")
            progress = 0; result = nil
            UIApplication.shared.isIdleTimerDisabled = true   // GPU work must stay in the foreground
            Task.detached(priority: .userInitiated) {
                do {
                    try await VideoPipeline.render(input: video, output: output, modelDir: dir,
                                                   config: config, curve: curve) { p in
                        Task { @MainActor in if progress != nil { progress = p } }
                    }
                    await finish(output, nil)
                } catch { await finish(nil, error.localizedDescription) }
            }
        } catch { message = error.localizedDescription }
    }

    @MainActor private func finish(_ url: URL?, _ error: String?) {
        result = url; message = error; progress = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }
}
