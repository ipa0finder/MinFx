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
