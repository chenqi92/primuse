import Foundation
import Testing
@testable import PrimuseKit

/// Past its byte budget a store uploads a trimmed copy, and two devices with different
/// histories trim differently. They have to settle; pushing on every difference would
/// have them overwrite each other's copy in iCloud forever.
@Suite("Trimmed cloud copies settle")
struct TrimmedCloudCopiesSettleTests {
    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + seconds) }

    /// Each device in turn takes in the cloud copy and pushes its own only when that brings news.
    private func settle<State>(
        _ devices: [State],
        merge: (State, State) -> State,
        upload: (State) -> State,
        brings: (State, State) -> Bool
    ) -> (devices: [State], cloud: State, pushes: Int) {
        var devices = devices
        var cloud = upload(devices[0])
        var pushes = 1, quiet = 0, turn = 0
        while quiet < devices.count, pushes < 20 {
            turn += 1
            let index = turn % devices.count
            devices[index] = merge(devices[index], cloud)
            let copy = upload(devices[index])
            if brings(copy, cloud) {
                cloud = copy
                pushes += 1
                quiet = 0
            } else {
                quiet += 1
            }
        }
        return (devices, cloud, pushes)
    }

    @Test("Listening progress")
    func spokenWord() throws {
        typealias Policy = SpokenWordSyncPolicy
        func positions(_ range: Range<Int>, from start: TimeInterval, idLength: Int) -> SpokenWordSyncState {
            var state = SpokenWordSyncState()
            for index in range {
                state.positions[String(repeating: "c", count: idLength) + "\(index)"] =
                    .init(value: .init(position: 12, duration: 3_600), stamp: at(start + TimeInterval(index)))
            }
            return state
        }
        let budget = 12_000
        let long = positions(0..<300, from: 0, idLength: 64)
        // Older than most of the other device's, and shorter: the two trim at different places.
        let short = positions(1_000..<1_020, from: -950, idLength: 8)
        let result = settle(
            [long, short], merge: Policy.merge,
            upload: { Policy.uploadState($0, byteBudget: budget) }, brings: Policy.brings
        )
        #expect(result.pushes < 6)
        #expect(try #require(Policy.encode(result.cloud)).count <= budget)
        #expect(result.devices[0].positions.count >= 300, "Only the upload is trimmed.")
        // A change made afterwards still goes up.
        var changed = result.devices[1]
        changed.positions["new"] = .init(value: .init(position: 1, duration: 60), stamp: at(9_000))
        #expect(Policy.brings(Policy.uploadState(changed, byteBudget: budget), to: result.cloud))
        #expect(!Policy.brings(result.cloud, to: result.cloud))
    }

    @Test("Saved transitions")
    func savedTransitions() throws {
        typealias Policy = SavedSongTransitionPolicy
        func pairs(_ range: Range<Int>, from start: TimeInterval, titleLength: Int) -> SavedSongTransitionState {
            var state = SavedSongTransitionState()
            for index in range {
                func song(_ id: String) -> SavedTransitionSong {
                    .init(id: id, title: String(repeating: "t", count: titleLength), artist: "Quiet Band", duration: 200)
                }
                let record = SavedSongTransitionRecord(
                    from: song("a\(index)"), to: song("b\(index)"),
                    transition: .init(blendStart: 180, blendLength: 8), updatedAt: at(start + TimeInterval(index))
                )
                state.records[record.pair] = record
            }
            return state
        }
        let budget = 12_000
        let result = settle(
            [pairs(0..<200, from: 0, titleLength: 60), pairs(1_000..<1_020, from: -900, titleLength: 4)],
            merge: Policy.merge, upload: { Policy.uploadState($0, byteBudget: budget) }, brings: Policy.brings
        )
        #expect(result.pushes < 6)
        #expect(try #require(Policy.encode(result.cloud)).count <= budget)
        #expect(result.devices[0].records.count >= 200)
        var changed = result.devices[1]
        let late = pairs(5_000..<5_001, from: 0, titleLength: 4)
        changed = Policy.merge(changed, late)
        #expect(Policy.brings(Policy.uploadState(changed, byteBudget: budget), to: result.cloud))
    }

    @Test("Playback ranges")
    func playbackRanges() throws {
        typealias Policy = SongPlaybackRangeSyncPolicy
        func ranges(_ range: Range<Int>, from start: TimeInterval, titleLength: Int) -> SongPlaybackRangeSyncState {
            SongPlaybackRangeSyncState(records: Dictionary(uniqueKeysWithValues: range.map { index in
                ("song\(index)", SongPlaybackRangeRecord(
                    range: SongPlaybackRange(start: 5, end: 90, isEnabled: true), updatedAt: at(start + TimeInterval(index)),
                    title: String(repeating: "t", count: titleLength), artist: "Quiet Band", songDuration: 200
                ))
            }))
        }
        let budget = 12_000
        let result = settle(
            [ranges(0..<300, from: 0, titleLength: 60), ranges(1_000..<1_020, from: -850, titleLength: 4)],
            merge: Policy.merge, upload: { Policy.uploadState($0, byteBudget: budget) }, brings: Policy.brings
        )
        #expect(result.pushes < 6)
        #expect(try #require(Policy.encode(result.cloud)).count <= budget)
        #expect(result.devices[0].records.count >= 300)
        let changed = Policy.merge(result.devices[1], ranges(5_000..<5_001, from: 0, titleLength: 4))
        #expect(Policy.brings(Policy.uploadState(changed, byteBudget: budget), to: result.cloud))
    }

    @Test("Speed and key of single songs")
    func speedAndPitch() throws {
        typealias Policy = SongSpeedPitchSyncPolicy
        func songs(_ range: Range<Int>, from start: TimeInterval, titleLength: Int) -> SongSpeedPitchSyncState {
            SongSpeedPitchSyncState(records: Dictionary(uniqueKeysWithValues: range.map { index in
                ("song\(index)", SongSpeedPitchRecord(
                    value: MusicSpeedPitch(independentRate: 1.25), updatedAt: at(start + TimeInterval(index)),
                    title: String(repeating: "t", count: titleLength), artist: "Quiet Band", songDuration: 200
                ))
            }))
        }
        let budget = 12_000
        let result = settle(
            [songs(0..<300, from: 0, titleLength: 60), songs(1_000..<1_020, from: -850, titleLength: 4)],
            merge: Policy.merge, upload: { Policy.uploadState($0, byteBudget: budget) }, brings: Policy.brings
        )
        #expect(result.pushes < 6)
        #expect(try #require(Policy.encode(result.cloud)).count <= budget)
        #expect(result.devices[0].records.count >= 300)
        let changed = Policy.merge(result.devices[1], songs(5_000..<5_001, from: 0, titleLength: 4))
        #expect(Policy.brings(Policy.uploadState(changed, byteBudget: budget), to: result.cloud))
    }

    @Test("Liked episodes")
    func likedEpisodes() {
        func likes(_ range: Range<Int>, from start: TimeInterval, idLength: Int) -> PodcastLikeDocument {
            PodcastLikeDocument(liked: Dictionary(uniqueKeysWithValues: range.map { index in
                (String(repeating: "e", count: idLength) + "\(index)", at(start + TimeInterval(index)))
            }))
        }
        let budget = 12_000
        let now = at(10_000)
        let result = settle(
            [likes(0..<400, from: 0, idLength: 40), likes(1_000..<1_020, from: -750, idLength: 6)],
            merge: { PodcastLikeSync.merge(local: $0, remote: $1, now: now, uploadByteBudget: budget).document },
            upload: { PodcastLikeSync.uploadDocument($0, byteBudget: budget) }, brings: PodcastLikeSync.brings
        )
        #expect(result.pushes < 6)
        #expect(result.cloud.encoded().utf8.count <= budget)
        #expect(result.devices[0].liked.count >= 400)
        for device in result.devices {
            #expect(!PodcastLikeSync.merge(local: device, remote: result.cloud, now: now, uploadByteBudget: budget).needsPush)
        }
        // Taking a like back afterwards still goes up.
        var changed = result.devices[0]
        let unliked = changed.set(false, episodeID: String(repeating: "e", count: 40) + "399", at: at(9_000))
        #expect(unliked)
        #expect(PodcastLikeSync.merge(local: changed, remote: result.cloud, now: now, uploadByteBudget: budget).needsPush)
    }

    @Test("Album types: a device with many choices and one with few stop answering each other")
    @MainActor func albumTypes() throws {
        let suites = ["TrimmedAlbumTypesA-\(UUID().uuidString)", "TrimmedAlbumTypesB-\(UUID().uuidString)"]
        defer { suites.forEach { UserDefaults().removePersistentDomain(forName: $0) } }
        let stores = try suites.map { AlbumReleaseCategoryStore(defaults: try #require(UserDefaults(suiteName: $0))) }
        for album in 0..<40 {
            stores[0].set([.live], albumID: "album-\(album)", songIDs: (0..<12).map { "song-\(album)-\($0)" }, at: at(TimeInterval(album)))
        }
        stores[1].set([.album], albumID: "other", songIDs: ["other-1", "other-2"], at: at(500))

        typealias Document = AlbumReleaseCategoryStore.SyncDocument
        let budget = 6_000
        let whole = try #require(stores[0].syncDocument.encoded(byteBudget: .max)).count
        #expect(whole > budget)
        var cloud: Document?
        var pushes = 0, quiet = 0, turn = 0
        while quiet < 2, pushes < 20 {
            let store = stores[turn % 2]
            turn += 1
            let result = store.merge(cloud ?? Document(), now: at(1_000))
            if result.needsPush, let data = store.syncDocument.upload(over: cloud, byteBudget: budget) {
                #expect(data.count <= budget)
                cloud = Document.decode(data)
                pushes += 1
                quiet = 0
            } else {
                quiet += 1
            }
        }
        #expect(pushes < 6)
        #expect(stores[1].override(albumID: "album-0") == [.live])
        #expect(stores[0].override(albumID: "other") == [.album])
        // The device with every choice still knows song keys the cloud copy had no room for;
        // that alone used to make it push again after every answer.
        #expect(stores[0].merge(try #require(cloud), now: at(1_000)).needsPush)
        #expect(stores[0].syncDocument.upload(over: cloud, byteBudget: budget) == nil)

        // A new choice still goes up.
        stores[0].set([.singleEP], albumID: "album-3", songIDs: [], at: at(2_000))
        let data = try #require(stores[0].syncDocument.upload(over: cloud, byteBudget: budget))
        #expect(Document.decode(data)?.items["album:album-3"]?.categories == [.singleEP])
    }
}
