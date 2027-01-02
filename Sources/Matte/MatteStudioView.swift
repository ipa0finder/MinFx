import SwiftUI
import PhotosUI
import AVFoundation

struct MatteStudioView: View {
    @ObservedObject private var store = MatteStore.shared
    @State private var photo: PhotosPickerItem?
    @State private var video: URL?
    @State private var seconds = 0.0
    @State private var duration = 0.0
    @State private var frame: CGImage?
    @State private var shown: CGImage?
    @State private var renderer: MatteRenderer?
    @State private var mode = 0
    @State private var progress: Double?
    @State private var result: URL?
    @State private var message: String?

    private var clip: DepthClip? { video.flatMap { store.matte(for: $0) } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 6) {
                preview.frame(height: 260)
                modeBar
                controls
            }
            .navigationTitle("Character Masking")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: photo) { item in Task { await pick(item) } }
            .onChange(of: store.settings) { _ in redraw() }
            .onChange(of: mode) { _ in redraw() }
            .task(id: seconds) { await loadFrame() }
            .alert("MinFx", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") {}
            } message: { Text(message ?? "") }
        }
    }

    private var preview: some View {
        ZStack {
            Color.black
            if let shown { Image(decorative: shown, scale: 1).resizable().scaledToFit() }
            if let progress {
                ProgressView(value: progress) { Text("Working… \(Int(progress * 100))%") }
                    .padding().background(Color.black.opacity(0.8))
            }
        }
    }

    private var modeBar: some View {
        VStack {
            Picker("Preview", selection: $mode) {
                Text("Ruby").tag(0); Text("Alpha").tag(1); Text("Checker").tag(2); Text("Composite").tag(3)
            }.pickerStyle(.segmented)
            Slider(value: $seconds, in: 0...max(duration, 0.1))
        }.padding(.horizontal, 10)
    }

    private var controls: some View {
        Form {
            Section {
                PhotosPicker(selection: $photo, matching: .videos) { Label("Choose video", systemImage: "photo") }
                Picker("Engine", selection: $store.settings.engine) {
                    Text("Anime (IS-Net)").tag(0); Text("Live action (Apple)").tag(1)
                }
                Button("Auto-Mask Character", action: generate).font(.title3.bold())
                    .disabled(video == nil || progress != nil)
            }
            Section("Edges") {
                slider("Feather", $store.settings.feather, 0...1)
                slider("Choke / expand", $store.settings.choke, -1...1)
                slider("Edge snap", $store.settings.snap, 0...1)
                slider("Smoothing", $store.settings.temporal, 0...1)
                Text("Smoothing applies the next time you Auto-Mask.").font(.caption)
                Toggle("Invert mask", isOn: $store.settings.invert)
            }
            if clip != nil {
                Section(footer: Text("Depth & Light uses this matte when you load the same video there.")) {
                    Button("Export matte video", action: export).disabled(progress != nil)
                    if let result { ShareLink("Save / share", item: result) }
                }
            }
        }
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 95, alignment: .leading)
            Slider(value: value, in: range)
        }
    }

    private func pick(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            guard let picked = try await item.loadTransferable(type: PickedVideo.self) else { return }
            video = picked.url
            shown = nil; frame = nil; result = nil; seconds = 0
            duration = try await AVURLAsset(url: picked.url).load(.duration).seconds
            await loadFrame()
        } catch { message = error.localizedDescription }
    }

    private func loadFrame() async {
        guard let video else { return }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        let time = CMTime(seconds: min(seconds, max(0, duration - 0.05)), preferredTimescale: 600)
        guard let found = try? await generator.image(at: time), !Task.isCancelled else { return }
        frame = found.image
        redraw()
    }

    private func redraw() {
        guard let frame else { return }
        guard let clip else { shown = frame; return }
        do {
            if renderer == nil { renderer = try MatteRenderer() }
            shown = try renderer?.preview(frame, matte: clip.map(clip.index(at: seconds)),
                                          settings: store.settings, mode: mode)
        } catch { message = error.localizedDescription }
    }

    private func generate() {
        guard let video else { return }
        let settings = store.settings
        progress = 0
        store.store(nil, for: video)
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                let made = try await Task.detached {
                    try await generateMatte(video: video, settings: settings) { p in
                        Task { @MainActor in if progress != nil { progress = p } }
                    }
                }.value
                store.store(made, for: video)
                redraw()
            } catch { message = error.localizedDescription }
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func export() {
        guard let video, let clip else { return }
        let settings = store.settings
        progress = 0; result = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                result = try await Task.detached {
                    let renderer = try MatteRenderer()
                    return try await transcode(video: video, name: "MinFx-matte.mp4", progress: { p in
                        Task { @MainActor in if progress != nil { progress = p } }
                    }, draw: { frame, n, _, out in
                        try renderer.render(frame: frame, matte: clip.map(n), settings: settings, mode: 1, out: out)
                    })
                }.value
            } catch { message = error.localizedDescription }
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
