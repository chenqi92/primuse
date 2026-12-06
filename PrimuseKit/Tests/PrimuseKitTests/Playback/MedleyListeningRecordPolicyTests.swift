import Foundation
import Testing
@testable import PrimuseKit

@Suite("Medley listening record")
struct MedleyListeningRecordPolicyTests {
    @Test("Off by default, follows the stored switch")
    func defaultsToOff() throws {
        let name = "MedleyListeningRecordPolicyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!MedleyListeningRecordPolicy.recordsListening(in: defaults))
        defaults.set(true, forKey: MedleyListeningRecordPolicy.recordsListeningKey)
        #expect(MedleyListeningRecordPolicy.recordsListening(in: defaults))
    }

    @Test("A slice counts once it reaches the minimum seconds, whatever the song's length")
    func slicesOnlyNeedTheMinimum() {
        #expect(MedleyListeningRecordPolicy.recordsSlice(listenedSeconds: 30, minimumListenSeconds: 30))
        #expect(!MedleyListeningRecordPolicy.recordsSlice(listenedSeconds: 12, minimumListenSeconds: 30))
        #expect(!MedleyListeningRecordPolicy.recordsSlice(listenedSeconds: .nan, minimumListenSeconds: 30))
    }
}
