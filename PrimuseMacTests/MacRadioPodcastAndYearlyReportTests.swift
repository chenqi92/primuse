#if os(macOS)
import AppKit
import CoreGraphics
import ImageIO
import PrimuseKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class MacRadioPodcastAndYearlyReportTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDown() async throws {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories.removeAll()
        try await super.tearDown()
    }

    // MARK: - MacRadioLogoProcessor rejection without raw fallback

    func testRadioLogoSelectionRejectsInvalidAndOversizedDataWithoutRawFallback() async throws {
        let existingLogo = makeSamplePNGData(width: 32, height: 32)

        let garbage = Data("not a valid image".utf8)
        XCTAssertNil(MacRadioLogoProcessor.process(garbage))
        let garbageOutcome = MacRadioLogoProcessor.resolveSelection(
            rawData: garbage,
            existingLogoData: existingLogo
        )
        XCTAssertEqual(garbageOutcome, .invalid(preserving: existingLogo))
        XCTAssertEqual(garbageOutcome.logoData, existingLogo)
        XCTAssertEqual(garbageOutcome.errorLocalizationKey, "radio_logo_invalid")

        let malformedSVG = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><broken".utf8)
        XCTAssertNil(MacRadioLogoProcessor.process(malformedSVG))
        let svgOutcome = MacRadioLogoProcessor.resolveSelection(
            rawData: malformedSVG,
            existingLogoData: nil
        )
        XCTAssertEqual(svgOutcome, .invalid(preserving: nil))
        XCTAssertNil(svgOutcome.logoData)
        XCTAssertEqual(svgOutcome.errorLocalizationKey, "radio_logo_invalid")

        let oversizedOutcome = MacRadioLogoProcessor.resolveSelection(
            rawData: existingLogo,
            existingLogoData: nil,
            maximumBytes: 16
        )
        XCTAssertEqual(oversizedOutcome, .invalid(preserving: nil))
        XCTAssertNil(oversizedOutcome.logoData)
        XCTAssertEqual(oversizedOutcome.errorLocalizationKey, "radio_logo_invalid")

        let directory = makeTempDirectory(prefix: "MacRadioLogo")
        let validURL = directory.appendingPathComponent("logo.png")
        try existingLogo.write(to: validURL)
        let processedData = await MacRadioLogoProcessor.loadAndProcess(from: validURL)
        let processed = try XCTUnwrap(processedData)
        XCTAssertFalse(processed.isEmpty)
        XCTAssertLessThanOrEqual(processed.count, RadioStationValidation.maximumLogoBytes)
        let accepted = MacRadioLogoProcessor.resolveSelection(
            processed: processed,
            existingLogoData: nil
        )
        XCTAssertEqual(accepted, .accepted(processed))
        XCTAssertNil(accepted.errorLocalizationKey)

        let missingURL = directory.appendingPathComponent("missing.png")
        let missingProcessed = await MacRadioLogoProcessor.loadAndProcess(from: missingURL)
        XCTAssertNil(missingProcessed)
        let missingOutcome = MacRadioLogoProcessor.resolveSelection(
            processed: missingProcessed,
            existingLogoData: existingLogo
        )
        XCTAssertEqual(missingOutcome, .invalid(preserving: existingLogo))
        XCTAssertEqual(missingOutcome.errorLocalizationKey, "radio_logo_invalid")

        let localized = Bundle.main.localizedString(
            forKey: "radio_logo_invalid",
            value: "__MISSING__",
            table: nil
        )
        XCTAssertNotEqual(localized, "__MISSING__")
        XCTAssertNotEqual(localized, "radio_logo_invalid")
    }

    // MARK: - RadioBatchImportModel debounced paste & off-main file decode

    func testRadioBatchImportModelDebouncesPasteAndLoadsManifestGroupsFromFile() async throws {
        let model = RadioBatchImportModel()
        model.pastedText = "https://stream.example.com/first.mp3"
        model.schedulePastedTextParse(model.pastedText, existing: [], debounce: .milliseconds(80))
        model.pastedText = """
        #EXTM3U
        #EXTINF:-1 group-title="Ambient",Harbour Radio
        https://stream.example.com/harbour.mp3
        """
        model.schedulePastedTextParse(model.pastedText, existing: [], debounce: .milliseconds(40))
        XCTAssertTrue(model.candidates.isEmpty, "Debounced parse must not synchronously populate on keystroke")

        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(model.candidates.count, 1)
        XCTAssertEqual(model.candidates.first?.name, "Harbour Radio")
        XCTAssertEqual(model.destination, .manifestGroups)
        XCTAssertEqual(model.manifestGroups, ["Ambient"])

        let directory = makeTempDirectory(prefix: "RadioBatchFile")
        let m3uFile = directory.appendingPathComponent("stations.m3u8")
        let fileContent = """
        #EXTM3U
        #EXTINF:-1,Paper Boats Radio
        https://stream.example.com/paper-boats.mp3
        #EXTINF:-1,Paper Boats Radio Mirror
        https://stream.example.com/paper-boats.mp3
        """
        try Data(fileContent.utf8).write(to: m3uFile)
        model.selectEntry(.file)
        await model.loadFile(at: m3uFile, existing: [])
        XCTAssertEqual(model.playableCount, 1)
        XCTAssertEqual(model.duplicateCount, 1)
        XCTAssertEqual(model.destination, .ungrouped)
    }

    // MARK: - Radio case-insensitive folder matching & off-main OPML parsing

    func testMacRadioStationsCaseInsensitiveFolderMatchAndOffMainOPMLRead() async throws {
        let s1 = RadioStation(name: "Harbour Radio", streamURL: "https://example.com/1.mp3", folderName: "Jazz")
        let s2 = RadioStation(name: "Night Ferry FM", streamURL: "https://example.com/2.mp3", folderName: "jazz")
        let s3 = RadioStation(name: "Quiet Pier", streamURL: "https://example.com/3.mp3", folderName: "Ambient")

        let matched = MacRadioStationsView.stationsInFolder(named: "JAZZ", within: [s1, s2, s3])
        XCTAssertEqual(matched.map(\.name), ["Harbour Radio", "Night Ferry FM"])

        let directory = makeTempDirectory(prefix: "PodcastOPMLOffMain")
        let validOPML = directory.appendingPathComponent("subs.opml")
        let opmlXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <body>
            <outline text="Tech Talk" title="Tech Talk" type="rss" xmlUrl="https://feeds.example.com/tech.xml" />
          </body>
        </opml>
        """
        try Data(opmlXML.utf8).write(to: validOPML)
        let entries = try await Task.detached {
            try PodcastOPMLFile.readEntries(at: validOPML)
        }.value
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.feedURL.absoluteString, "https://feeds.example.com/tech.xml")

        let invalidOPML = directory.appendingPathComponent("corrupt.opml")
        try Data("<<<not-xml".utf8).write(to: invalidOPML)
        let invalidMessage = await PodcastOPMLFile.importFile(at: invalidOPML)
        XCTAssertEqual(invalidMessage, String(localized: "podcast_opml_invalid"))
    }

    // MARK: - YearlyPersonalityShareCard dark pixels under light appearance

    func testYearlyPersonalityShareCardRendersDarkBackgroundUnderLightModeAppearance() throws {
        let personality = MusicPersonality(
            exploration: .explorer,
            diversity: .omnivore,
            recency: .new,
            dayCycle: .moon
        )
        var renderedImage: NSImage?
        let aqua = try XCTUnwrap(NSAppearance(named: .aqua))
        aqua.performAsCurrentDrawingAppearance {
            let card = YearlyPersonalityShareCard(title: "2026", personality: personality)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 1
            renderedImage = renderer.nsImage
        }

        let image = try XCTUnwrap(renderedImage)
        let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        let topCorner = try XCTUnwrap(bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        let bottomCorner = try XCTUnwrap(
            bitmap.colorAt(x: 4, y: max(0, bitmap.pixelsHigh - 5))?.usingColorSpace(.sRGB)
        )

        XCTAssertLessThan(topCorner.redComponent, 0.30)
        XCTAssertLessThan(topCorner.greenComponent, 0.25)
        XCTAssertLessThan(topCorner.blueComponent, 0.35)
        XCTAssertLessThan(bottomCorner.redComponent, 0.30)
        XCTAssertLessThan(bottomCorner.greenComponent, 0.25)
        XCTAssertLessThan(bottomCorner.blueComponent, 0.30)
    }

    // MARK: - Podcast detail views always expose Back button in error/missing/deleted states

    func testPodcastDetailViewsExposeInlineBackButtonInLoadingMissingAndDeletedStates() async throws {
        let directory = makeTempDirectory(prefix: "MacPodcastBack")
        let player = makeIsolatedPlayer(directory: directory)

        var showBackCount = 0
        try await assertHostsPodcastBackButton(
            PodcastShowDetailView(
                source: .show("missing-show-\(UUID().uuidString)"),
                onMacInlineBack: { showBackCount += 1 }
            ),
            player: player,
            context: "PodcastShowDetailView",
            verifyPop: { XCTAssertEqual(showBackCount, 1) }
        )

        var episodeBackCount = 0
        try await assertHostsPodcastBackButton(
            PodcastEpisodeDetailView(
                episodeID: "missing-episode-\(UUID().uuidString)",
                onMacInlineBack: { episodeBackCount += 1 }
            ),
            player: player,
            context: "PodcastEpisodeDetailView",
            verifyPop: { XCTAssertEqual(episodeBackCount, 1) }
        )

        try await assertHostsPodcastBackButton(
            PodcastSmartPlaylistDetailView(playlistID: "deleted-smart-playlist-\(UUID().uuidString)"),
            player: player,
            context: "PodcastSmartPlaylistDetailView"
        )
    }

    // MARK: - Helpers

    private func assertHostsPodcastBackButton<V: View>(
        _ view: V,
        player: AudioPlayerService,
        context: String,
        verifyPop: (() -> Void)? = nil
    ) async throws {
        let routeSwitch = MacRouteSwitch()
        let host = NSHostingView(
            rootView: view
                .environment(player)
                .environment(\.macDetailBackRouter, routeSwitch)
                .frame(width: 640, height: 480)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.orderOut(nil)
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        try await waitUntil { routeSwitch.canPopDetail }
        XCTAssertTrue(
            routeSwitch.canPopDetail,
            "\(context) must expose inline back navigation even without loaded content"
        )
        if let verifyPop {
            XCTAssertTrue(routeSwitch.popDetailIfPossible())
            verifyPop()
        }
    }

    private func makeTempDirectory(prefix: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    private func makeIsolatedPlayer(directory: URL) -> AudioPlayerService {
        let suite = "MacRadioPodcastAndYearlyReportTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
    }

    private func makeSamplePNGData(width: Int, height: Int) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        )!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for expected state")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
