import Foundation

struct AppleMusicLibrarySyncHistory: Codable, Equatable {
    private static let defaultsKey = "primuse.appleMusic.syncHistory"

    private(set) var songCount: Int = 0
    private(set) var completedAt: Date?
    private(set) var previousCompletedAt: Date?

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: defaultsKey),
              let history = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return history
    }

    mutating func recordCompletion(songCount: Int, at date: Date, defaults: UserDefaults) {
        previousCompletedAt = completedAt
        completedAt = date
        self.songCount = songCount
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    mutating func clear(defaults: UserDefaults) {
        self = Self()
        defaults.removeObject(forKey: Self.defaultsKey)
    }
}

/// 进程可能在同步中途被系统结束。记录尝试的版本，不把它当作已完成的同步。
/// 只有自动刷新受限，手动同步、资料库变动和切换账号不必等。
struct AppleMusicLibrarySyncAttempt: Codable {
    private static let key = "primuse.appleMusic.pendingDeviceSync"
    static let retryInterval: TimeInterval = 5 * 60
    let modifiedAt: Date
    let startedAt: Date

    static func load(from defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: key)
    }

    func defersRefresh(modifiedAt: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(startedAt)
        return self.modifiedAt == modifiedAt && elapsed >= 0 && elapsed < Self.retryInterval
    }
}
