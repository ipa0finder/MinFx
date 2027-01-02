import Foundation

/// RIFE v4 models bundled in the app under RIFE/<name>/. No downloads at run time.
enum RifeModel: String, CaseIterable, Identifiable {
    case v46 = "rife-v4.6", v418 = "rife-v4.18", v422 = "rife-v4.22", v426 = "rife-v4.26"
    var id: Self { self }
    var title: String { "v" + String(rawValue.dropFirst(6)) }
    var tier: String {
        switch self {
        case .v46, .v418: return "Small"
        case .v422: return "Medium"
        case .v426: return "Large"
        }
    }

    func directory() throws -> URL {
        let dir = Bundle.main.bundleURL.appendingPathComponent("RIFE/\(rawValue)")
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("flownet.bin").path) else {
            throw PipelineError("\(title) is missing from this build.")
        }
        return dir
    }
}
