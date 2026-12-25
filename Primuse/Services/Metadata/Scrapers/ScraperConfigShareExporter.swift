import Foundation
import PrimuseKit

/// Produces a sanitized temporary JSON file for sharing a custom scraper configuration.
/// Plaintext `secrets` and `cookie` values are always stripped before writing to `tmp/`,
/// and every exported file lives in a unique staging folder cleaned up once sharing ends.
enum ScraperConfigShareExporter {
    static let stagingRootName = "primuse-scraper-share"

    private static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
    ]

    static func sanitizedData(for config: ScraperConfig) throws -> Data {
        var sanitized = config
        sanitized.secrets = nil
        sanitized.cookie = nil
        if let headers = sanitized.headers {
            let filtered = headers.filter { !sensitiveHeaderNames.contains($0.key.lowercased()) }
            sanitized.headers = filtered.isEmpty ? nil : filtered
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(sanitized)
    }

    static func exportFile(
        for config: ScraperConfig,
        baseTemporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let data = try sanitizedData(for: config)
        let fm = FileManager.default
        let root = baseTemporaryDirectory.appendingPathComponent(stagingRootName, isDirectory: true)
        try? fm.removeItem(at: root)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let safeId = config.id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let fileURL = folder.appendingPathComponent("\(safeId.isEmpty ? "scraper" : safeId).json")
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    static func exportFile(for source: ScraperSourceConfig) -> URL? {
        guard case .custom(let configId) = source.type,
              let config = ScraperConfigStore.shared.config(for: configId) else { return nil }
        do {
            return try exportFile(for: config)
        } catch {
            plog("⚠️ Share scraper config: write temp file failed: \(error.localizedDescription)")
            return nil
        }
    }

    static func cleanup(fileURL: URL?) {
        guard let fileURL else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: fileURL)
        let parent = fileURL.deletingLastPathComponent()
        if parent.deletingLastPathComponent().lastPathComponent == stagingRootName {
            try? fm.removeItem(at: parent)
        }
    }
}
