import Foundation
import PrimuseKit
import SwiftUI
import XCTest
#if os(iOS)
import UIKit
#endif
@testable import Primuse

/// 评论页里的「我的评论」:读自己的评论不碰曲库目录,入口跟着评论服务或「评分与评论」走。
@MainActor
final class SongMyCommentsTests: XCTestCase {
    /// 评论页拿着正在播的歌读自己的评论:给了这首歌就按它算服务端条目,不再按 id 去曲库目录找
    /// (这首歌不在目录里也照样合到同一条服务端条目上写过的评论);给的不是这一首就不用它。
    func testSongReviewUsesTheGivenSongInsteadOfTheCatalog() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSongMyCommentsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory)
        let target = ServerSongRatingTarget(sourceID: "navidrome", itemID: "item-1", accountFingerprint: "account")
        library.serverRatingTargetProvider = { $0.filePath == "/item-1.flac" ? target : nil }
        var earlier = LibraryReview(
            subject: .song("song-before-rescan"),
            rating: nil,
            comment: "重新扫描前写的",
            updatedAt: Date(timeIntervalSince1970: 100),
            deletedAt: nil
        )
        earlier.serverRatingTarget = target
        library.libraryReviewsBySubject[earlier.subject.storageKey] = earlier

        let playing = Song(id: "song-now", title: "Now", fileFormat: .flac, filePath: "/item-1.flac", sourceID: "navidrome")
        let other = Song(id: "song-other", title: "Other", fileFormat: .flac, filePath: "/item-1.flac", sourceID: "navidrome")

        XCTAssertNil(library.libraryReview(for: .song(playing.id)), "Not in the catalog, so nothing to merge by id")
        XCTAssertEqual(library.libraryReview(for: .song(playing.id), song: playing)?.comment, "重新扫描前写的")
        XCTAssertNil(library.libraryReview(for: .song(playing.id), song: other), "A different song is ignored")
    }

    /// 播放页、按钮编辑页、转轮设置里的「评论」入口:配了评论服务,或者开着「评分与评论」。
    func testCommentsEntryFollowsServersOrOwnComments() {
        let defaults = UserDefaults.standard
        let key = LibraryReviewPreferences.enabledKey
        let original = defaults.object(forKey: key)
        defer {
            if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        let suite = "SongMyCommentsTests-\(UUID().uuidString)"
        let serverDefaults = UserDefaults(suiteName: suite) ?? .standard
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = CommentAPIServerStore(defaults: serverDefaults, registersCloudSync: false)

        defaults.set(false, forKey: key)
        XCTAssertFalse(SongCommentsEntry.isOffered(serverStore: store))
        defaults.set(true, forKey: key)
        XCTAssertTrue(SongCommentsEntry.isOffered(serverStore: store))
        defaults.set(false, forKey: key)
        XCTAssertTrue(store.add(name: "Entry", address: "https://entry.example.com/comments", authorization: nil))
        XCTAssertTrue(SongCommentsEntry.isOffered(serverStore: store))
        #if os(iOS)
        XCTAssertEqual(SongCommentsEntry.serviceSettingID, SettingsPage.comments.id)
        XCTAssertNotNil(SettingsCatalog.byID[SongCommentsEntry.serviceSettingID])
        #endif
    }

    #if os(iOS)
    /// Mac 播放页和「更多」菜单里评论入口外面那一层:只开「评分与评论」也露出来;两样都关、或这一首不能看评论
    /// (有声内容、电台)时整块不占地方。
    func testEntryGateShowsTheEntryForOwnCommentsAlone() {
        let defaults = UserDefaults.standard
        let key = LibraryReviewPreferences.enabledKey
        let original = defaults.object(forKey: key)
        let sharedStore = CommentAPIServerStore.shared
        let originalServers = sharedStore.servers
        defer {
            sharedStore.servers = originalServers
            if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        sharedStore.servers = []

        func fittingHeight(eligible: Bool) -> CGFloat {
            let host = UIHostingController(rootView: SongCommentsEntryGate(isEligible: eligible) {
                Color.red.frame(width: 44, height: 44)
            })
            return host.sizeThatFits(in: CGSize(width: 200, height: 200)).height
        }

        defaults.set(false, forKey: key)
        XCTAssertEqual(fittingHeight(eligible: true), 0)
        defaults.set(true, forKey: key)
        XCTAssertEqual(fittingHeight(eligible: true), 44)
        XCTAssertEqual(fittingHeight(eligible: false), 0)
    }
    #endif
}
