import AVFoundation
import CryptoKit
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// M4A 标签写回:SFB 0.12.1 把专辑写成 `©ALB`(那时保存的文件里还留着)、没封面时写一个空 `covr`
/// (AVFoundation 读到它就停),以前改专辑名要靠 AVFoundation 整文件重导出,导出时只带上它读得到的标签,
/// 曲名、艺人会被冲掉。
final class M4ATagWritebackTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseM4ATagTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Core Audio 现写的 M4A:只有 iTunSMPB,没有曲名、专辑,也没有封面。
    private func makeFixture() throws -> URL {
        let url = directory.appendingPathComponent("fixture-\(UUID().uuidString).m4a")
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 22_050))
        buffer.frameLength = 22_050
        try file.write(from: buffer)
        return url
    }

    private func tags(title: String, album: String?) -> EmbeddedMetadataEdits.Tags {
        .init(title: title, artist: "Artist", albumTitle: album, genre: nil, year: nil, trackNumber: 1, discNumber: nil)
    }

    private func avFoundationValues(at url: URL) async throws -> [AVMetadataIdentifier: String] {
        var values: [AVMetadataIdentifier: String] = [:]
        for item in try await AVURLAsset(url: url).load(.metadata) {
            guard let identifier = item.identifier, let value = try await item.load(.stringValue) else { continue }
            values[identifier] = value
        }
        return values
    }

    func testScrapeWritesOnlySelectedTagsAndProtectsTheFileDuringFillAndOverwrite() async throws {
        let url = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: tags(title: "File title", album: "File album"), coverData: nil, lyrics: .keep), to: url)
        let path = "/" + url.lastPathComponent
        let connector = LocalFileSource(sourceID: "local", basePath: directory)
        var song = Song(id: "scrape", title: "Proposed title", albumTitle: "Proposed album", artistName: "Other artist",
                        duration: 1, fileFormat: .m4a, filePath: path, sourceID: "local")
        song.year = 2018
        let original = try await connector.embeddedMetadataSnapshot(for: path)
        song = original.applyingIdentity(to: song)
        var policy = EmbeddedAssetWritePolicy()
        policy.tagFields = [.album, .year]
        _ = try await connector.writeEmbeddedAssets(original: song, coverData: nil, lyrics: .keep, policy: policy)
        var written = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertEqual(written.year, 2018)
        XCTAssertEqual(written.albumTitle, "File album")
        XCTAssertEqual(written.title, "File title")
        XCTAssertEqual(written.artist, "Artist")

        policy.overwritesTags = [.album]
        do {
            _ = try await connector.writeEmbeddedAssets(original: song, coverData: nil, lyrics: .keep, policy: policy)
            XCTFail("The old file revision may not authorize a second write")
        } catch EmbeddedMetadataCoordinatedWritebackError.conflict {}
        let refreshed = try await connector.embeddedMetadataSnapshot(for: path)
        _ = try await connector.writeEmbeddedAssets(original: refreshed.applyingIdentity(to: song), coverData: nil,
                                                    lyrics: .keep, policy: policy)
        written = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertEqual(written.albumTitle, "Proposed album")
        XCTAssertEqual(written.year, 2018)
        XCTAssertEqual(written.artist, "Artist")
    }

    func testLocalLyricsEditorCapturesTheMovedFileAndRejectsAReplacementAfterOpening() async throws {
        let input = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: tags(title: "File title", album: "Album"), coverData: nil, lyrics: .set("Old words")), to: input)
        let path = "/" + input.lastPathComponent
        let first = LocalFileSource(sourceID: "local", basePath: directory)
        let initial = try await first.metadataWritebackState(for: path)
        let song = initial.applyingIdentity(to: Song(id: "local-song", title: "File title", albumTitle: "Album",
            artistName: "Artist", duration: 1, fileFormat: .m4a, filePath: path, sourceID: "local"))

        let moved = directory.appendingPathComponent("NewContainer", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let audio = moved.appendingPathComponent(input.lastPathComponent)
        try FileManager.default.copyItem(at: input, to: audio)
        let source = MusicSource(id: "local", name: "Music", type: .local, basePath: moved.path)
        let local = LocalFileSource(sourceID: source.id, basePath: moved)
        let manager = await SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let migrated = try await local.metadataWritebackState(for: path)
        XCTAssertEqual(try Data(contentsOf: audio), try Data(contentsOf: input))
        XCTAssertFalse(migrated.matchesScannedSong(song, revisionFoldsSidecarFingerprints: true))
        let captured = await manager.localLyricsEditingIdentity(for: song)
        let opened = try XCTUnwrap(captured)
        XCTAssertTrue(migrated.matchesScannedSong(opened))
        _ = try await local.writeEmbeddedAssets(original: opened, coverData: nil, lyrics: .set("Saved words"), policy: .replace)
        let saved = await FileMetadataReader.read(from: audio)
        XCTAssertEqual(saved.lyricsText, "Saved words")

        let next = await manager.localLyricsEditingIdentity(for: song)
        let secondOpening = try XCTUnwrap(next)
        var external = try Data(contentsOf: audio)
        let range = try XCTUnwrap(external.range(of: Data("File title".utf8)))
        external.replaceSubrange(range, with: Data("New singer".utf8))
        try external.write(to: audio, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(secondOpening.lastModified)],
                                              ofItemAtPath: audio.path)
        do {
            _ = try await local.writeEmbeddedAssets(original: secondOpening, coverData: nil, lyrics: .set("Stale words"), policy: .replace)
            XCTFail("A replacement after the edit began must keep its content")
        } catch EmbeddedMetadataCoordinatedWritebackError.conflict {}
        XCTAssertEqual(try Data(contentsOf: audio), external)
    }

    func testAlbumArtistMergeWritesBothFieldsAndKeepsUnchangedTags() async throws {
        let url = try makeFixture()
        var before = tags(title: "Song", album: "Album")
        before.albumArtist = "English B"
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: before, coverData: nil, lyrics: .keep), to: url)
        let after = EmbeddedMetadataEdits.Tags(title: "Ignored", artist: "中文A; Guest", albumTitle: "Ignored",
            genre: nil, year: nil, trackNumber: nil, discNumber: nil, albumArtist: "中文A")
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: after, coverData: nil, lyrics: .keep, changedFields: [.artist, .albumArtist]), to: url)
        let written = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertEqual(written.artist, "中文A; Guest")
        XCTAssertEqual(written.albumArtist, "中文A")
        XCTAssertEqual(written.title, "Song")
        XCTAssertEqual(written.albumTitle, "Album")
        let read = await FileMetadataReader.read(from: url)
        XCTAssertEqual(read.albumArtist, "中文A")
    }

    /// 只改专辑艺术家：写进文件、再清掉，别的标签都不动 (#734)。
    func testAlbumArtistAloneIsWrittenAndCleared() async throws {
        let url = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: tags(title: "Song", album: "Album"), coverData: nil, lyrics: .keep), to: url)
        for name in ["The Quiet Pier", "群星", nil] as [String?] {
            var edited = tags(title: "Ignored", album: "Ignored")
            edited.albumArtist = name
            _ = try await EmbeddedMetadataWriter.writeAndVerify(
                .init(tags: edited, coverData: nil, lyrics: .keep, changedFields: [.albumArtist]), to: url)
            let written = try EmbeddedMetadataWriter.currentTags(at: url)
            XCTAssertEqual(written.albumArtist, name)
            XCTAssertEqual([written.title, written.artist, written.albumTitle], ["Song", "Artist", "Album"])
            let read = await FileMetadataReader.read(from: url)
            XCTAssertEqual(read.artist, "Artist")
        }
    }

    /// 文件里没写专辑艺术家时，资料库用歌曲艺术家顶上：别处改过文件，也不该当成两边都改了专辑艺术家。
    func testAFileWithoutAnAlbumArtistIsNotAConflict() async throws {
        let url = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: tags(title: "Song", album: "Album"), coverData: nil, lyrics: .keep), to: url)
        let fileTags = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertNil(fileTags.albumArtist)
        var original = Song(id: "s", title: "Song", albumTitle: "Album", artistName: "Artist", albumArtistName: "Artist",
                            trackNumber: 1, fileFormat: .m4a, filePath: url.path, sourceID: "smb")
        XCTAssertEqual(TagMetadataWritebackField.albumArtist.fileValue(in: fileTags, for: original), "Artist")
        var updated = original
        updated.title = "New"
        XCTAssertEqual(TagMetadataWritebackField.adoptChangesElsewhere(
            from: fileTags, original: &original, updated: &updated, userChanged: [.title]), [])
        XCTAssertEqual(updated.albumArtistName, "Artist")
    }

    func testAllTagsSurviveAndStayReadableByAVFoundation() async throws {
        let url = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: tags(title: "Song", album: "Album"), coverData: nil, lyrics: .keep),
            to: url
        )
        let sfb = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertEqual(sfb.title, "Song")
        XCTAssertEqual(sfb.artist, "Artist")
        XCTAssertEqual(sfb.albumTitle, "Album")

        let av = try await avFoundationValues(at: url)
        XCTAssertEqual(av[.iTunesMetadataSongName], "Song")
        XCTAssertEqual(av[.iTunesMetadataArtist], "Artist")
        XCTAssertEqual(av[.iTunesMetadataAlbum], "Album")
    }

    /// 每毫秒看一次进程占了多少内存，记下最高的一次。
    private final class FootprintPeak: @unchecked Sendable {
        private let lock = NSLock()
        private var top: UInt64 = 0
        private var running = true

        init() {
            Thread { [self] in while sample() { usleep(1_000) } }.start()
        }

        private func sample() -> Bool {
            let now = MusicLibrary.residencyFootprintBytes() ?? 0
            lock.lock()
            defer { lock.unlock() }
            top = max(top, now)
            return running
        }

        func stop() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            running = false
            return top
        }
    }

    /// 有声书动辄几百 MB：换封面、改歌词、读回和算摘要都不把音频放进内存，手机上会被系统直接结束。
    func testSavingIntoALargeAudiobookDoesNotHoldItInMemory() async throws {
        let url = try makeFixture()
        let drawn = await MainActor.run {
            [UIColor.orange, UIColor.blue].map { color in
                UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
                    color.setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
                }.pngData()
            }
        }
        let covers = try drawn.map { try XCTUnwrap($0) }
        let words = "[00:01.00]Paper boats", edited = "[00:01.00]Paper lanterns"
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            .init(tags: tags(title: "Song", album: "Album"), coverData: covers[0], lyrics: .set(words)), to: url)

        // 后面接一大段空的音频数据（稀疏文件，不占盘）。
        let size = 192 << 20
        let file = try FileHandle(forWritingTo: url)
        let end = try file.seekToEnd()
        try file.write(contentsOf: withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) } + Data("mdat".utf8))
        try file.truncate(atOffset: end + UInt64(size))
        try file.close()

        let request = EmbeddedLyricsFieldRequest(.replace(text: edited, anchor: words))
        defer { _ = EmbeddedLyricsFieldReports.take(request.id) }
        let before = try XCTUnwrap(MusicLibrary.residencyFootprintBytes())
        let peak = FootprintPeak()
        let digest: String
        do {
            defer { _ = peak.stop() }
            _ = try await EmbeddedMetadataWriter.writeAndVerify(
                .init(tags: tags(title: "Renamed", album: "Album"), coverData: covers[1], lyrics: .keep), to: url)
            _ = try await EmbeddedMetadataWriter.writeAndVerify(
                .init(tags: nil, coverData: nil, lyrics: .field(request)), to: url)
            digest = try SHA256FileDigest.hexDigest(at: url)
        }
        let added = Int64(peak.stop()) - Int64(before)
        XCTAssertLessThan(added, Int64(size / 2), "the audio stays on disk")

        let saved = try Data(contentsOf: url, options: .mappedIfSafe)
        XCTAssertGreaterThan(saved.count, size)
        XCTAssertEqual(digest, SHA256.hash(data: saved).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(try EmbeddedPictureArchive.pictures(in: saved, format: .m4a).map(\.data), [covers[1]])
        XCTAssertEqual(try EmbeddedMetadataWriter.currentTags(at: url).title, "Renamed")
        let read = await FileMetadataReader.read(from: saved, fileExtension: "m4a")
        XCTAssertEqual(read.lyricsText, edited)
        XCTAssertEqual(read.coverArtData, covers[1])
    }

    func testChangingOnlyTheAlbumKeepsTheTitleAndLeavesNoUppercaseAlbum() async throws {
        let url = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: tags(title: "Song", album: "Old"), coverData: nil, lyrics: .keep),
            to: url
        )
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(
                tags: tags(title: "Song", album: "New"),
                coverData: nil,
                lyrics: .keep,
                changedFields: [.album]
            ),
            to: url
        )
        let sfb = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertEqual(sfb.title, "Song")
        XCTAssertEqual(sfb.albumTitle, "New")
        let av = try await avFoundationValues(at: url)
        XCTAssertEqual(av[.iTunesMetadataAlbum], "New")
        XCTAssertEqual(av[.iTunesMetadataSongName], "Song")

        let data = try Data(contentsOf: url)
        XCTAssertNil(data.range(of: Data([0xA9, 0x41, 0x4C, 0x42])), "©ALB should be renamed to ©alb")
        XCTAssertEqual(occurrences(of: Data([0xA9, 0x61, 0x6C, 0x62]), in: data), 1, "only the new album item stays ©alb")
    }

    /// A file saved while SFB wrote the album as `©ALB`: the album sits only
    /// under the upper-case name.
    private func makeLegacyUppercaseAlbumFixture(album: String) async throws -> URL {
        let url = try makeFixture()
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(tags: tags(title: "Song", album: album), coverData: nil, lyrics: .keep),
            to: url
        )
        var data = try Data(contentsOf: url)
        let lower = Data([0xA9, 0x61, 0x6C, 0x62])
        let range = try XCTUnwrap(data.range(of: lower))
        data.replaceSubrange(range, with: Data([0xA9, 0x41, 0x4C, 0x42]))
        try data.write(to: url)
        return url
    }

    func testEditedAlbumWinsOverALeftoverUppercaseAlbum() async throws {
        let url = try await makeLegacyUppercaseAlbumFixture(album: "Stale")
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(
                tags: tags(title: "Song", album: "Edited"),
                coverData: nil,
                lyrics: .keep,
                changedFields: [.album]
            ),
            to: url
        )
        XCTAssertEqual(try EmbeddedMetadataWriter.currentTags(at: url).albumTitle, "Edited")
        let data = try Data(contentsOf: url)
        XCTAssertNil(data.range(of: Data([0xA9, 0x41, 0x4C, 0x42])), "the stale ©ALB is dropped")
        XCTAssertNil(data.range(of: Data("Stale".utf8)))
    }

    func testUntouchedAlbumRecoversALeftoverUppercaseAlbum() async throws {
        let url = try await makeLegacyUppercaseAlbumFixture(album: "Intended")
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(
                tags: tags(title: "Renamed", album: nil),
                coverData: nil,
                lyrics: .keep,
                changedFields: [.title]
            ),
            to: url
        )
        let sfb = try EmbeddedMetadataWriter.currentTags(at: url)
        XCTAssertEqual(sfb.title, "Renamed")
        XCTAssertEqual(sfb.albumTitle, "Intended")
        XCTAssertNil(try Data(contentsOf: url).range(of: Data([0xA9, 0x41, 0x4C, 0x42])))
    }

    private func occurrences(of needle: Data, in data: Data) -> Int {
        var count = 0
        var searchRange = data.startIndex..<data.endIndex
        while let found = data.range(of: needle, in: searchRange) {
            count += 1
            searchRange = found.upperBound..<data.endIndex
        }
        return count
    }

    @MainActor
    func testScannedMultiVersionMusicRemainsPlayableAfterClearingLyrics() async throws {
        let files = FileManager.default
        let seed = files.temporaryDirectory.appendingPathComponent("PrimuseMediaVersionsSeed")
        try XCTSkipUnless(files.fileExists(atPath: seed.appendingPathComponent("Replacement.png").path),
                          "Requires the multi-version music acceptance fixture")
        let music = directory.appendingPathComponent("Music", isDirectory: true)
        try files.copyItem(at: seed, to: music)
        let audio = music.appendingPathComponent("Glass Harbor Versions.m4a")
        let original = try Data(contentsOf: audio)
        let originalPictures = try EmbeddedPictureArchive.pictures(in: original, format: .m4a)
        let embedded = try EmbeddedLyricsArchive.entries(in: original, fileExtension: "m4a")
        XCTAssertEqual(originalPictures.count, 3)
        XCTAssertEqual(embedded.count, 2)
        let tagOnly = EmbeddedMetadataEdits(tags: tags(title: "Glass Harbor Review", album: nil),
                                           coverData: nil, lyrics: .keep, changedFields: [.title])
        _ = try await EmbeddedMetadataWriter.writeAndVerify(tagOnly, to: audio)
        let renamed = try Data(contentsOf: audio)
        XCTAssertEqual(try EmbeddedPictureArchive.pictures(in: renamed, format: .m4a), originalPictures)
        XCTAssertEqual(try EmbeddedLyricsArchive.entries(in: renamed, fileExtension: "m4a"), embedded)
        let middle = try XCTUnwrap(originalPictures.dropFirst().first)
        let source = MusicSource(id: UUID().uuidString, name: "Versions", type: .local, basePath: music.path)
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("Sources"))
        try store.addDurably(source)
        let connector = LocalFileSource(sourceID: source.id, basePath: music)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("Library"))

        func scan() async throws -> Song {
            for try await item in try await connector.scanSongs(from: "/") where item.song.fileFormat == .m4a {
                return item.song
            }
            throw NSError(domain: "LyricsVersionAcceptance", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Music scan produced no M4A"])
        }
        func versions(_ song: Song) async throws -> [LyricsDocumentCatalog.Entry] {
            switch await LyricsDocumentCatalog.load(for: song, sourceManager: manager, sourcesStore: store) {
            case .documents(let documents):
                XCTAssertNil(documents.sourceError)
                return documents.entries
            default: throw NSError(domain: "LyricsVersionAcceptance", code: 1)
            }
        }

        let firstScan = try await scan()
        let replacement = try Data(contentsOf: music.appendingPathComponent("Replacement.png"))
        let song = try await manager.writeEmbeddedPictures([middle.id: replacement], for: firstScan)
        let changed = try Data(contentsOf: audio)
        var expectedPictures = originalPictures.map(\.data)
        expectedPictures[1] = replacement
        XCTAssertEqual(try EmbeddedPictureArchive.pictures(in: changed, format: .m4a).map(\.data), expectedPictures)
        XCTAssertEqual(try EmbeddedLyricsArchive.entries(in: changed, fileExtension: "m4a"), embedded)
        let all = try await versions(song)
        XCTAssertEqual(all.count, 4)
        let selected = try XCTUnwrap(all.first { $0.name.hasSuffix(".en.lrc") })
        try await LyricsDocumentCatalog.activate(selected, for: song, sourceManager: manager)
        let selectedLines = await LyricsLoader.load(for: song, sourceManager: manager, allowsAutomaticOnlineLyrics: false)
        XCTAssertEqual(selectedLines.first?.text, "A copper bird unfolds")
        let single = try XCTUnwrap(all.first(where: \.isEmbedded))
        try await LyricsDocumentCatalog.remove([single], for: song, sourceManager: manager, sourcesStore: store, library: library)
        let updated = try await scan()
        let remaining = try await versions(updated)
        XCTAssertEqual(remaining.count, 3)
        try await LyricsDocumentCatalog.remove(remaining, for: updated, sourceManager: manager, removeAll: true,
                                              sourcesStore: store, library: library)
        let rescanned = try await scan()
        XCTAssertEqual(rescanned.id, firstScan.id)
        let reopened = try await versions(rescanned)
        XCTAssertTrue(reopened.isEmpty)
        let written = try Data(contentsOf: audio)
        XCTAssertTrue(try EmbeddedLyricsArchive.entries(in: written, fileExtension: "m4a").isEmpty)
        XCTAssertEqual(try EmbeddedPictureArchive.pictures(in: written, format: .m4a).map(\.data), expectedPictures)
        for language in ["zh", "en"] {
            XCTAssertFalse(files.fileExists(atPath: audio.deletingPathExtension().appendingPathExtension(language + ".lrc").path))
        }
        let player = try AVAudioPlayer(contentsOf: audio)
        player.volume = 0.01
        defer { player.stop() }
        XCTAssertTrue(player.play())
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThan(player.currentTime, 0.2)
        let onPlayback = await LyricsLoader.load(for: rescanned, sourceManager: manager)
        XCTAssertTrue(onPlayback.isEmpty)
    }
}

/// Sources without a per-file lookup (Synology, QNAP, FTP) read a file's state from its folder listing,
/// and replace the file only when that state still matches.
final class ListedWritebackStateTests: XCTestCase {
    /// One name in its two Unicode spellings. Swift `==` cannot tell them apart; a server can hold both.
    private static let spellings = ["/Music/caf\u{E9}.flac", "/Music/cafe\u{301}.flac"]

    func testReadsTheRequestedSpellingWhicheverIsListedFirst() async throws {
        for (own, twin) in zip(Self.spellings, Self.spellings.reversed()) {
            for listing in [[(own, "own"), (twin, "twin")], [(twin, "twin"), (own, "own")]] {
                let state = try await ListedStateFixture(listing).metadataWritebackState(for: own)
                XCTAssertEqual(state.revision, "own")
            }
        }
    }

    func testDoesNotBorrowAnotherEntryForAMissingFile() async {
        let own = Self.spellings[0]
        let others = [
            ListedStateFixture([(Self.spellings[1], "same")]),
            ListedStateFixture([(own, "same")], isDirectory: true),
            ListedStateFixture([("/Other/caf\u{E9}.flac", "same")]),
            ListedStateFixture([("/Music/Music/caf\u{E9}.flac", "same")]),
            ListedStateFixture([("/Music/Caf\u{E9}.flac", "same")]),
        ]
        for fixture in others {
            let state = try? await fixture.metadataWritebackState(for: own)
            XCTAssertNil(state)
        }
    }

    func testConflictingRevisionsForTheSamePathBlockWriteback() async {
        let fixture = ListedStateFixture([("/Music/a.flac", "old"), ("//Music/a.flac", "new")])
        do {
            _ = try await fixture.metadataWritebackState(for: "/Music/a.flac")
            XCTFail("Ambiguous revisions cannot authorize replacement")
        } catch EmbeddedMetadataWritebackSourceError.conflict {
        } catch {
            XCTFail("Expected a conflict, got \(error)")
        }
    }

    func testATwinInTheSameStateDoesNotApproveOverwritingAChangedFile() async throws {
        for (own, twin) in zip(Self.spellings, Self.spellings.reversed()) {
            let expected = ListedStateFixture.state("same")
            // Another client replaced the file, or took it away, while the twin stayed as it was.
            for listing in [[(twin, "same"), (own, "changed")], [(twin, "same")]] {
                let fixture = ListedStateFixture(listing)
                do {
                    try await fixture.replaceMetadataFile(at: own, with: URL(fileURLWithPath: "/unused"), expected: expected)
                    XCTFail("Overwrote a file that no longer matches")
                } catch { }
                let replaced = await fixture.replaced
                XCTAssertEqual(replaced, [])
            }
            // An unrelated change to the twin does not block the write.
            let fixture = ListedStateFixture([(twin, "changed"), (own, "same")])
            try await fixture.replaceMetadataFile(at: own, with: URL(fileURLWithPath: "/unused"), expected: expected)
            let replaced = await fixture.replaced
            XCTAssertEqual(replaced, [own])
        }
    }

    func testAcceptsTheSlashFormsThatConnectorsStoreAndList() async throws {
        for (stored, listed) in [
            ("/Music/a.flac", "/Music/a.flac"),
            ("//Music/a.flac", "/Music/a.flac"), // QNAP: a share picked from the root listing
            ("/Music/a.flac", "//Music/a.flac"),
            ("/Music//a.flac", "/Music/a.flac"), // QNAP: a folder entered with a trailing slash
            ("Music/a.flac", "/Music/a.flac"),
            ("a.flac", "/a.flac"),
        ] {
            let state = try await ListedStateFixture([(listed, "own")]).metadataWritebackState(for: stored)
            XCTAssertEqual(state.revision, "own", stored)
        }
    }
}

/// An in-memory folder listing, and a replace that checks the state first, as the three sources do.
private actor ListedStateFixture: EmbeddedMetadataWritebackAdapter {
    nonisolated let sourceID = "listed-state-fixture"
    nonisolated let supportsSidecarWriting = true
    private let listing: [(path: String, revision: String)]
    private let isDirectory: Bool
    private(set) var replaced: [String] = []
    init(_ listing: [(String, String)], isDirectory: Bool = false) {
        self.listing = listing.map { (path: $0.0, revision: $0.1) }
        self.isDirectory = isDirectory
    }
    static func state(_ revision: String) -> EmbeddedMetadataRemoteFileState {
        .init(fileSize: 8, modifiedDate: Date(timeIntervalSince1970: 100), revision: revision)
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listing.map { .init(name: ($0.path as NSString).lastPathComponent, path: $0.path, isDirectory: isDirectory,
            size: 8, modifiedDate: Date(timeIntervalSince1970: 100), revision: $0.revision) }
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        try await listedMetadataWritebackState(for: path)
    }
    func replaceMetadataFile(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws {
        guard expected.matches(try await metadataWritebackState(for: path)) else { throw EmbeddedMetadataWritebackSourceError.conflict }
        replaced.append(path)
    }
}
