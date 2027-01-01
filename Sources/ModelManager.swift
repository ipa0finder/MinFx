import Foundation

enum ModelTier: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: Self { self }
    var title: String { rawValue.capitalized }
}

/// Local files only: there is no networking code in the app. Models are imported from Files.
@MainActor
final class ModelManager: ObservableObject {
    static let capBytes = 5_000_000_000
    private static let required = ["flownet.param", "flownet.bin"]
    @Published private(set) var installed: Set<ModelTier> = []
    private let fm = FileManager.default
    private var root: URL

    init() {
        root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        refresh()
    }

    private func folder(_ tier: ModelTier) -> URL { root.appendingPathComponent(tier.rawValue) }

    private func size(_ dir: URL) -> Int {
        let files = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL]
        return files?.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } ?? 0
    }

    private func refresh() {
        installed = Set(ModelTier.allCases.filter { tier in
            Self.required.allSatisfy { fm.fileExists(atPath: folder(tier).appendingPathComponent($0).path) }
        })
    }

    func directory(for tier: ModelTier) throws -> URL {
        guard installed.contains(tier) else {
            throw PipelineError("The \(tier.title) model isn’t installed. Import its folder first.")
        }
        return folder(tier)
    }

    func importModel(from source: URL, tier: ModelTier) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let files = Self.required.map { source.appendingPathComponent($0) }
        guard files.allSatisfy({ fm.fileExists(atPath: $0.path) }) else {
            throw PipelineError("Pick a folder containing flownet.param and flownet.bin.")
        }
        let incoming = try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        guard size(root) - size(folder(tier)) + incoming <= Self.capBytes else {
            throw PipelineError("That would exceed the 5 GB model limit.")
        }
        let staging = root.appendingPathComponent("staging")
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for file in files { try fm.copyItem(at: file, to: staging.appendingPathComponent(file.lastPathComponent)) }
        try? fm.removeItem(at: folder(tier))
        try fm.moveItem(at: staging, to: folder(tier))
        refresh()
    }
}
