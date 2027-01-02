import SwiftUI
import PhotosUI
import AVFoundation

struct DepthStudioView: View {
    @State private var settings = DepthSettings.load()
    @State private var photo: PhotosPickerItem?
    @State private var video: URL?
    @State private var clip: DepthClip?
    @State private var seconds = 0.0
    @State private var duration = 0.0
    @State private var frame: CGImage?
    @State private var shown: CGImage?
    @State private var relighter: Relighter?
    @State private var view = 0
    @State private var depthMap: DepthMap?
    @ObservedObject private var mattes = MatteStore.shared
    @State private var selected = 0
    @State private var progress: Double?
    @State private var result: URL?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 6) {
                previewArea.frame(height: 230)
                if clip != nil { viewControls }
                controls
            }
            .navigationTitle("Depth & Light")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: photo) { item in Task { await pick(item) } }
            .onChange(of: settings) { value in value.save(); redraw() }
            .onChange(of: view) { _ in redraw() }
            .task(id: seconds) { await loadFrame() }
            .onAppear { redraw() }
            .onChange(of: seconds) { t in
                if !settings.keys.isEmpty { settings.lights = settings.lights(at: t) }
            }
            .alert("MinFx", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") {}
            } message: { Text(message ?? "") }
        }
    }

    private var viewControls: some View {
        VStack(spacing: 6) {
                    Picker("View", selection: $view) {
                        Text("Lit").tag(0); Text("Depth").tag(1); Text("Heat").tag(2)
                        Text("Normals").tag(3); Text("A/B").tag(4); Text("3D").tag(5); Text("Mask").tag(6)
                    }.pickerStyle(.segmented)
                    Slider(value: $seconds, in: 0...max(duration, 0.1))
                    keyBar
                    if view == 0 || view == 4 || view == 5 { colorBar }
        }
    }

    /// Colors for the selected light and the room, right under the preview.
    private var colorBar: some View {
        let swatches: [RGB] = [RGB(1, 0.08, 0.1), RGB(1, 0.6, 0.15), RGB(0.2, 1, 0.4), RGB(0.1, 0.8, 1),
                               RGB(0.1, 0.25, 1), RGB(0.5, 0.2, 1), RGB(1, 0.15, 0.65), RGB(1, 1, 1)]
        return VStack(spacing: 6) {
            HStack {
                ForEach(settings.lights.indices, id: \.self) { i in
                    Button("Light \(i + 1)") { selected = i }
                        .font(.caption2).buttonStyle(.bordered)
                        .tint(selected == i ? .white : .gray)
                }
                Spacer()
                ColorPicker("Room", selection: Binding(
                    get: { settings.ambient.color }, set: { settings.ambient = RGB($0) }),
                    supportsOpacity: false).font(.caption2).fixedSize()
            }
            if settings.lights.indices.contains(selected) {
                HStack {
                    ForEach(swatches.indices, id: \.self) { i in
                        Button { light(\.color).wrappedValue = swatches[i] } label: {
                            Circle().fill(swatches[i].color).frame(width: 26, height: 26)
                        }.buttonStyle(.plain)
                    }
                    ColorPicker("", selection: Binding(
                        get: { light(\.color).wrappedValue.color },
                        set: { light(\.color).wrappedValue = RGB($0) }), supportsOpacity: false).labelsHidden()
                }
            }
        }.padding(.horizontal, 10)
    }

    private var keyBar: some View {
        HStack(spacing: 12) {
            Button { jump(settings.keys.last { $0.time < seconds - 0.02 }?.time) } label: {
                Image(systemName: "backward.end.fill")
            }
            Button { settings.setKey(at: seconds) } label: { Image(systemName: "plus.diamond.fill") }
            Button { settings.keys = settings.keys.filter { abs($0.time - seconds) > 0.02 } } label: {
                Image(systemName: "minus.diamond")
            }
            GeometryReader { geo in
                ZStack {
                    Rectangle().fill(Color.gray.opacity(0.4)).frame(height: 1)
                    ForEach(settings.keys.map { $0.time }, id: \.self) { time in
                        Image(systemName: "diamond.fill").font(.caption)
                            .foregroundColor(abs(time - seconds) <= 0.02 ? .yellow : .white)
                            .position(x: CGFloat(time / max(duration, 0.1)) * geo.size.width,
                                      y: geo.size.height / 2)
                            .onTapGesture { jump(time) }
                    }
                }
            }.frame(height: 26)
            Button { jump(settings.keys.first { $0.time > seconds + 0.02 }?.time) } label: {
                Image(systemName: "forward.end.fill")
            }
        }.padding(.horizontal, 10)
    }

    private func jump(_ time: Double?) {
        if let time { seconds = time }
    }

    private var sceneSection: some View {
        Section("3D camera") {
            slider("FOV", $settings.scene.fov, 25...90)
            slider("Depth scale", $settings.scene.depthScale, 0.25...2.5)
            slider("Shadows", $settings.scene.shadows, 0...1)
            if let video, mattes.matte(for: video) != nil {
                slider("Char. light", $settings.scene.characterLight, 0...2)
                slider("BG light", $settings.scene.backgroundLight, 0...2)
                slider("Char. fog", $settings.scene.characterFog, 0...1)
            } else {
                Text("Auto-mask this clip in Character Masking to light it separately.").font(.caption)
            }
        }
    }

    private var controls: some View {
                Form {
                    sourceSection
                    if clip != nil {
                        sceneSection
                        presetSection
                        lightSection
                        roomSection
                        depthSection
                        exportSection
                    }
                }
    }

    private var previewArea: some View {
        ZStack {
            Color.black
            if view == 5, let shown, let depthMap {
                DepthMeshView(image: shown, depth: depthMap, relief: settings.normalStrength)
            } else if let shown {
                Image(decorative: shown, scale: 1).resizable().scaledToFit()
                    .overlay(GeometryReader { geo in handles(geo.size) })
            }
            if let progress {
                ProgressView(value: progress) { Text("Working… \(Int(progress * 100))%") }
                    .padding().background(Color.black.opacity(0.8))
            }
        }
    }

    private func handles(_ size: CGSize) -> some View {
        ZStack {
            Color.clear
            ForEach(settings.lights.indices, id: \.self) { i in
                Circle().fill(settings.lights[i].color.color)
                    .frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Color.white, lineWidth: selected == i ? 3 : 1))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .position(x: CGFloat(settings.lights[i].x) * size.width,
                              y: CGFloat(settings.lights[i].y) * size.height)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("stage"))
                        .onChanged { gesture in
                            selected = i
                            settings.lights[i].x = min(max(Double(gesture.location.x / size.width), 0), 1)
                            settings.lights[i].y = min(max(Double(gesture.location.y / size.height), 0), 1)
                            settings.record(at: seconds)
                        })
            }
        }
        .coordinateSpace(name: "stage")
    }

    private var sourceSection: some View {
        Section {
            PhotosPicker(selection: $photo, matching: .videos) { Label("Choose video", systemImage: "photo") }
            Toggle("Temporal smoothing", isOn: $settings.smoothing)
            Button("Light It!", action: lightIt).font(.title3.bold())
                .disabled(video == nil || progress != nil)
        }
    }

    private var presetSection: some View {
        Section("Looks") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 90))]) {
                ForEach(Preset.all.indices, id: \.self) { i in
                    let preset = Preset.all[i]
                    Button {
                        settings.apply(preset)
                        selected = 0
                    } label: {
                        VStack {
                            LinearGradient(colors: preset.lights.map { $0.color.color } + [.black],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                                .frame(height: 46).cornerRadius(8)
                                .overlay(RoundedRectangle(cornerRadius: 8)
                                    .stroke(settings.preset == preset.name ? Color.white : Color.clear, lineWidth: 2))
                            Text(preset.name).font(.caption2).lineLimit(1)
                        }
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var lightSection: some View {
        Section("Lights") {
            HStack {
                Button("Add") {
                    settings.addLight()
                    selected = settings.lights.count - 1
                }.disabled(settings.lights.count >= 4)
                Spacer()
                Button("Remove", role: .destructive) {
                    settings.removeLight(selected)
                    selected = 0
                }.disabled(!settings.lights.indices.contains(selected))
            }.buttonStyle(.bordered)
            if settings.lights.indices.contains(selected) {
                Toggle("Directional / rim", isOn: light(\.directional))
                ColorPicker("Color", selection: Binding(
                    get: { light(\.color).wrappedValue.color },
                    set: { light(\.color).wrappedValue = RGB($0) }), supportsOpacity: false)
                slider("Intensity", light(\.intensity), 0...5)
                slider("Radius", light(\.radius), 0.1...3)
                slider("Z depth", light(\.z), 0...1)
                slider("Specular", light(\.specular), 0...2)
                slider("Rim wrap", light(\.rim), 0...3)
            }
        }
    }

    private var roomSection: some View {
        Section("Room and fog") {
            ColorPicker("Room color", selection: Binding(
                get: { settings.ambient.color }, set: { settings.ambient = RGB($0) }), supportsOpacity: false)
            slider("Room light", $settings.ambientIntensity, 0...1.5)
            ColorPicker("Fog color", selection: Binding(
                get: { settings.fogColor.color }, set: { settings.fogColor = RGB($0) }), supportsOpacity: false)
            slider("Fog density", $settings.fogDensity, 0...2)
            slider("Fog start", $settings.fogStart, 0...1)
            slider("Fog falloff", $settings.fogFalloff, 0.5...8)
            slider("Glow", $settings.scatter, 0...2)
            slider("Relief", $settings.normalStrength, 0...2)
        }
    }

    private var depthSection: some View {
        Section("Depth map (Depth and Heat views)") {
            slider("Near clip", $settings.nearClip, 0...1)
            slider("Far clip", $settings.farClip, 0...1)
            slider("Gamma", $settings.gamma, 0.2...3)
            Toggle("Invert", isOn: $settings.invert)
        }
    }

    private var exportSection: some View {
        Section(footer: Text("Exports the selected view, without audio.")) {
            Button("Export video", action: export).disabled(progress != nil)
            if let result { ShareLink("Save / share", item: result) }
        }
    }

    private func light<T>(_ path: WritableKeyPath<StudioLight, T>) -> Binding<T> {
        let i = selected
        let fallback = StudioLight()
        return Binding(
            get: { settings.lights.indices.contains(i) ? settings.lights[i][keyPath: path] : fallback[keyPath: path] },
            set: {
                if settings.lights.indices.contains(i) {
                    settings.lights[i][keyPath: path] = $0
                    settings.record(at: seconds)
                }
            })
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).font(.caption).frame(width: 80, alignment: .leading)
            Slider(value: value, in: range)
        }
    }

    private func pick(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            guard let picked = try await item.loadTransferable(type: PickedVideo.self) else { return }
            video = picked.url
            clip = nil; frame = nil; shown = nil; result = nil
            seconds = 0
            settings.keys = []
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
        guard let clip, let relighter else { shown = frame; return }
        do {
            let map = try clip.map(clip.index(at: seconds))
            depthMap = map
            let matte = video.flatMap { mattes.matte(for: $0) }
            shown = try relighter.preview(frame, depth: map, settings: settings, view: view == 5 ? 0 : view,
                                          matte: try matte?.map(matte?.index(at: seconds) ?? 0),
                                          matteSettings: mattes.settings)
        } catch { message = error.localizedDescription }
    }

    private func lightIt() {
        guard let video else { return }
        let smooth = settings.smoothing
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                let made = try await Task.detached {
                    try await DepthClip.generate(video: video, smooth: smooth) { p in
                        Task { @MainActor in if progress != nil { progress = p } }
                    }
                }.value
                relighter = try Relighter()
                if settings.lights.isEmpty { settings.apply(Preset.all[0]) }
                clip = made
                redraw()
            } catch { message = error.localizedDescription }
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func export() {
        guard let video, let clip else { return }
        let settings = settings, view = view == 5 ? 0 : view
        let matte = mattes.matte(for: video), matteSettings = mattes.settings
        progress = 0; result = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                result = try await Task.detached {
                    try await clip.export(video: video, settings: settings, view: view, matte: matte,
                                          matteSettings: matteSettings) { p in
                        Task { @MainActor in if progress != nil { progress = p } }
                    }
                }.value
            } catch { message = error.localizedDescription }
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
