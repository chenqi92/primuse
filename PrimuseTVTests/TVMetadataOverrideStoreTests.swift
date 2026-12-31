#if os(tvOS)
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

/// 本机改动台账:同一首歌的记录合并、「挑过候选」不被降级、副本去重与回收。
final class TVMetadataOverrideStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-override-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testChosenEntryIsNotDowngradedAndKeepsEarlierCover() async throws {
        let store = TVMetadataOverrideStore(directory: directory)
        let cover = Data([0xFF, 0xD8, 0xFF, 0x01])
        let fields = ScrapedMetadataMergePolicy.Fields(title: "Title", artist: "Artist")
        await store.record(
            songID: "song-1", kind: .chosen, editedAt: Date(timeIntervalSince1970: 100),
            fields: fields, cover: cover, lyrics: nil
        )
        await store.record(
            songID: "song-1", kind: .filledMissing, editedAt: Date(timeIntervalSince1970: 200),
            fields: nil, cover: nil, lyrics: nil
        )

        let entries = await store.allEntries()
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .chosen)
        XCTAssertEqual(entry.fields, fields)
        XCTAssertEqual(entry.editedAt, Date(timeIntervalSince1970: 200))
        XCTAssertEqual(entry.coverFile, TVMetadataOverrideStore.contentName(of: cover))
        let storedCover = await store.coverData(for: entry)
        XCTAssertEqual(storedCover, cover)
    }

    func testEntriesSurviveReloadAndUnreferencedCopiesAreRemoved() async throws {
        let cover = Data([0x89, 0x50, 0x4E, 0x47])
        do {
            let store = TVMetadataOverrideStore(directory: directory)
            await store.record(
                songID: "song-2", kind: .filledMissing, editedAt: Date(timeIntervalSince1970: 10),
                fields: nil, cover: cover, lyrics: nil
            )
        }
        let reloaded = TVMetadataOverrideStore(directory: directory)
        let entries = await reloaded.allEntries()
        XCTAssertEqual(entries.map(\.songID), ["song-2"])

        // 只剩封面的记录丢掉封面后整条删掉,副本文件也跟着回收。
        await reloaded.dropCover(songID: "song-2")
        let remaining = await reloaded.allEntries()
        XCTAssertTrue(remaining.isEmpty)
        let copy = directory
            .appendingPathComponent("tv-metadata-overrides", isDirectory: true)
            .appendingPathComponent(TVMetadataOverrideStore.contentName(of: cover))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testManualEditWithoutMatchesOnlyOverridesEditedTagsOnReload() async throws {
        let song = Song(id: "local-test", title: "Before", fileFormat: .flac, filePath: "one.flac", sourceID: "src")
        var draft = ScrapeReviewDraft.manualOnly(song: song, settings: ScraperSettings())
        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText("Folk", for: .genre)
        form.setText("2024-02-29", for: .year)
        XCTAssertTrue(draft.applyManualEdits(from: form))
        var request = ScraperSettings().reviewFields(for: song, parts: .all)
        request.fields.formIntersection(draft.selected.keys)
        let chosen = request.merging(song.scrapeFields, candidate: .init(draft.proposedTags(on: song)))
        let store = TVMetadataOverrideStore(directory: directory)
        await store.record(songID: song.id, kind: .chosen, editedAt: Date(), fields: chosen, cover: nil,
                           lyrics: nil, fieldRequest: request, originalFields: song.scrapeFields)
        let entries = await TVMetadataOverrideStore(directory: directory).allEntries()
        let entry = try XCTUnwrap(entries.first)
        let incoming = ScrapedMetadataMergePolicy.Fields(title: "After", genre: "Pop")
        let restored = entry.effectiveRequest.merging(incoming, candidate: .init(try XCTUnwrap(entry.fields)))
        XCTAssertEqual(restored.genre, "Folk")
        XCTAssertEqual(restored.year, 2024)
        XCTAssertEqual(restored.releaseDateTag, 20240229)
        XCTAssertEqual(restored.title, "After")
    }

    func testMixedRulesReplayOnlyChangedFieldsAfterReload() async throws {
        let original = ScrapedMetadataMergePolicy.Fields(title: "Copper Sky", year: 1999)
        var local = original
        local.genre = "Folk"
        local.year = 2024
        var request = ScrapeFieldRequest()
        request.fields = [.year, .genre]
        request.overwrites = [.year]
        let store = TVMetadataOverrideStore(directory: directory)
        await store.record(songID: "song", kind: .filledMissing, editedAt: Date(), fields: local,
                           cover: nil, lyrics: nil, fieldRequest: request, originalFields: original)
        let entries = await TVMetadataOverrideStore(directory: directory).allEntries()
        let entry = try XCTUnwrap(entries.first)
        let incoming = ScrapedMetadataMergePolicy.Fields(title: "New catalogue title", year: 2001, genre: "Jazz")
        let replay = entry.effectiveRequest.needed(for: incoming, hasCover: false, hasLyrics: false)
        let restored = replay.merging(incoming, candidate: .init(try XCTUnwrap(entry.fields)))
        XCTAssertEqual(restored.year, 2024)
        XCTAssertEqual(restored.genre, "Jazz")
        XCTAssertEqual(restored.title, incoming.title)
    }

    // MARK: - TV 百度网盘封面读取与兜底回归测试

    func testBaiduPanMetadataReaderPoolReadsEmbeddedAndSidecarCovers() async throws {
        let source = MusicSource(id: "baidu-\(UUID().uuidString)", name: "百度网盘", type: .baiduPan)
        XCTAssertTrue(TVMetadataReaderPool.canRead(source))
        XCTAssertTrue(TVPlaybackMetadataPolicy.supports(.baiduPan))
        XCTAssertTrue(TVSourceAssetReader.supports(.baiduPan))

        let embeddedCover = try makeJPEG(color: .systemRed, side: 48)
        let folderCover = try makeJPEG(color: .systemBlue, side: 48)
        let taggedMP3 = makeID3v23MP3(title: "夜航", artist: "李示浩", album: "纸船", apicJPEG: embeddedCover)
        let bareMP3 = makeID3v23MP3(title: "回声", artist: "李示浩", album: "纸船", apicJPEG: nil)

        let fixtureID = UUID().uuidString
        TVBaiduArtworkFixtureProtocol.register(id: fixtureID, objects: [
            "/Music/纸船/01.mp3": taggedMP3,
            "/Music/纸船/02.mp3": bareMP3,
            "/Music/纸船/cover.jpg": folderCover,
        ], redirectFirstHop: true)
        defer { TVBaiduArtworkFixtureProtocol.unregister(id: fixtureID) }

        let registry = StreamResolverRegistry(endpointProbe: { _ in })
        await registry.register(TVBaiduArtworkFixtureResolver(fixtureID: fixtureID), for: [.baiduPan])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TVBaiduArtworkFixtureProtocol.self]
        let session = URLSession(configuration: configuration, delegate: TVInsecureTLSDelegate(), delegateQueue: nil)

        let sidecars = SidecarDirectoryIndex<TVDirEntry>([
            .init(name: "01.mp3", isDir: false, size: Int64(taggedMP3.count), path: "/Music/纸船/01.mp3"),
            .init(name: "02.mp3", isDir: false, size: Int64(bareMP3.count), path: "/Music/纸船/02.mp3"),
            .init(name: "cover.jpg", isDir: false, size: Int64(folderCover.count), path: "/Music/纸船/cover.jpg"),
        ])
        let pool = TVMetadataReaderPool(
            source: source,
            credential: .init(token: "fixture-token"),
            rereadMetadata: true,
            registry: registry,
            session: session
        )

        let firstSong = Song(
            id: "baidu-song-1-\(UUID().uuidString)",
            title: "01.mp3",
            fileFormat: .mp3,
            filePath: "/Music/纸船/01.mp3",
            sourceID: source.id,
            fileSize: Int64(taggedMP3.count),
            coverArtFileName: "/Music/纸船/cover.jpg"
        )
        let firstResult = await TVMetadataEnricher.enrich(song: firstSong, sidecars: sidecars, using: pool)
        XCTAssertEqual(firstResult.status, .enriched)
        XCTAssertTrue(firstResult.inspectionComplete)
        XCTAssertEqual(firstResult.song.title, "夜航")
        XCTAssertEqual(firstResult.song.artistName, "李示浩")
        XCTAssertEqual(firstResult.song.albumTitle, "纸船")
        XCTAssertEqual(StoredArtworkOrigin.resolve(firstResult.song.coverArtFileName), .embedded)
        XCTAssertEqual(MetadataAssetStore.shared.readCoverData(named: firstResult.song.coverArtFileName ?? ""), embeddedCover)

        let secondSong = Song(
            id: "baidu-song-2-\(UUID().uuidString)",
            title: "02.mp3",
            fileFormat: .mp3,
            filePath: "/Music/纸船/02.mp3",
            sourceID: source.id,
            fileSize: Int64(bareMP3.count),
            coverArtFileName: "/Music/纸船/cover.jpg"
        )
        let secondResult = await TVMetadataEnricher.enrich(
            song: secondSong,
            sidecars: SidecarDirectoryIndex<TVDirEntry>([]),
            using: pool
        )
        await pool.closeAll()

        XCTAssertEqual(secondResult.status, .enriched)
        XCTAssertTrue(secondResult.inspectionComplete)
        XCTAssertEqual(StoredArtworkOrigin.resolve(secondResult.song.coverArtFileName), .sidecar)
        XCTAssertEqual(MetadataAssetStore.shared.readCoverData(named: secondResult.song.coverArtFileName ?? ""), folderCover)
    }

    func testBaiduPanSourceAssetReaderDownloadsSidecarCoverAcrossCDNRedirect() async throws {
        let folderCover = try makeJPEG(color: .systemGreen, side: 48)
        let fixtureID = UUID().uuidString
        TVBaiduArtworkFixtureProtocol.register(
            id: fixtureID,
            objects: ["/Albums/Summer/cover.jpg": folderCover],
            redirectFirstHop: true
        )
        defer { TVBaiduArtworkFixtureProtocol.unregister(id: fixtureID) }

        let registry = StreamResolverRegistry(endpointProbe: { _ in })
        await registry.register(TVBaiduArtworkFixtureResolver(fixtureID: fixtureID), for: [.baiduPan])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TVBaiduArtworkFixtureProtocol.self]
        let session = URLSession(configuration: configuration, delegate: TVInsecureTLSDelegate(), delegateQueue: nil)
        let reader = TVSourceAssetReader(registry: registry, session: session)
        let source = MusicSource(id: "baidu-cover-\(UUID().uuidString)", name: "百度网盘", type: .baiduPan)

        let loaded = await reader.artworkData(
            reference: "/Albums/Summer/cover.jpg",
            source: source,
            credential: .init(token: "fixture-token"),
            maximumBytes: 1024 * 1024
        )
        XCTAssertEqual(loaded, folderCover)

        let foreign = await reader.artworkData(
            reference: "https://foreign.invalid/cover.jpg",
            source: source,
            credential: .init(token: "fixture-token"),
            maximumBytes: 1024 * 1024
        )
        XCTAssertNil(foreign)
    }

    func testAlbumCoverFallbackRecoversWhenSidecarCoverPathIsUnreadable() async throws {
        let sourceID = "baidu-\(UUID().uuidString)"
        let sidecarRef = "/Music/BrokenAlbum/cover.jpg"
        let selectedRef = "selected-" + String(repeating: "a", count: 64) + ".jpg"

        XCTAssertFalse(
            TVAlbumCoverFallbackPolicy.prefersCachedAlbumCoverBeforeSongSource(
                presentationRole: .staticFirstFrame,
                coverKey: "album-1",
                sourceID: sourceID,
                coverRef: sidecarRef
            ),
            "Sidecar cover reference must be attempted from the source first"
        )
        XCTAssertFalse(
            TVAlbumCoverFallbackPolicy.prefersCachedAlbumCoverBeforeSongSource(
                presentationRole: .staticFirstFrame,
                coverKey: "album-1",
                sourceID: sourceID,
                coverRef: selectedRef
            ),
            "User-selected or overwrite-scraped cover must not be shadowed by an older cached album cover"
        )
        XCTAssertTrue(
            TVAlbumCoverFallbackPolicy.prefersCachedAlbumCoverBeforeSongSource(
                presentationRole: .staticFirstFrame,
                coverKey: "album-1",
                sourceID: sourceID,
                coverRef: nil
            )
        )

        let assets = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("assets", isDirectory: true))
        let loader = TVArtworkLoader(assets: assets)
        let fallbackCover = try makeJPEG(color: .systemOrange, side: 64)
        let albumID = "broken-sidecar-album-\(UUID().uuidString)"
        _ = await assets.storeAlbumCover(fallbackCover, forAlbumID: albumID)

        // Simulate Step 2 returning nil because /Music/BrokenAlbum/cover.jpg could not be read.
        let recovered = await TVAlbumCoverFallbackPolicy.resolveAfterSongCoverMiss(
            coverKey: albumID,
            artist: "",
            album: "",
            assets: assets,
            loader: loader
        )
        XCTAssertEqual(recovered, fallbackCover)
    }

    /// 服务器自己给的封面暂时读不出来时留着占位再试,不拿专辑缓存或在线搜到的顶上。
    func testAServerCoverIsNeverReplacedByAFallback() async throws {
        let assets = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("server-assets", isDirectory: true))
        let loader = TVArtworkLoader(assets: assets)
        let albumID = "server-album-\(UUID().uuidString)"
        let cached = try makeJPEG(color: .systemTeal, side: 64)
        _ = await assets.storeAlbumCover(cached, forAlbumID: albumID)
        func cover(_ reference: String?) async -> Data? {
            await TVAlbumCoverFallbackPolicy.resolveAfterSongCoverMiss(
                coverKey: albumID, artist: "", album: "", coverRef: reference, assets: assets, loader: loader
            )
        }
        let remote = await cover("https://music.example.invalid/cover/7")
        XCTAssertNil(remote)
        let sidecar = await cover("/Music/Harbour/cover.jpg")
        XCTAssertEqual(sidecar, cached)
    }

    /// 关着的 NAS、错的密码:先歇一分钟,再不行歇五分钟;单个文件没有不算;换了密码马上再问。
    func testAnUnreachableFileSourceRestsBeforeItIsAskedAgain() {
        var rest = TVFileSourceRest()
        let start = ContinuousClock.now
        let wrong = SourceCredential(token: "wrong"), right = SourceCredential(token: "right")
        rest.failed("nas", credential: wrong, error: SourceError.pathNotFound("/a/cover.jpg"), elapsed: .milliseconds(80), now: start)
        XCTAssertFalse(rest.isResting("nas", credential: wrong, now: start))
        rest.failed("nas", credential: wrong, error: SourceError.authenticationFailed, elapsed: .milliseconds(80), now: start)
        XCTAssertTrue(rest.isResting("nas", credential: wrong, now: start.advanced(by: .seconds(59))))
        XCTAssertFalse(rest.isResting("nas", credential: wrong, now: start.advanced(by: .seconds(61))))
        XCTAssertFalse(rest.isResting("nas", credential: right, now: start))
        XCTAssertFalse(rest.isResting("other", credential: wrong, now: start))
        rest.failed("nas", credential: wrong, error: CocoaError(.fileReadUnknown), elapsed: .seconds(20), now: start)
        XCTAssertTrue(rest.isResting("nas", credential: wrong, now: start.advanced(by: .seconds(299))))
        rest.succeeded("nas")
        XCTAssertFalse(rest.isResting("nas", credential: wrong, now: start))
    }

    func testLargeOverwriteScrapedCoverCompressesAndSavesAsSelectedAsset() async throws {
        let assets = MetadataAssetStore(storageDirectory: directory.appendingPathComponent("overwrite-assets", isDirectory: true))
        let oversizedPNG = try makeNoisyPNG(side: 620)
        XCTAssertGreaterThan(oversizedPNG.count, LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes)

        let storedRef = await assets.storeAttributedCover(oversizedPNG, songID: "song-overwrite", origin: .selected)
        let reference = try XCTUnwrap(storedRef)
        XCTAssertEqual(StoredArtworkOrigin.resolve(reference), .selected)
        let saved = try XCTUnwrap(assets.readCoverData(named: reference))
        XCTAssertLessThanOrEqual(saved.count, LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes)
        let loaded = await TVArtworkLoader(assets: assets).songCover(songID: "song-overwrite", coverRef: reference)
        XCTAssertEqual(loaded, saved)
    }

    private func makeJPEG(color: UIColor, side: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
    }

    private func makeNoisyPNG(side: Int) throws -> Data {
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            pixels[index] = UInt8(truncatingIfNeeded: state >> 32)
            pixels[index + 1] = UInt8(truncatingIfNeeded: state >> 40)
            pixels[index + 2] = UInt8(truncatingIfNeeded: state >> 48)
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: side,
            height: side,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        return try XCTUnwrap(UIImage(cgImage: cgImage).pngData())
    }

    private func makeID3v23MP3(title: String, artist: String, album: String, apicJPEG: Data?) -> Data {
        func frame(_ id: String, _ payload: Data) -> Data {
            var size = UInt32(payload.count).bigEndian
            return Data(id.utf8) + withUnsafeBytes(of: &size) { Data($0) } + Data([0, 0]) + payload
        }
        var frames = Data()
        for (id, text) in [("TIT2", title), ("TPE1", artist), ("TALB", album)] {
            frames += frame(id, Data([0x03]) + Data(text.utf8))
        }
        if let apicJPEG {
            let apicPayload = Data([0x00]) + Data("image/jpeg".utf8) + Data([0x00, 0x03, 0x00]) + apicJPEG
            frames += frame("APIC", apicPayload)
        }
        let s = frames.count
        let synchsafe = Data([
            UInt8((s >> 21) & 0x7F),
            UInt8((s >> 14) & 0x7F),
            UInt8((s >> 7) & 0x7F),
            UInt8(s & 0x7F),
        ])
        let header = Data("ID3".utf8) + Data([3, 0, 0]) + synchsafe
        // Append several valid MPEG-1 Layer III 128kbps 44.1kHz frames so audio inspection completes cleanly.
        var audioFrame = Data([0xFF, 0xFB, 0x90, 0x64])
        audioFrame.append(contentsOf: repeatElement(UInt8(0), count: 413))
        var mp3 = header + frames
        for _ in 0..<8 { mp3.append(audioFrame) }
        return mp3
    }
}

private struct TVBaiduArtworkFixtureResolver: StreamResolver {
    let fixtureID: String

    func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        try await resolve(for: song, source: source, credential: credential).url
    }

    func resolve(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> ResolvedStream {
        guard credential?.token == "fixture-token" else { throw StreamResolveError.missingCredential }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "d.pcs.baidu.com"
        components.path = "/fixture/\(fixtureID)" + song.filePath
        guard let url = components.url else { throw StreamResolveError.cannotBuildURL }
        return ResolvedStream(
            url: url,
            headers: [
                "User-Agent": BaiduPanStreamResolver.userAgent,
                "Referer": BaiduPanStreamResolver.referer,
            ]
        )
    }
}

private final class TVBaiduArtworkFixtureProtocol: URLProtocol, @unchecked Sendable {
    private struct Fixture {
        let objects: [String: Data]
        let redirectFirstHop: Bool
    }
    private static let lock = NSLock()
    private nonisolated(unsafe) static var fixtures: [String: Fixture] = [:]

    static func register(id: String, objects: [String: Data], redirectFirstHop: Bool = false) {
        lock.withLock { fixtures[id] = Fixture(objects: objects, redirectFirstHop: redirectFirstHop) }
    }

    static func unregister(id: String) {
        lock.withLock { _ = fixtures.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased(),
              let path = request.url?.path else { return false }
        return (host == "d.pcs.baidu.com" || host == "cdn.baidupcs.com") && path.hasPrefix("/fixture/")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let prefix = "/fixture/"
        let remainder = String(url.path.dropFirst(prefix.count))
        guard let slash = remainder.firstIndex(of: "/") else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let id = String(remainder[..<slash])
        let objectPath = String(remainder[slash...])
        let fixture = Self.lock.withLock { Self.fixtures[id] }
        guard let fixture else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        // Baidu PCS rejects requests whose User-Agent or Referer was stripped.
        guard request.value(forHTTPHeaderField: "User-Agent") == BaiduPanStreamResolver.userAgent,
              request.value(forHTTPHeaderField: "Referer") == BaiduPanStreamResolver.referer else {
            let forbidden = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: forbidden, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if fixture.redirectFirstHop, url.host?.lowercased() == "d.pcs.baidu.com" {
            var redirected = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            redirected.host = "cdn.baidupcs.com"
            let targetURL = redirected.url!
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            )!
            // Simulate CFNetwork dropping custom User-Agent across cross-origin redirect unless delegate restores it.
            var stripped = URLRequest(url: targetURL)
            stripped.httpMethod = request.httpMethod
            stripped.setValue("CFNetwork/3826.500", forHTTPHeaderField: "User-Agent")
            if let range = request.value(forHTTPHeaderField: "Range") {
                stripped.setValue(range, forHTTPHeaderField: "Range")
            }
            client?.urlProtocol(self, wasRedirectedTo: stripped, redirectResponse: redirect)
            return
        }
        guard let fullData = fixture.objects[objectPath] else {
            let missing = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: missing, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes=") {
            let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-")
            if parts.count == 2,
               let start = Int(parts[0]),
               let requestedEnd = Int(parts[1]),
               start >= 0, start < fullData.count {
                let end = min(requestedEnd, fullData.count - 1)
                let slice = fullData.subdata(in: start..<(max(start, end) + 1))
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": objectPath.hasSuffix(".jpg") ? "image/jpeg" : "audio/mpeg",
                        "Content-Length": "\(slice.count)",
                        "Content-Range": "bytes \(start)-\(start + slice.count - 1)/\(fullData.count)",
                    ]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: slice)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": objectPath.hasSuffix(".jpg") ? "image/jpeg" : "audio/mpeg",
                "Content-Length": "\(fullData.count)",
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fullData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
