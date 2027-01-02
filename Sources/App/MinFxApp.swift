import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

@main
struct MinFxApp: App {
    var body: some Scene { WindowGroup {
            TabView {
                ContentView().tabItem { Label("Time Remap", systemImage: "timer") }
                MatteStudioView().tabItem { Label("Character Masking", systemImage: "person.crop.rectangle") }
                DepthStudioView().tabItem { Label("Depth & Light", systemImage: "lightbulb") }
            }.preferredColorScheme(.dark)
        }
    }
}

private func copyToTemp(_ url: URL) throws -> URL {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let copy = FileManager.default.temporaryDirectory.appendingPathComponent("input-" + url.lastPathComponent)
    try? FileManager.default.removeItem(at: copy)
    try FileManager.default.copyItem(at: url, to: copy)
    return copy
}

struct PickedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: {
            PickedVideo(url: try copyToTemp($0.file))
        }
    }
}

struct ContentView: View {
    @State private var model = RifeModel.v46
    @State private var config = FlowConfig()
    @State private var curve = RemapCurve()
    @State private var video: URL?
    @State private var result: URL?
    @State private var photo: PhotosPickerItem?
    @State private var showFiles = false
    @State private var loading = false
    @State private var rendering = false
    @State private var step = 0
    @State private var progress = 0.0
    @State private var job: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Clip") {
                    PhotosPicker(selection: $photo, matching: .videos) { Label("From Photos", systemImage: "photo") }
                    Button { showFiles = true } label: { Label("From Files", systemImage: "folder") }
                    if loading { ProgressView("Importing…") }
                    if let video { Text(video.lastPathComponent).font(.caption) }
                }
                Section {
                    NavigationLink { TimeRemapView(curve: $curve, video: video) } label: {
                        HStack {
                            CurveShape(ease: curve.keys[0].ease).stroke(.yellow, lineWidth: 2)
                                .frame(width: 44, height: 44)
                            Text("Time Remap")
                        }
                    }
                }
                Section("RIFE") {
                    Picker("Model", selection: $model) {
                        ForEach(RifeModel.allCases) { Text("\($0.title) (\($0.tier))").tag($0) }
                    }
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
                    Button("Render", action: render).disabled(video == nil || loading)
                    if let result { ShareLink("Save / share result", item: result) }
                }
                NavigationLink("Credits", destination: CreditsView())
            }
            .navigationTitle("MinFx")
            .fileImporter(isPresented: $showFiles,
                          allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie]) { outcome in
                do { video = try copyToTemp(outcome.get()); result = nil }
                catch { message = error.localizedDescription }
            }
            .onChange(of: photo) { item in
                guard let item else { return }
                loading = true
                Task {
                    do {
                        if let picked = try await item.loadTransferable(type: PickedVideo.self) {
                            video = picked.url; result = nil
                        }
                    } catch { message = error.localizedDescription }
                    loading = false
                }
            }
            .fullScreenCover(isPresented: $rendering) {
                RenderView(step: step, progress: progress) { job?.cancel() }
            }
            .alert("MinFx", isPresented: Binding(get: { message != nil && !rendering },
                                                 set: { if !$0 { message = nil } })) {
                Button("OK") {}
            } message: { Text(message ?? "") }
        }
    }

    private func render() {
        guard let video else { return }
        do {
            let dir = try model.directory()
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("MinFx.mp4")
            let config = config, curve = curve
            step = 0; progress = 0; result = nil; rendering = true
            UIApplication.shared.isIdleTimerDisabled = true   // GPU work must stay in the foreground
            job = Task.detached(priority: .userInitiated) {
                do {
                    try await VideoPipeline.render(input: video, output: output, modelDir: dir,
                                                   config: config, curve: curve) { s, p in
                        Task { @MainActor in step = s; progress = p }
                    }
                    await finish(output, nil)
                } catch is CancellationError { await finish(nil, nil) }
                catch { await finish(nil, error.localizedDescription) }
            }
        } catch { message = error.localizedDescription }
    }

    @MainActor private func finish(_ url: URL?, _ error: String?) {
        result = url; message = error; rendering = false
        UIApplication.shared.isIdleTimerDisabled = false
    }
}
