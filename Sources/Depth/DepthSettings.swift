import SwiftUI

struct RGB: Codable, Equatable {
    var r, g, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(_ color: Color) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        self.init(Double(r), Double(g), Double(b))
    }
    var color: Color { Color(red: r, green: g, blue: b) }
}

struct StudioLight: Codable, Equatable {
    var x = 0.5, y = 0.5, z = 0.7      // z: 1 = near the camera, 0 = far behind
    var directional = false
    var color = RGB(1, 1, 1)
    var intensity = 1.5, radius = 0.9, specular = 0.3, rim = 0.5
}

struct MaskSettings: Codable, Equatable {
    var mode = 0               // 0 off, 1 automatic subject, 2 by depth
    var background = false     // affect the background instead of the character
    var threshold = 0.55, softness = 0.05
}

struct LightKey: Codable, Equatable {
    var time: Double
    var lights: [StudioLight]
}

/// Saved as MinFx-project.json in the app's Documents folder.
struct DepthSettings: Codable, Equatable {
    var ambient = RGB(1, 1, 1)
    var ambientIntensity = 1.0
    var lights: [StudioLight] = []
    var fogColor = RGB(0.5, 0.6, 0.8)
    var fogDensity = 0.0, fogStart = 0.3, fogFalloff = 3.0, scatter = 0.4
    var normalStrength = 1.0
    var nearClip = 1.0, farClip = 0.0, gamma = 1.0
    var invert = false
    var smoothing = true
    var preset = "None"
    // Optional so project files saved by earlier builds still load.
    var maskOptions: MaskSettings?
    var lightKeys: [LightKey]?

    var mask: MaskSettings {
        get { maskOptions ?? MaskSettings() }
        set { maskOptions = newValue }
    }
    var keys: [LightKey] {
        get { lightKeys ?? [] }
        set { lightKeys = newValue }
    }

    /// The light rig at a time, eased between keyframes.
    func lights(at t: Double) -> [StudioLight] {
        guard let first = keys.first, let last = keys.last else { return lights }
        if t <= first.time { return first.lights }
        if t >= last.time { return last.lights }
        let i = keys.lastIndex { $0.time <= t } ?? 0
        let a = keys[i], b = keys[i + 1]
        var f: Double = (t - a.time) / (b.time - a.time)
        f = f * f * (3 - 2 * f)
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * f }
        return zip(a.lights, b.lights).map { (p: StudioLight, q: StudioLight) -> StudioLight in
            var l = p
            l.x = mix(p.x, q.x); l.y = mix(p.y, q.y); l.z = mix(p.z, q.z)
            l.intensity = mix(p.intensity, q.intensity); l.radius = mix(p.radius, q.radius)
            l.specular = mix(p.specular, q.specular); l.rim = mix(p.rim, q.rim)
            l.color = RGB(mix(p.color.r, q.color.r), mix(p.color.g, q.color.g), mix(p.color.b, q.color.b))
            return l
        }
    }

    mutating func setKey(at t: Double) {
        var list = keys.filter { abs($0.time - t) > 0.02 }
        list.append(LightKey(time: t, lights: lights))
        keys = list.sorted { $0.time < $1.time }
    }

    /// Auto-key: once a clip has keyframes, every light edit is stored at the current time.
    mutating func record(at t: Double) {
        if !keys.isEmpty { setKey(at: t) }
    }

    mutating func addLight() {
        lights.append(StudioLight())
        keys = keys.map { LightKey(time: $0.time, lights: $0.lights + [StudioLight()]) }
    }

    mutating func removeLight(_ i: Int) {
        lights.remove(at: i)
        keys = keys.map { key in
            var k = key
            if k.lights.indices.contains(i) { k.lights.remove(at: i) }
            return k
        }
    }

    private static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinFx-project.json")
    }
    static func load() -> DepthSettings {
        (try? JSONDecoder().decode(DepthSettings.self, from: Data(contentsOf: file))) ?? DepthSettings()
    }
    func save() { try? JSONEncoder().encode(self).write(to: Self.file) }

    mutating func apply(_ p: Preset) {
        preset = p.name
        ambient = p.ambient
        ambientIntensity = p.level
        fogDensity = p.fog
        fogColor = p.fogColor
        lights = p.lights
        keys = []
    }
}

struct Preset {
    let name: String
    let ambient: RGB
    let level: Double
    var fog = 0.0
    var fogColor = RGB(0.3, 0.35, 0.5)
    let lights: [StudioLight]

    private static func l(_ x: Double, _ y: Double, _ z: Double, _ c: RGB, _ power: Double = 2,
                          rim: Double = 0.6, radius: Double = 0.9) -> StudioLight {
        StudioLight(x: x, y: y, z: z, color: c, intensity: power, radius: radius, rim: rim)
    }

    static let all: [Preset] = {
        let pink = RGB(1, 0.15, 0.65), cyan = RGB(0.1, 0.8, 1), violet = RGB(0.5, 0.2, 1)
        let red = RGB(1, 0.08, 0.1), cobalt = RGB(0.1, 0.25, 1), amber = RGB(1, 0.6, 0.15)
        let night = RGB(0.35, 0.4, 0.75)
        return [
            Preset(name: "Neon Duo", ambient: night, level: 0.25,
                   lights: [l(0.75, 0.6, 0.8, pink), l(0.15, 0.25, 0.55, violet)]),
            Preset(name: "Blue Face Light", ambient: night, level: 0.3,
                   lights: [l(0.45, 0.35, 0.85, cyan)]),
            Preset(name: "Crimson Cobalt", ambient: night, level: 0.2,
                   lights: [l(0.15, 0.45, 0.65, red), l(0.85, 0.45, 0.65, cobalt)]),
            Preset(name: "Amber Underlight", ambient: night, level: 0.3,
                   lights: [l(0.5, 0.95, 0.8, amber)]),
            Preset(name: "Magenta Underglow", ambient: night, level: 0.22,
                   lights: [l(0.6, 0.95, 0.75, pink, 2.5)]),
            Preset(name: "Foggy Night", ambient: night, level: 0.35, fog: 0.8,
                   lights: [l(0.8, 0.2, 0.4, cyan, 1.5)]),
            Preset(name: "Spotlight", ambient: RGB(1, 1, 1), level: 0.12,
                   lights: [l(0.5, 0.2, 0.9, RGB(1, 0.95, 0.85), 3, radius: 0.5)]),
            Preset(name: "Red Edge", ambient: night, level: 0.18,
                   lights: [l(0.9, 0.35, 0.15, red, 2.5, rim: 1.8)]),
            Preset(name: "Moonlight", ambient: night, level: 0.4,
                   lights: [l(0.2, 0.05, 0.6, RGB(0.6, 0.75, 1), 1.4, radius: 2)]),
            Preset(name: "Tricolor Key", ambient: night, level: 0.18,
                   lights: [l(0.2, 0.25, 0.75, cyan), l(0.85, 0.35, 0.7, pink), l(0.5, 0.95, 0.6, amber)])
        ]
    }()
}
