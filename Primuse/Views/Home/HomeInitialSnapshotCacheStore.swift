import Foundation
import PrimuseKit

actor HomeInitialSnapshotCacheStore {
    static let shared = HomeInitialSnapshotCacheStore()

    private let url: URL
    private let defaults: UserDefaults
    private var newestCapture: ContinuousClock.Instant?

    init(directory: URL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true), defaultsSuite: String? = nil) {
        self.url = directory.appendingPathComponent("home-initial-snapshot.plist")
        self.defaults = defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    func load() -> PersistedHomeSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let snapshot = try? PropertyListDecoder().decode(PersistedHomeSnapshot.self, from: data)
        if let snapshot { rememberCarouselLayout(snapshot) }
        return snapshot
    }

    // 首帧只读一个布局标记；旧版本已有的快照在首次读取时补上。
    private func rememberCarouselLayout(_ snapshot: PersistedHomeSnapshot) {
        guard let compact = snapshot.usesCompactCarousel,
              defaults.bool(forKey: PersistedHomeSnapshot.compactCarouselKey) != compact else { return }
        defaults.set(compact, forKey: PersistedHomeSnapshot.compactCarouselKey)
    }

    func save(_ snapshot: PersistedHomeSnapshot, capturedAt: ContinuousClock.Instant = .now) {
        guard newestCapture.map({ capturedAt >= $0 }) ?? true else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            newestCapture = capturedAt
            rememberCarouselLayout(snapshot)
        } catch {
            plog("⚠️ Home snapshot cache write failed: \(error.localizedDescription)")
        }
    }
}
