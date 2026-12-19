import Foundation
import Testing
@testable import PrimuseKit

@Suite("Song details state")
struct SongDetailsStateTests {
    @Test("Dynamic STRM remains playable with unknown duration")
    func dynamicStreamIsIncompleteInsteadOfFailed() {
        #expect(SongDetailsState.resolve(
            duration: 0,
            isStandaloneMusicVideo: false,
            isPlayable: true,
            isReading: false,
            isWaitingForSource: false,
            isIncomplete: true,
            hasConfirmedFailure: false
        ) == .playableIncomplete)
    }

    @Test("Disconnected source recovers back to reading")
    func sourceRecovery() {
        let waiting = SongDetailsState.resolve(
            duration: 0,
            isStandaloneMusicVideo: false,
            isPlayable: true,
            isReading: false,
            isWaitingForSource: true,
            isIncomplete: false,
            hasConfirmedFailure: false
        )
        let recovered = SongDetailsState.resolve(
            duration: 0,
            isStandaloneMusicVideo: false,
            isPlayable: true,
            isReading: true,
            isWaitingForSource: false,
            isIncomplete: false,
            hasConfirmedFailure: false
        )

        #expect(waiting == .waitingForSource)
        #expect(recovered == .reading)
    }

    @Test("Confirmed parser failure does not masquerade as loading")
    func confirmedParserFailure() {
        #expect(SongDetailsState.resolve(
            duration: 0,
            isStandaloneMusicVideo: false,
            isPlayable: true,
            isReading: false,
            isWaitingForSource: false,
            isIncomplete: false,
            hasConfirmedFailure: true
        ) == .confirmedFailure)
    }

    @Test("Completed duration always clears stale failure state")
    func completedDurationWins() {
        #expect(SongDetailsState.resolve(
            duration: 180,
            isStandaloneMusicVideo: false,
            isPlayable: true,
            isReading: false,
            isWaitingForSource: true,
            isIncomplete: true,
            hasConfirmedFailure: true
        ) == .ready)
    }
}

@Suite("Song path presentation")
struct SongPathPresentationPolicyTests {
    @Test("Server paths retain filename punctuation and playback routes stay private")
    func serverPathsAndMissingMetadata() {
        let song = Song(id: "1", title: "One", fileFormat: .flac, filePath: "/songs/abc.flac", sourceID: "s")
        for type in MusicSourceType.allCases where type.isServerLibrary || type == .upnp {
            #expect(SongPathPresentationPolicy.displayPath(for: song, sourceType: type) == nil)
        }
        #expect(SongPathPresentationPolicy.displayPath(for: song, sourceType: .smb) == song.filePath)
        var reported = song
        reported.serverFilePath = #"D:\Music\A#3\100% Live?.flac"#
        #expect(SongPathPresentationPolicy.displayPath(for: reported, sourceType: .navidrome) == "D:/Music/A#3/100% Live?.flac")
        reported.serverFilePath = #"\\storage\share\Artist\Track.flac"#
        #expect(reported.serverFilePath == "/share/Artist/Track.flac")
        for value in ["https://server/stream?id=42", "/song?api_key=example", "opaque-id"] {
            reported.serverFilePath = value
            #expect(SongPathPresentationPolicy.displayPath(for: reported, sourceType: .plex) == nil)
        }
    }

    @Test("Signed URLs expose only their decoded path")
    func signedURLIsSanitized() {
        let path = SongPathPresentationPolicy.displayPath(
            filePath: "https://user:password@example.com/Music/Song%20Name.flac?X-Amz-Signature=secret#token",
            sourceID: "webdav"
        )

        #expect(path == "/Music/Song Name.flac")
        #expect(path?.contains("example.com") == false)
        #expect(path?.contains("secret") == false)
    }

    @Test("Local sandbox and home paths hide private container components")
    func localPathsAreReadable() {
        #expect(SongPathPresentationPolicy.displayPath(
            filePath: "/private/var/mobile/Containers/Data/Application/UUID/Documents/Music/Track.flac",
            sourceID: "local",
            sourceType: .local
        ) == "Documents/Music/Track.flac")
        #expect(SongPathPresentationPolicy.displayPath(
            filePath: "/Users/private-name/Music/Track.flac",
            sourceID: "local",
            sourceType: .local
        ) == "~/Music/Track.flac")
    }

    @Test("NFS selection tokens become a source-relative path")
    func nfsSelectionIsDecoded() {
        let export = base64URL("/volume/Music")
        let relative = base64URL("/Live/Track.flac")
        #expect(SongPathPresentationPolicy.displayPath(
            filePath: "nfs::\(export)::\(relative)",
            sourceID: "nfs",
            sourceType: .nfs
        ) == "Music/Live/Track.flac")
    }

    @Test("Opaque identifiers and Apple Music paths are hidden")
    func privateOrMeaninglessPathsAreHidden() {
        #expect(SongPathPresentationPolicy.displayPath(
            filePath: "01HZX8QXJ2M7",
            sourceID: "cloud"
        ) == nil)
        #expect(SongPathPresentationPolicy.displayPath(
            filePath: "/Music/Track.m4a",
            sourceID: AppleMusicLibraryIdentity.sourceID
        ) == nil)
        #expect(SongPathPresentationPolicy.displayPath(
            filePath: "/Music/Track.m4a",
            sourceID: "legacy-apple-source",
            sourceType: .appleMusicLibrary
        ) == nil)
    }

    /// 短查询逐首看路径时的预筛: 显示路径里有的, 预筛绝不能先排除掉。
    @Test("Path prefilter never rejects a song whose display path matches")
    func pathPrefilterIsConservative() {
        let paths = [
            "https://user:password@example.com/音乐/Song%20Name.flac?X-Amz-Signature=secret#token",
            "/private/var/mobile/Containers/Data/Application/UUID/Documents/陈试声/某首歌.flac",
            "/Users/private-name/Music/Café/Track.flac",
            "C:\\Music\\林小测\\某年.mp3",
            "/songs/tr-100.flac",
            "/Music/Line\nBreak/歌.m4a",
            "nfs::\(base64URL("/volume/Music"))::\(base64URL("/现场/Track.flac"))",
            "   /Music/前后空白.flac  ",
        ]
        let queries = ["音", "音乐", "陈", "某首歌", "Ca", "café", "C", "林", "年", "tr", "10", "Do",
                       "Doc", "~/", "/", "u/", "e B", "歌", "现场", "空白", "Mu", "%", "zz"]
        for path in paths {
            let display = SongPathPresentationPolicy.displayPath(filePath: path, sourceID: "src")
            for query in queries where display?.localizedCaseInsensitiveContains(query) == true {
                #expect(
                    SongPathPresentationPolicy.displayPathMayContain(filePath: path, query: query),
                    "\(query) is in \(display ?? "") but the prefilter rejected \(path)"
                )
            }
        }
    }

    @Test("Path prefilter skips ASCII paths for Han queries and plain misses")
    func pathPrefilterRejectsCheaply() {
        #expect(!SongPathPresentationPolicy.displayPathMayContain(filePath: "/songs/tr-100.flac", query: "某首歌"))
        #expect(!SongPathPresentationPolicy.displayPathMayContain(filePath: "/Music/Album/Track.flac", query: "zq"))
        #expect(SongPathPresentationPolicy.displayPathMayContain(filePath: "/Music/某首歌.flac", query: "某首歌"))
        // 百分号编码和 NFS 令牌要解出来才知道, 不预筛。
        #expect(SongPathPresentationPolicy.displayPathMayContain(filePath: "/Music/%E6%99%B4.flac", query: "晴"))
        #expect(SongPathPresentationPolicy.displayPathMayContain(filePath: "nfs::abc::def", query: "晴"))
        // 查询里带分隔字符时显示路径可能是拼出来的, 同样不预筛。
        #expect(SongPathPresentationPolicy.displayPathMayContain(filePath: "/Music/Track.flac", query: "c/T"))
    }

    @Test("Server file path refresh detects missing or bare filename paths and upgrades safely")
    func serverFilePathRefreshAndUpgradePolicy() {
        var song = Song(id: "s1", title: "Track", fileFormat: .flac, filePath: "/songs/42.flac", sourceID: "srv")
        #expect(SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .navidrome))
        #expect(!SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .smb))

        song.serverFilePath = "01 - Track.flac"
        #expect(SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .fnMusic))

        song.serverFilePath = "/vol1/Music/Album/01 - Track.flac"
        #expect(!SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .fnMusic))
        #expect(!SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .navidrome))

        song.serverFilePath = "A-Lin/女也 2/后来的我们.flac"
        #expect(SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .navidrome))
        #expect(SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .subsonic))
        #expect(!SongPathPresentationPolicy.needsServerFilePathRefresh(for: song, sourceType: .airsonic))

        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: nil,
            fetched: #"C:\Music\Album\01.flac"#
        ) == "C:/Music/Album/01.flac")
        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: "01.flac",
            fetched: "/vol1/Music/Album/01.flac"
        ) == "/vol1/Music/Album/01.flac")
        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: "A-Lin/女也 2/后来的我们.flac",
            fetched: "/music/黄丽玲/后来的我们 - A-Lin.flac"
        ) == "/music/黄丽玲/后来的我们 - A-Lin.flac")
        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: "A-Lin/女也 2/后来的我们.flac",
            fetched: "黄丽玲/后来的我们 - A-Lin.flac"
        ) == "黄丽玲/后来的我们 - A-Lin.flac")
        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: "/music/黄丽玲/后来的我们 - A-Lin.flac",
            fetched: "A-Lin/女也 2/后来的我们.flac"
        ) == "/music/黄丽玲/后来的我们 - A-Lin.flac")
        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: "/vol1/Music/Album/01.flac",
            fetched: "01.flac"
        ) == "/vol1/Music/Album/01.flac")
        #expect(SongPathPresentationPolicy.resolvedServerFilePath(
            existing: "01.flac",
            fetched: "https://server/stream?token=secret"
        ) == "01.flac")
    }

    private func base64URL(_ value: String) -> String {
        Data(value.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

@Suite("Backfill state policies")
struct BackfillStatePolicyTests {
    @Test("Unknown duration can complete independently from title inspection")
    func independentInspectionLegs() {
        #expect(!MetadataBackfillEligibilityPolicy.needsBackfill(
            duration: 0,
            format: .dts,
            hasCoverArt: true,
            artworkGivenUp: false,
            titleChecked: true,
            durationInspectionComplete: true
        ))
        #expect(MetadataBackfillEligibilityPolicy.needsBackfill(
            duration: 0,
            format: .dts,
            hasCoverArt: true,
            artworkGivenUp: false,
            titleChecked: false,
            durationInspectionComplete: true
        ))
    }

    @Test("Cancellation does not consume a transient retry")
    func cancellationIsNeutral() {
        #expect(!MetadataBackfillRetryPolicy.shouldCountTransientFailure(
            isCancellation: true,
            isTransient: true
        ))
        #expect(MetadataBackfillRetryPolicy.shouldCountTransientFailure(
            isCancellation: false,
            isTransient: true
        ))
    }

    @Test("Automatic retry attempts stop at the persisted limit")
    func automaticRetryBudgetIsBounded() {
        var persistedCount = 0
        for expected in 1...MetadataBackfillRetryPolicy.maximumAutomaticAttempts {
            persistedCount = MetadataBackfillRetryPolicy.attemptCountAfterFailure(
                currentCount: persistedCount
            )
            #expect(persistedCount == expected)
        }

        #expect(MetadataBackfillRetryPolicy.hasExhaustedAutomaticAttempts(persistedCount))
        #expect(MetadataBackfillRetryPolicy.attemptCountAfterFailure(
            currentCount: persistedCount
        ) == MetadataBackfillRetryPolicy.maximumAutomaticAttempts)
    }

    @Test("Successful scans renew only exhausted source retry budgets")
    func successfulScanRecoveryIsBounded() {
        #expect(MetadataBackfillSourceRecoveryPolicy.shouldRenewRetryBudget(
            sourceAttemptCount: MetadataBackfillRetryPolicy.maximumAutomaticAttempts,
            unresolvedSongCount: 7
        ))
        #expect(!MetadataBackfillSourceRecoveryPolicy.shouldRenewRetryBudget(
            sourceAttemptCount: MetadataBackfillRetryPolicy.maximumAutomaticAttempts - 1,
            unresolvedSongCount: 7
        ))
        #expect(!MetadataBackfillSourceRecoveryPolicy.shouldRenewRetryBudget(
            sourceAttemptCount: MetadataBackfillRetryPolicy.maximumAutomaticAttempts,
            unresolvedSongCount: 0
        ))
    }
}

@Suite("User metadata protection")
struct SongUserMetadataPolicyTests {
    @Test("Background technical refresh preserves explicit tag edits")
    func preservesUserIdentityAndRefreshesDuration() {
        var existing = song(title: "手工标题", duration: 0)
        existing.artistName = "手工艺术家"
        existing.albumArtistName = "旧专辑艺术家"
        existing.userMetadataEditedAt = Date(timeIntervalSince1970: 1_750_000_000)

        var incoming = song(title: "源标题", duration: 192)
        incoming.artistName = "源艺术家"
        incoming.albumArtistName = "新专辑艺术家"
        incoming.bitRate = 320

        let merged = SongUserMetadataPolicy.preservingUserEdits(
            from: existing,
            in: incoming
        )
        #expect(merged.title == "手工标题")
        #expect(merged.artistName == "手工艺术家")
        #expect(merged.albumArtistName == "旧专辑艺术家")
        #expect(merged.duration == 192)
        #expect(merged.bitRate == 320)
        #expect(merged.userMetadataEditedAt == existing.userMetadataEditedAt)
    }

    @Test("Background refresh fills album artist for legacy edited songs")
    func fillsLegacyAlbumArtistWithoutReplacingUserArtist() {
        var existing = song(title: "手工标题", duration: 0)
        existing.artistName = "手工艺术家"
        existing.userMetadataEditedAt = Date(timeIntervalSince1970: 1_750_000_000)

        var incoming = song(title: "源标题", duration: 192)
        incoming.artistName = "源艺术家"
        incoming.albumArtistName = "源专辑艺术家"

        let merged = SongUserMetadataPolicy.preservingUserEdits(
            from: existing,
            in: incoming
        )
        #expect(merged.artistName == "手工艺术家")
        #expect(merged.albumArtistName == "源专辑艺术家")
    }

    @Test("A scrape that changes visible fields is stamped so file tags cannot revert it")
    func scrapeChangesAreStampedAndSurviveTagRereads() {
        let original = song(title: "01 track", duration: 180)
        var scraped = original
        scraped.title = "某首歌"
        scraped.year = 2003
        let editedAt = Date(timeIntervalSince1970: 1_790_000_000)

        let stamped = SongUserMetadataPolicy.stampingUserEdit(original: original, updated: scraped, at: editedAt)
        #expect(stamped.userMetadataEditedAt == editedAt)

        // The next tag read sees the file's own (stale) values again.
        var reread = stamped
        reread.title = "01 track"
        reread.year = nil
        reread.userMetadataEditedAt = nil
        let merged = SongUserMetadataPolicy.preservingUserEdits(from: stamped, in: reread)
        #expect(merged.title == "某首歌")
        #expect(merged.year == 2003)

        var coverOnly = original
        coverOnly.coverArtFileName = "cover-hash.jpg"
        #expect(SongUserMetadataPolicy.stampingUserEdit(original: original, updated: coverOnly).userMetadataEditedAt != nil)
    }

    @Test("Lyrics-only or unchanged scrapes stay unstamped")
    func unchangedScrapeIsNotStamped() {
        let original = song(title: "某首歌", duration: 180)
        var lyricsOnly = original
        lyricsOnly.lyricsFileName = "lyrics-hash.json"
        lyricsOnly.duration = 181
        #expect(SongUserMetadataPolicy.stampingUserEdit(original: original, updated: lyricsOnly).userMetadataEditedAt == nil)
    }

    @Test("MusicKit artwork query-order and fas/fat to aat/mt churn preserves stored cover reference")
    func ignoresReorderedMusicKitArtworkQueryParameters() {
        var existing = song(title: "Apple Music Track", duration: 210)
        existing.coverArtFileName = "musicKit://artwork/library/4BF51AD5-168A-4B05-9546-B6A2E783CDF2/600x600?at=item&fas=cloud&fat=Music5%2Fv4%2Fa4%2F33%2Fac%2F075678279621%2Ejpg&id=411&lid=4BF51AD5-168A-4B05-9546-B6A2E783CDF2"

        var switchedToAAT = existing
        switchedToAAT.coverArtFileName = "musicKit://artwork/library/4BF51AD5-168A-4B05-9546-B6A2E783CDF2/600x600?aat=Music5%2Fv4%2Fa4%2F33%2Fac%2F075678279621%2Ejpg&at=item&id=411&lid=4BF51AD5-168A-4B05-9546-B6A2E783CDF2&mt=music"

        let merged = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: switchedToAAT)
        #expect(merged.coverArtFileName == existing.coverArtFileName)
        #expect(merged == existing)

        var changedAsset = existing
        changedAsset.coverArtFileName = "musicKit://artwork/library/4BF51AD5-168A-4B05-9546-B6A2E783CDF2/600x600?aat=Music5%2Fv4%2Fa4%2F33%2Fac%2F999999999999%2Ejpg&at=item&id=411&lid=4BF51AD5-168A-4B05-9546-B6A2E783CDF2&mt=music"
        let updated = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: changedAsset)
        #expect(updated.coverArtFileName == changedAsset.coverArtFileName)
    }

    private func song(title: String, duration: TimeInterval) -> Song {
        Song(
            id: "song",
            title: title,
            duration: duration,
            fileFormat: .mp3,
            filePath: "/song.mp3",
            sourceID: "source",
            fileSize: 1_024
        )
    }
}
