import AppKit
import CoreGraphics
import ImageIO
import os
import PrimuseKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class MacRadioPodcastAndShareTests: XCTestCase {
    private var temporaryDirectories: [URL] = []

    override func tearDown() async throws {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories.removeAll()
        try await super.tearDown()
    }

    // MARK: - SRC-P1-8: MacRadioLogoProcessor rejection without raw fallback

    func testRadioLogoSelectionRejectsInvalidAndOversizedDataWithoutRawFallback() async throws {
        let existingLogo = makeSamplePNGData(width: 32, height: 32)

        // Non-image garbage must never fall back to raw bytes.
        let garbage = Data("not a valid image".utf8)
        XCTAssertNil(MacRadioLogoProcessor.process(garbage))
        let garbageOutcome = MacRadioLogoProcessor.resolveSelection(
            rawData: garbage,
            existingLogoData: existingLogo
        )
        XCTAssertEqual(garbageOutcome, .invalid(preserving: existingLogo))
        XCTAssertEqual(garbageOutcome.logoData, existingLogo)
        XCTAssertEqual(garbageOutcome.errorLocalizationKey, "radio_logo_invalid")

        // Unrenderable / malformed SVG must be rejected instead of writing raw XML bytes.
        let malformedSVG = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><broken".utf8)
        XCTAssertNil(MacRadioLogoProcessor.process(malformedSVG))
        let svgOutcome = MacRadioLogoProcessor.resolveSelection(
            rawData: malformedSVG,
            existingLogoData: nil
        )
        XCTAssertEqual(svgOutcome, .invalid(preserving: nil))
        XCTAssertNil(svgOutcome.logoData)
        XCTAssertEqual(svgOutcome.errorLocalizationKey, "radio_logo_invalid")

        // Valid image whose compressed output exceeds maximumBytes must be rejected without raw fallback.
        let oversizedOutcome = MacRadioLogoProcessor.resolveSelection(
            rawData: existingLogo,
            existingLogoData: nil,
            maximumBytes: 16
        )
        XCTAssertEqual(oversizedOutcome, .invalid(preserving: nil))
        XCTAssertNil(oversizedOutcome.logoData)
        XCTAssertEqual(oversizedOutcome.errorLocalizationKey, "radio_logo_invalid")

        // Valid PNG file read & processed off-main-thread succeeds within store limits.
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

        // Missing file URL returns nil and surfaces radio_logo_invalid while preserving prior logo.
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

    // MARK: - SRC-P1-9: AudioCacheSync LAN address selection, path auto-heal & AWDL teardown

    func testAudioCacheSyncPreferredLocalAddressRequiresRunningAndPrefersRFC1918OverLinkLocal() {
        let upAndRunning = UInt32(IFF_UP | IFF_RUNNING)
        let upOnly = UInt32(IFF_UP)
        let loopback = UInt32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK)

        // Link-local listed before Wi-Fi RFC1918, plus non-running RFC1918 and non-en interfaces.
        let candidates: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "lo0", address: "127.0.0.1", flags: loopback),
            .init(name: "utun0", address: "10.8.0.2", flags: upAndRunning),
            .init(name: "en0", address: "192.168.1.99", flags: upOnly),
            .init(name: "en2", address: "169.254.42.10", flags: upAndRunning),
            .init(name: "en1", address: "8.8.8.8", flags: upAndRunning),
            .init(name: "en3", address: "172.20.10.4", flags: upAndRunning),
        ]
        XCTAssertEqual(
            AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: candidates),
            "172.20.10.4"
        )

        // 10/8 and 192.168/16 also outrank link-local.
        let tenVsLinkLocal: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "en0", address: "169.254.1.2", flags: upAndRunning),
            .init(name: "en1", address: "10.0.1.5", flags: upAndRunning),
        ]
        XCTAssertEqual(
            AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: tenVsLinkLocal),
            "10.0.1.5"
        )

        // Falls back to running en* link-local only when no RFC1918 address exists.
        let linkLocalOnly: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "en0", address: "192.168.0.2", flags: upOnly),
            .init(name: "en4", address: "169.254.9.8", flags: upAndRunning),
        ]
        XCTAssertEqual(
            AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: linkLocalOnly),
            "169.254.9.8"
        )

        // Returns nil when no running en* local IPv4 exists.
        let noneRunning: [AudioCacheSyncInterfaceCandidate] = [
            .init(name: "en0", address: "192.168.1.2", flags: upOnly),
            .init(name: "en1", address: "172.32.0.1", flags: upAndRunning),
            .init(name: "en2", address: "192.169.0.1", flags: upAndRunning),
        ]
        XCTAssertNil(AudioCacheSyncNetworkPolicy.preferredLocalAddress(from: noneRunning))
    }

    func testAudioCacheSyncAutoHealsAfterOfflineStartAndRefreshesCodeOnPathChange() async throws {
        let currentAddress = OSAllocatedUnfairLock<String?>(initialState: nil)
        let service = AudioCacheSyncService(
            advertisesBonjour: false,
            localAddressProvider: { currentAddress.withLock { $0 } }
        )
        defer { service.shutdownForTesting() }

        service.setApplicationActive(true)
        try await waitUntil { service.receiverState == .failed && service.listener == nil }
        XCTAssertEqual(service.receiverIssue, .networkUnavailable)
        XCTAssertNil(service.connectionCode)

        // Network returns: pathGeneration bump rebuilds the failed/nil listener automatically.
        currentAddress.withLock { $0 = "192.168.50.12" }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil { service.connectionCode != nil && service.receiverState == .directOnly }
        XCTAssertNil(service.receiverIssue)
        let initialInvitation = try XCTUnwrap(
            service.connectionCode.flatMap(AudioCacheSyncInvitation.parse)
        )
        XCTAssertEqual(initialInvitation.host, "192.168.50.12")

        // Network switches to a different LAN IP: connectionCode updates in place.
        currentAddress.withLock { $0 = "10.0.4.77" }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil {
            service.connectionCode.flatMap(AudioCacheSyncInvitation.parse)?.host == "10.0.4.77"
        }

        // Network drops again: receiver transitions cleanly to failed/nil listener for future auto-heal.
        currentAddress.withLock { $0 = nil }
        NetworkMonitor.shared.simulatePathGenerationBumpForTesting()
        try await waitUntil { service.receiverState == .failed && service.listener == nil }
        XCTAssertEqual(service.receiverIssue, .networkUnavailable)
        XCTAssertNil(service.connectionCode)
    }

    func testAudioCacheSyncDisablesAWDLWhenIncomingConnectionsFinishAfterSheetCloses() async throws {
        let service = AudioCacheSyncService(
            advertisesBonjour: false,
            localAddressProvider: { "192.168.88.20" }
        )
        defer { service.shutdownForTesting() }

        service.setApplicationActive(true)
        try await waitUntil { service.connectionCode != nil }
        XCTAssertFalse(service.listenerIncludesPeerToPeer)

        // Presenting the sync interface and restarting networking enables AWDL on the listener.
        service.setSyncInterfacePresented(true)
        service.retryNetworking(discover: false)
        try await waitUntil { service.connectionCode != nil && service.listenerIncludesPeerToPeer }

        // While an incoming connection is active, closing the sheet must NOT tear down the listener.
        let connectionID = service.simulateIncomingConnectionStartForTesting()
        service.setSyncInterfacePresented(false)
        XCTAssertTrue(service.listenerIncludesPeerToPeer)
        XCTAssertFalse(service.shouldRestartListenerWithoutPeerToPeer)

        // Once active incoming connections reach 0, listener restarts with includePeerToPeer = false.
        service.finishIncomingConnection(connectionID)
        XCTAssertEqual(service.activeIncomingConnectionCount, 0)
        XCTAssertFalse(service.listenerIncludesPeerToPeer)
        try await waitUntil { service.connectionCode != nil && service.receiverState == .directOnly }
        XCTAssertFalse(service.listenerIncludesPeerToPeer)
    }

    // MARK: - SRC-P1-10: MacShareSheet delegate dismissal & YearlyPersonalityShareCard dark pixels

    func testMacShareSheetDismissesOnlyOnDelegateCallbackAndPositionsNearMouseOrCenter() throws {
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        defer { parentWindow.orderOut(nil); parentWindow.close() }

        let sheetWindow = StubShareSheetWindow(parentWindow: parentWindow)
        defer { sheetWindow.orderOut(nil); sheetWindow.close() }

        let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 52))
        sheetWindow.contentView?.addSubview(anchorView)

        let spy = SpySharingServicePicker()
        var scheduledBlocks: [@MainActor () -> Void] = []
        var dismissCount = 0

        let mouseInsideParent = NSPoint(
            x: parentWindow.frame.minX + 310,
            y: parentWindow.frame.minY + 210
        )
        let coordinator = MacShareSheetCoordinator(
            items: ["https://example.com"],
            onDismiss: { dismissCount += 1 },
            pickerFactory: { _ in spy },
            mouseLocationProvider: { mouseInsideParent },
            schedulePresent: { block in scheduledBlocks.append(block) }
        )

        // Scheduling presentation must never synchronously dismiss on the same frame.
        coordinator.presentIfNeeded(from: anchorView)
        XCTAssertEqual(scheduledBlocks.count, 1)
        XCTAssertEqual(spy.showCount, 0)
        XCTAssertEqual(dismissCount, 0)
        XCTAssertFalse(coordinator.didDismiss)

        // Showing the picker must keep the sheet alive until the delegate fires.
        scheduledBlocks.removeFirst()()
        let parentContentView = try XCTUnwrap(parentWindow.contentView)
        let expectedLocalPoint = parentContentView.convert(
            parentWindow.convertPoint(fromScreen: mouseInsideParent),
            from: nil
        )
        XCTAssertEqual(spy.showCount, 1)
        XCTAssertTrue(spy.delegate === coordinator)
        XCTAssertTrue(spy.shownView === parentContentView)
        XCTAssertNotEqual(spy.shownRect, .zero)
        XCTAssertEqual(spy.shownRect.midX, expectedLocalPoint.x, accuracy: 2)
        XCTAssertEqual(spy.shownRect.midY, expectedLocalPoint.y, accuracy: 2)
        XCTAssertEqual(dismissCount, 0)
        XCTAssertFalse(coordinator.didDismiss)

        // Service delegate reports the real parent window so AirDrop/Messages attach safely.
        let dummyService = NSSharingService(
            title: "Test",
            image: NSImage(size: NSSize(width: 16, height: 16)),
            alternateImage: nil,
            handler: {}
        )
        let realPicker = NSSharingServicePicker(items: ["https://example.com"])
        let serviceDelegate = coordinator.sharingServicePicker(realPicker, delegateFor: dummyService)
        XCTAssertTrue(serviceDelegate === coordinator)
        var scope: NSSharingService.SharingContentScope = .item
        XCTAssertTrue(
            coordinator.sharingService(
                dummyService,
                sourceWindowForShareItems: ["https://example.com"],
                sharingContentScope: &scope
            ) === parentWindow
        )

        // Delegate callback on cancel (service == nil) dismisses cleanly once.
        coordinator.sharingServicePicker(realPicker, didChoose: nil)
        XCTAssertEqual(dismissCount, 1)
        XCTAssertTrue(coordinator.didDismiss)
        XCTAssertNil(coordinator.activePicker)

        // Repeated delegate callback is idempotent.
        coordinator.sharingServicePicker(realPicker, didChoose: dummyService)
        XCTAssertEqual(dismissCount, 1)

        // Choosing a concrete sharing service also dismisses only after didChoose fires.
        let chosenSpy = SpySharingServicePicker()
        var chosenScheduled: [@MainActor () -> Void] = []
        var chosenDismissCount = 0
        let chosenCoordinator = MacShareSheetCoordinator(
            items: ["https://example.com"],
            onDismiss: { chosenDismissCount += 1 },
            pickerFactory: { _ in chosenSpy },
            mouseLocationProvider: { mouseInsideParent },
            schedulePresent: { chosenScheduled.append($0) }
        )
        chosenCoordinator.presentIfNeeded(from: anchorView)
        chosenScheduled.removeFirst()()
        XCTAssertEqual(chosenDismissCount, 0)
        chosenCoordinator.sharingServicePicker(realPicker, didChoose: dummyService)
        XCTAssertEqual(chosenDismissCount, 1)

        // External teardown before delegate callback closes the active picker without firing onDismiss.
        let cancelledSpy = SpySharingServicePicker()
        var cancelledScheduled: [@MainActor () -> Void] = []
        var cancelledDismissCount = 0
        let cancelledCoordinator = MacShareSheetCoordinator(
            items: ["https://example.com"],
            onDismiss: { cancelledDismissCount += 1 },
            pickerFactory: { _ in cancelledSpy },
            mouseLocationProvider: { mouseInsideParent },
            schedulePresent: { cancelledScheduled.append($0) }
        )
        cancelledCoordinator.presentIfNeeded(from: anchorView)
        cancelledScheduled.removeFirst()()
        cancelledCoordinator.cancelIfNeeded()
        XCTAssertEqual(cancelledSpy.closeCount, 1)
        XCTAssertTrue(cancelledCoordinator.didDismiss)
        XCTAssertEqual(cancelledDismissCount, 0)

        // When mouse is outside the window, anchor falls back to window center instead of .zero.
        let outsideMouse = NSPoint(x: 9_999, y: 9_999)
        let centeredAnchor = MacShareSheetCoordinator.resolveAnchor(
            for: anchorView,
            mouseScreenLocation: outsideMouse
        )
        let parentBounds = parentContentView.bounds
        XCTAssertNotEqual(centeredAnchor.rect, .zero)
        XCTAssertEqual(centeredAnchor.rect.midX, parentBounds.midX, accuracy: 1)
        XCTAssertEqual(centeredAnchor.rect.midY, parentBounds.midY, accuracy: 1)
    }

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

        // Dark constants: top (40,22,58)/255 and bottom (46,20,30)/255 — never pale light-mode tones (>0.85).
        XCTAssertLessThan(topCorner.redComponent, 0.30)
        XCTAssertLessThan(topCorner.greenComponent, 0.25)
        XCTAssertLessThan(topCorner.blueComponent, 0.35)
        XCTAssertLessThan(bottomCorner.redComponent, 0.30)
        XCTAssertLessThan(bottomCorner.greenComponent, 0.25)
        XCTAssertLessThan(bottomCorner.blueComponent, 0.30)
    }

    // MARK: - SRC-P1-11: Podcast detail views always render Back button in error/empty/loading states

    func testPodcastDetailViewsExposeInlineBackButtonInLoadingMissingAndDeletedStates() async throws {
        let directory = makeTempDirectory(prefix: "MacPodcastBack")
        let player = makeIsolatedPlayer(directory: directory)

        // 1. PodcastShowDetailView in missing/loading state
        try await assertHostsPodcastBackButton(
            PodcastShowDetailView(source: .show("missing-show-\(UUID().uuidString)")),
            player: player,
            context: "PodcastShowDetailView"
        )

        // 2. PodcastEpisodeDetailView in missing/unloaded episode state
        try await assertHostsPodcastBackButton(
            PodcastEpisodeDetailView(episodeID: "missing-episode-\(UUID().uuidString)"),
            player: player,
            context: "PodcastEpisodeDetailView"
        )

        // 3. PodcastSmartPlaylistDetailView in deleted smart-playlist state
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
        context: String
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
            "\(context) must render PodcastInlineBackButton even without loaded content"
        )
    }

    private func makeTempDirectory(prefix: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    private func makeIsolatedPlayer(directory: URL) -> AudioPlayerService {
        let suite = "MacRadioPodcastAndShareTests-\(UUID().uuidString)"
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

private final class SpySharingServicePicker: MacSharingServicePickerControlling {
    weak var delegate: (any NSSharingServicePickerDelegate)?
    private(set) var showCount = 0
    private(set) var closeCount = 0
    private(set) var shownRect: NSRect = .zero
    private(set) weak var shownView: NSView?
    private(set) var shownPreferredEdge: NSRectEdge = .minY

    func show(relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge) {
        showCount += 1
        shownRect = rect
        shownView = view
        shownPreferredEdge = preferredEdge
    }

    func close() {
        closeCount += 1
    }
}

private final class StubShareSheetWindow: NSWindow {
    private weak var stubParent: NSWindow?

    init(parentWindow: NSWindow) {
        self.stubParent = parentWindow
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 52),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
    }

    override var sheetParent: NSWindow? { stubParent }
}
