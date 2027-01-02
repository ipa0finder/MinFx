import SwiftUI
import PhotosUI
import AVFoundation

struct Grade: Codable, Equatable {
    var exposure = 0.0, contrast = 1.0, saturation = 1.0, temperature = 0.0, tint = 0.0
    var packed: [SIMD4<Float>] {
        [SIMD4<Float>(Float(exposure), Float(contrast), Float(saturation), Float(temperature)),
         SIMD4<Float>(Float(tint), 0, 0, 0)]
    }
}

/// Saved as MinFx-color.json.
struct ColorSettings: Codable, Equatable {
    var all = Grade(), character = Grade(), background = Grade()
    var packed: [SIMD4<Float>] { all.packed + character.packed + background.packed }

    private static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinFx-color.json")
    }
    static func load() -> ColorSettings {
        (try? JSONDecoder().decode(ColorSettings.self, from: Data(contentsOf: file))) ?? ColorSettings()
    }
    func save() { try? JSONEncoder().encode(self).write(to: Self.file) }
}

struct ColorStudioView: View {
    @ObservedObject private var store = MatteStore.shared
    @State private var settings = ColorSettings.load()
    @State private var region = 0
    @State private var photo: PhotosPickerItem?
    @State private var video: URL?
    @State private var seconds = 0.0
    @State private var duration = 0.0
    @State private var frame: CGImage?
    @State private var shown: CGImage?
    @State private var renderer: MatteRenderer?
    @State private var progress: Double?
    @State private var result: URL?
    @State private var message: String?

    private var clip: DepthClip? { video.flatMap { store.matte(for: $0) } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 6) {
                preview.frame(height: 260)
                Slider(value: $seconds, in: 0...max(duration, 0.1)).padding(.horizontal, 10)
                controls
            }
            .navigationTitle("Color")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: photo) { item in Task { await pick(item) } }
            .onChange(of: settings) { value in value.save(); redraw() }
            .onAppear { redraw() }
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
                ProgressView(value: progress) { Text("Exporting… \(Int(progress * 100))%") }
                    .padding().background(Color.black.opacity(0.8))
            }
        }
    }

    private var grade: Binding<Grade> {
        switch region {
        case 1: return $settings.character
        case 2: return $settings.background
        default: return $settings.all
        }
    }

    private var controls: some View {
        Form {
            Section {
                PhotosPicker(selection: $photo, matching: .videos) { Label("Choose video", systemImage: "photo") }
                Picker("Region", selection: $region) {
                    Text("All").tag(0); Text("Character").tag(1); Text("Background").tag(2)
                }.pickerStyle(.segmented)
                if region != 0 && clip == nil {
                    Text("Auto-Mask this video in Character Masking first.").font(.caption)
                }
            }
            Section("Grade") {
                slider("Exposure", grade.exposure, -2...2)
                slider("Contrast", grade.contrast, 0.5...1.6)
                slider("Saturation", grade.saturation, 0...2)
                slider("Temperature", grade.temperature, -1...1)
                slider("Tint", grade.tint, -1...1)
                Button("Reset region") { grade.wrappedValue = Grade() }
            }
            Section(footer: Text("Export has no audio.")) {
                Button("Export video", action: export).disabled(video == nil || progress != nil)
                if let result { ShareLink("Save / share", item: result) }
            }
        }
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 85, alignment: .leading)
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
        do {
            if renderer == nil { renderer = try MatteRenderer() }
            let matte = try clip?.map(clip?.index(at: seconds) ?? 0)
            shown = try renderer?.preview(frame, matte: matte ?? .empty, settings: store.settings, mode: 0,
                                          grade: settings.packed, hasMatte: matte != nil)
        } catch { message = error.localizedDescription }
    }

    private func export() {
        guard let video else { return }
        let matte = clip, matteSettings = store.settings, packed = settings.packed
        progress = 0; result = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                result = try await Task.detached {
                    let renderer = try MatteRenderer()
                    return try await transcode(video: video, name: "MinFx-color.mp4", progress: { p in
                        Task { @MainActor in if progress != nil { progress = p } }
                    }, draw: { frame, n, _, out in
                        try renderer.render(frame: frame, matte: try matte?.map(n) ?? .empty,
                                            settings: matteSettings, mode: 0, out: out,
                                            grade: packed, hasMatte: matte != nil)
                    })
                }.value
            } catch { message = error.localizedDescription }
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
