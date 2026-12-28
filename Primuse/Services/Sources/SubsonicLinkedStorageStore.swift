import Foundation
import PrimuseKit

/// Persists associations from Subsonic / Navidrome sources to SMB / WebDAV storage sources
/// so metadata, artwork, and lyrics edits write directly to the underlying audio files.
enum SubsonicLinkedStorageStore {
    private static let lock = NSLock()

    static func allConfigs(defaults: UserDefaults = .standard) -> [String: SubsonicLinkedStorageConfig] {
        lock.lock(); defer { lock.unlock() }
        guard let data = defaults.data(forKey: SubsonicLinkedStorageConfig.storageKey),
              let decoded = try? JSONDecoder().decode([String: SubsonicLinkedStorageConfig].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func config(for subsonicSourceID: String, defaults: UserDefaults = .standard) -> SubsonicLinkedStorageConfig? {
        allConfigs(defaults: defaults)[subsonicSourceID]
    }

    static func save(_ config: SubsonicLinkedStorageConfig?, for subsonicSourceID: String, defaults: UserDefaults = .standard) {
        lock.lock(); defer { lock.unlock() }
        var map: [String: SubsonicLinkedStorageConfig]
        if let data = defaults.data(forKey: SubsonicLinkedStorageConfig.storageKey),
           let decoded = try? JSONDecoder().decode([String: SubsonicLinkedStorageConfig].self, from: data) {
            map = decoded
        } else {
            map = [:]
        }
        if let config {
            map[subsonicSourceID] = config
        } else {
            map.removeValue(forKey: subsonicSourceID)
        }
        if let encoded = try? JSONEncoder().encode(map) {
            defaults.set(encoded, forKey: SubsonicLinkedStorageConfig.storageKey)
        }
    }

    @MainActor
    static func applyCompanionScanSuppression(
        storageSourceID: String,
        suppressScan: Bool,
        sourcesStore: SourcesStore
    ) {
        guard let target = sourcesStore.source(id: storageSourceID) else { return }
        let desiredEnabled = !suppressScan
        guard target.isEnabled != desiredEnabled else { return }
        sourcesStore.setEnabledOnThisDevice(storageSourceID, desiredEnabled)
    }
}
