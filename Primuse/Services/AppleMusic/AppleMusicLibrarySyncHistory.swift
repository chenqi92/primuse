import Foundation
import CryptoKit
import MusicKit
import PrimuseKit
#if os(iOS)
import MediaPlayer
#endif
#if os(macOS)
import iTunesLibrary
#endif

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
