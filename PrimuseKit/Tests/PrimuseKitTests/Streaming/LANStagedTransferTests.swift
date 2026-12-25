import Foundation
import Testing
@testable import PrimuseKit

@Suite("LAN staged transfer")
struct LANStagedTransferTests {
    private let key = Data(repeating: 7, count: 32)

    @Test("Pairing links without a version stay on the single-payload protocol")
    func legacyLinkDefaultsToVersionOne() throws {
        let url = try #require(URL(string: "primuse://pair?host=192.168.1.5&port=5000&k=BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc&code=123456"))
        let link = try #require(LANPairLink(url: url))
        #expect(link.protocolVersion == 1)
        #expect(!link.supportsStagedTransfer)
        #expect(!link.qrContent.contains("v="))
    }

    @Test("Staged pairing links round-trip their version through the QR content")
    func stagedLinkRoundTrips() throws {
        let link = LANPairLink(host: "192.168.1.5", port: 5000, key: key, pairCode: "123456",
                               protocolVersion: LANPairLink.stagedProtocolVersion)
        let url = try #require(URL(string: link.qrContent))
        let parsed = try #require(LANPairLink(url: url))
        #expect(parsed == link)
        #expect(parsed.supportsStagedTransfer)
        #expect(parsed.url(for: .library)?.absoluteString == "http://192.168.1.5:5000/v2/library")
        #expect(parsed.configURL?.absoluteString == "http://192.168.1.5:5000/config")
    }

    @Test("Current Apple TV QR codes declare authenticated transfer on top of standalone settings, sources-only, staged, and settings")
    func currentLinkSupportsSourcesOnlyTransfer() throws {
        let link = LANPairLink(host: "192.168.1.5", port: 5000, key: key, pairCode: "123456",
                               protocolVersion: LANPairLink.currentProtocolVersion)
        let url = try #require(URL(string: link.qrContent))
        let parsed = try #require(LANPairLink(url: url))
        #expect(parsed.protocolVersion == 6)
        #expect(link.qrContent.contains("v=6"))
        #expect(parsed.supportsStagedTransfer)
        #expect(parsed.supportsSettingsTransfer)
        #expect(parsed.supportsSourcesOnlyTransfer)
        #expect(parsed.supportsStandaloneSettingsTransfer)
        #expect(parsed.supportsAuthenticatedTransfer)
    }

    @Test("Finish bodies from older iPhones, and unreadable ones, finish without scanning")
    func finishRequestDefaults() throws {
        #expect(LANFinishRequest.decode(Data("{}".utf8)) == LANFinishRequest())
        #expect(LANFinishRequest.decode(Data()) == LANFinishRequest())
        #expect(LANFinishRequest.decode(Data("not json".utf8)).scanSources == false)

        let request = LANFinishRequest(scanSources: true, skippedLibrarySongCount: 400_000)
        let decoded = LANFinishRequest.decode(try request.jsonData())
        #expect(decoded == request)
        #expect(decoded.scanSources)
        #expect(decoded.skippedLibrarySongCount == 400_000)
    }

    @Test("Stages resolve from their paths and send in declaration order")
    func stagePathsAndOrder() {
        for stage in LANTransferStage.allCases {
            #expect(LANTransferStage(path: stage.path) == stage)
        }
        #expect(LANTransferStage(path: "/config") == nil)
        #expect(LANTransferStage.sources < .library)
        #expect(LANTransferStage.library < .artwork)
        #expect(LANTransferStage.artwork < .finish)
    }

    @Test("Batch position headers accept only in-range positions")
    func batchPositionHeader() {
        let position = LANArtworkBatchPosition(header: "3/6")
        #expect(position?.index == 3)
        #expect(position?.count == 6)
        #expect(position?.headerValue == "3/6")
        #expect(LANArtworkBatchPosition(header: nil) == nil)
        #expect(LANArtworkBatchPosition(header: "0/6") == nil)
        #expect(LANArtworkBatchPosition(header: "7/6") == nil)
        #expect(LANArtworkBatchPosition(header: "3") == nil)
        #expect(LANArtworkBatchPosition(header: "a/b") == nil)
    }

    @Test("Stage payload completeness follows what each stage must carry")
    func stagePayloadCompleteness() {
        let bytes = Data([0x01])
        #expect(LANSyncPayload(sourcesGz: bytes, credentials: CredentialBundle()).isCompleteSourcesStage)
        #expect(!LANSyncPayload(sourcesGz: bytes).isCompleteSourcesStage)
        #expect(!LANSyncPayload(credentials: CredentialBundle()).isCompleteSourcesStage)
        #expect(LANSyncPayload(libraryGz: bytes, sourcesGz: bytes).isCompleteLibraryStage)
        #expect(!LANSyncPayload(libraryGz: bytes).isCompleteLibraryStage)
        #expect(!LANSyncPayload(libraryGz: Data(), sourcesGz: bytes).isCompleteLibraryStage)
    }

    @Test("Artwork batches stay under the byte limit and keep every cover with its references")
    func artworkBatchesSplitBySize() {
        let cached = [
            "a": Data(count: 400),
            "b": Data(count: 400),
            "c": Data(count: 400),
        ]
        let references = [
            "song-1.jpg": "a",
            "album/x.jpg": "a",
            "song-2.jpg": "b",
            "song-3.jpg": "c",
            "orphan.jpg": "missing",
        ]
        let batches = LANArtworkBatch.batches(
            customAssets: ["custom": Data(count: 300)],
            cachedAssets: cached,
            references: references,
            maximumRawBytes: 800
        )
        #expect(batches.count == 2)
        #expect(batches.allSatisfy { $0.rawByteCount <= 800 })
        #expect(batches[0].customAssets.keys.sorted() == ["custom"])
        #expect(batches[0].cachedAssets.keys.sorted() == ["a"])
        #expect(batches[0].references == ["song-1.jpg": "a", "album/x.jpg": "a"])
        #expect(batches[1].cachedAssets.keys.sorted() == ["b", "c"])
        let allReferences = batches.reduce(into: [String: String]()) { $0.merge($1.references) { a, _ in a } }
        #expect(allReferences["orphan.jpg"] == nil)
        #expect(allReferences.count == 4)
    }

    @Test("A cover larger than the limit travels alone, and unreferenced covers are dropped")
    func artworkBatchesHandleOversizeAndUnreferenced() {
        let batches = LANArtworkBatch.batches(
            customAssets: [:],
            cachedAssets: ["big": Data(count: 2_000), "small": Data(count: 10), "unused": Data(count: 10)],
            references: ["x.jpg": "big", "y.jpg": "small"],
            maximumRawBytes: 1_000
        )
        #expect(batches.count == 2)
        #expect(batches[0].cachedAssets.keys.sorted() == ["big"])
        #expect(batches[1].cachedAssets.keys.sorted() == ["small"])
        #expect(LANArtworkBatch.batches(customAssets: [:], cachedAssets: [:], references: [:],
                                        maximumRawBytes: 1_000).isEmpty)
    }

    @Test("Artwork batches survive the JSON round trip")
    func artworkBatchRoundTrip() throws {
        let batch = LANArtworkBatch(customAssets: ["c": Data([1, 2])], cachedAssets: ["a": Data([3])],
                                    references: ["song.jpg": "a"])
        let decoded = try #require(LANArtworkBatch.decode(try batch.jsonData()))
        #expect(decoded == batch)
    }

    @Test("Late progress for the current or an earlier request cannot overwrite the status")
    func receiveStatusIgnoresLateProgress() {
        let saving = LANReceiveStatus(phase: .saving, stage: .library, requestSerial: 4)
        #expect(saving.supersedes(progressSerial: 4))
        #expect(saving.supersedes(progressSerial: 3))
        #expect(!saving.supersedes(progressSerial: 5))

        let failed = LANReceiveStatus(phase: .failed, stage: .library, requestSerial: 4)
        #expect(failed.supersedes(progressSerial: 4))
        #expect(!failed.supersedes(progressSerial: 5))

        let receiving = LANReceiveStatus(phase: .receiving, stage: .artwork, batchIndex: 2, batchCount: 4,
                                         requestSerial: 6)
        #expect(!receiving.supersedes(progressSerial: 6))
        #expect(receiving.supersedes(progressSerial: 5))
    }

    @Test("Received fraction combines artwork batches")
    func receivedFraction() {
        #expect(LANReceiveStatus.receivedFraction(receivedBytes: 50, totalBytes: 100,
                                                  batchIndex: nil, batchCount: nil) == 0.5)
        #expect(LANReceiveStatus.receivedFraction(receivedBytes: 50, totalBytes: 100,
                                                  batchIndex: 3, batchCount: 4) == 0.625)
        #expect(LANReceiveStatus.receivedFraction(receivedBytes: 0, totalBytes: 0,
                                                  batchIndex: nil, batchCount: nil) == nil)
        #expect(LANReceiveStatus.receivedFraction(receivedBytes: 200, totalBytes: 100,
                                                  batchIndex: nil, batchCount: nil) == 1)
    }

    @Test("Selective transfer options adapt to TV protocol version and skip snapshot export when unneeded")
    func selectiveTransferOptionsByProtocolVersion() throws {
        let v1 = LANPairLink(host: "192.168.1.5", port: 5000, key: key, protocolVersion: 1)
        let v2 = LANPairLink(host: "192.168.1.5", port: 5000, key: key, protocolVersion: 2)
        let v4 = LANPairLink(host: "192.168.1.5", port: 5000, key: key, protocolVersion: 4)
        let v5 = LANPairLink(host: "192.168.1.5", port: 5000, key: key, protocolVersion: 5)

        let sourcesOnly = LANTransferSelection(sources: true, library: false, artwork: false, settings: true)
        #expect(sourcesOnly.effective(for: v1) == LANTransferSelection(sources: true, library: true, artwork: true, settings: false))
        #expect(sourcesOnly.effective(for: v2) == LANTransferSelection(sources: true, library: false, artwork: false, settings: false))
        #expect(sourcesOnly.effective(for: v4) == LANTransferSelection(sources: true, library: false, artwork: false, settings: true))
        #expect(!sourcesOnly.requiresLibrarySnapshot(for: v5))
        #expect(sourcesOnly.firstStage == .sources)

        let settingsOnly = LANTransferSelection(sources: false, library: false, artwork: false, settings: true)
        #expect(!settingsOnly.hasAnySelected(for: v4))
        #expect(settingsOnly.hasAnySelected(for: v5))
        #expect(!settingsOnly.requiresLibrarySnapshot(for: v5))
        #expect(settingsOnly.effective(for: v5).firstStage == .finish)

        let artworkOnly = LANTransferSelection(sources: false, library: false, artwork: true, settings: false)
        #expect(artworkOnly.hasAnySelected(for: v2))
        #expect(artworkOnly.requiresLibrarySnapshot(for: v2))
        #expect(artworkOnly.firstStage == .artwork)

        let none = LANTransferSelection(sources: false, library: false, artwork: false, settings: false)
        #expect(!none.hasAnySelected(for: v5))

        let settingsBundle = LANSettingsBundle(values: ["k": Data([1, 2, 3])])
        let finishWithSettings = LANFinishRequest(scanSources: false, settings: settingsBundle)
        let decodedFinish = LANFinishRequest.decode(try finishWithSettings.jsonData())
        #expect(decodedFinish.settings == settingsBundle)

        let legacyLibraryJSON = Data(#"{"version":2,"libraryGz":"AQ==","sourcesGz":"AQ=="}"#.utf8)
        let decodedPayload = try #require(LANSyncPayload.decode(legacyLibraryJSON))
        #expect(decodedPayload.keepsExistingSources == nil)
    }

    @Test("LANPairLink rejects public hosts, URL injection, and out-of-range ports while accepting private LAN, loopback, IPv6 ULA/link-local, and single-label .local")
    func pairLinkHostAndPortValidation() throws {
        let k = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc"
        let rejected = [
            "primuse://pair?host=attacker.example&port=80&k=\(k)&code=123456",
            "primuse://pair?host=8.8.8.8&port=54321&k=\(k)&code=123456",
            "primuse://pair?host=172.32.0.1&port=54321&k=\(k)&code=123456",
            "primuse://pair?host=192.168.1.1.attacker.com&port=54321&k=\(k)&code=123456",
            "primuse://pair?host=attacker.example%2Fsteal%3Fx%3D&port=80&k=\(k)&code=123456",
            "primuse://pair?host=evil.sub.local&port=54321&k=\(k)&code=123456",
            "primuse://pair?host=2001:4860:4860::8888&port=54321&k=\(k)&code=123456",
            "primuse://pair?host=::ffff:8.8.8.8&port=54321&k=\(k)&code=123456",
            "primuse://pair?host=192.168.1.5&port=65536&k=\(k)&code=123456",
            "primuse://pair?host=192.168.1.5&port=0&k=\(k)&code=123456",
        ]
        for raw in rejected {
            let url = try #require(URL(string: raw))
            #expect(LANPairLink(url: url) == nil, "Must reject \(raw)")
        }

        // Direct struct construction with a public or injected host also fails closed when building URLs.
        let directPublic = LANPairLink(host: "attacker.example/exfil?q=", port: 80, key: key)
        #expect(directPublic.configURL == nil)
        #expect(directPublic.url(for: .sources) == nil)
        let directBadPort = LANPairLink(host: "192.168.1.5", port: 70_000, key: key)
        #expect(directBadPort.configURL == nil)

        let allowed: [(host: String, expectedHostInURL: String)] = [
            ("10.0.0.2", "10.0.0.2"),
            ("172.16.4.8", "172.16.4.8"),
            ("192.168.1.50", "192.168.1.50"),
            ("127.0.0.1", "127.0.0.1"),
            ("169.254.1.2", "169.254.1.2"),
            ("localhost", "localhost"),
            ("Apple-TV.local", "Apple-TV.local"),
            ("fe80::1", "[fe80::1]"),
            ("fd12:3456::1", "[fd12:3456::1]"),
            ("::1", "[::1]"),
        ]
        for entry in allowed {
            var c = URLComponents()
            c.scheme = "primuse"
            c.host = "pair"
            c.queryItems = [
                URLQueryItem(name: "host", value: entry.host),
                URLQueryItem(name: "port", value: "54321"),
                URLQueryItem(name: "k", value: k),
                URLQueryItem(name: "code", value: "123456"),
            ]
            let builtURL = try #require(c.url)
            let parsed = try #require(LANPairLink(url: builtURL), "Must accept \(entry.host)")
            let url = try #require(parsed.url(for: .sources))
            #expect(url.absoluteString == "http://\(entry.expectedHostInURL):54321/v2/sources")
        }
    }

    @Test("AAD binds encrypted payloads to path, batch header, and sequence; finish validation rejects other stage payloads")
    func authenticatedCiphertextAndFinishValidation() throws {
        let aadSources = LANSyncRequestAuthentication.associatedData(path: "/v2/sources", batchHeader: nil, sequence: "1")
        let aadFinish = LANSyncRequestAuthentication.associatedData(path: "/v2/finish", batchHeader: nil, sequence: "1")
        let plaintext = Data(#"{"sourcesGz":"AQ=="}"#.utf8)
        let box = try #require(LANSyncCrypto.seal(plaintext, key: key, authenticating: aadSources))

        #expect(LANSyncCrypto.open(box, key: key, authenticating: aadSources) == plaintext)
        #expect(LANSyncCrypto.open(box, key: key, authenticating: aadFinish) == nil)
        #expect(LANSyncCrypto.open(box, key: key) == nil)
        #expect(LANSyncRequestAuthentication.nonce(fromCombinedBox: box)?.count == 12)

        #expect(LANFinishRequest.decodeForTransfer(Data()) == LANFinishRequest())
        #expect(LANFinishRequest.decodeForTransfer(Data("{}".utf8)) == LANFinishRequest())
        #expect(LANFinishRequest.decodeForTransfer(plaintext) == nil)
        #expect(LANFinishRequest.decodeForTransfer(Data(#"{"customAssets":{}}"#.utf8)) == nil)
    }
}
