import Foundation

/// Keep the URLs returned by Files. Rebuilding them from paths loses provider access.
struct LocalFileSelection: Sendable {
    struct Item: Sendable {
        let url: URL
        let isDirectory: Bool
    }

    let items: [Item]
    var urls: [URL] { items.map(\.url) }
    var containsDirectory: Bool { items.contains(where: \.isDirectory) }
    var singleDirectory: URL? {
        items.count == 1 && items[0].isDirectory ? items[0].url : nil
    }

    init(_ urls: [URL]) throws {
        var paths = Set<String>()
        var inspected: [Item] = []
        for url in urls {
            try Task.checkCancellation()
            guard paths.insert(url.standardizedFileURL.path).inserted else { continue }
            inspected.append(Item(url: url, isDirectory: try Self.isDirectory(url)))
        }
        let directories = Set(inspected.compactMap { $0.isDirectory ? $0.url.standardizedFileURL.path : nil })
        items = inspected.filter { item in
            guard !directories.isEmpty else { return true }
            var path = item.url.standardizedFileURL.path
            while path != "/" && !path.isEmpty {
                path = (path as NSString).deletingLastPathComponent
                if directories.contains(path) { return false }
            }
            return true
        }
    }

    // Reading a provider's contents here could download an entire folder before confirmation.
    private static func isDirectory(_ url: URL) throws -> Bool {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var failure: NSError?
        var result: Result<Bool, Error>?
        NSFileCoordinator().coordinate(
            readingItemAt: url, options: .immediatelyAvailableMetadataOnly, error: &failure
        ) { coordinated in
            result = Result {
                let values = try coordinated.resourceValues(forKeys: [
                    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                ])
                if values.isDirectory == true { return true }
                if values.isRegularFile == true { return false }
                if values.isSymbolicLink == true {
                    let resolved = coordinated.resolvingSymlinksInPath()
                    let targetValues = try resolved.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                    if targetValues.isDirectory == true { return true }
                    if targetValues.isRegularFile == true { return false }
                }
                throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
            }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}
