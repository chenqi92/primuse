#if os(macOS)
import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacListeningStatsChartsTests: XCTestCase {
    private var windowsToClose: [NSWindow] = []
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for window in windowsToClose {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        windowsToClose.removeAll()
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    // MARK: - MergedListeningStatsModel readFailed retry & ranking row opacity

    func testListeningStatsReadinessOpacityGuardAndReadFailedRetryReset() {
        // Unready library must never gray out ranking rows (ARCHITECTURE.md §4.1).
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: false, isPlayable: nil), 1.0)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: false, isPlayable: false), 1.0)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: true, isPlayable: true), 1.0)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: true, isPlayable: false), 0.5)
        XCTAssertEqual(ListeningStatsChartsView.rankingRowOpacity(isLibraryReady: true, isPlayable: nil), 0.5)

        let model = MergedListeningStatsModel()
        XCTAssertFalse(model.readFailed)
        model.setReadFailedForTesting(true)
        XCTAssertTrue(model.readFailed)
        model.prepareRetry()
        XCTAssertFalse(model.readFailed)
    }

    func testListeningStatsChartsViewHostsReadFailedStateAndFormatsRangeSubtitle() throws {
        let directory = try makeTempDirectory("listening-stats-charts")
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let library = MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library"),
            startsPreparing: false,
            catalogMirroring: .disabled
        )
        librariesToCleanUp.append(library)
        let model = MergedListeningStatsModel()
        model.setReadFailedForTesting(true)

        var selectedRange: PlayHistoryStore.Range = .month
        let view = ListeningStatsChartsView(
            range: Binding(get: { selectedRange }, set: { selectedRange = $0 }),
            model: model
        )

        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let startDate = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 12)))
        let endDate = startDate.addingTimeInterval(86_400)
        let timeline = ListeningActivityTimeline(
            events: [.init(date: startDate, seconds: 360)],
            selectedStart: startDate,
            displayYear: nil,
            now: endDate,
            calendar: calendar
        )
        let subtitle = view.statsRangeSubtitle(days: timeline.dailyStats)
        XCTAssertFalse(subtitle.isEmpty)
        XCTAssertTrue(
            subtitle.contains("\(timeline.dailyStats.count)"),
            "Range subtitle must include the day count: \(subtitle)"
        )

        let host = NSHostingView(
            rootView: view
                .environment(sourcesStore)
                .environment(library)
                .frame(width: 960, height: 640)
        )
        let window = makeTestHostWindow(width: 960, height: 640)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    // MARK: - MacSourcesModalSheet header, content, footer & close wiring

    func testMacSourcesModalSheetRendersChromeAndTriggersCloseOnEscape() async throws {
        var closeCount = 0
        let sheet = MacSourcesModalSheet(
            title: Text(verbatim: "Studio NAS"),
            subtitle: Text(verbatim: "nas.local"),
            systemImage: "externaldrive.connected.to.line.below",
            onClose: { closeCount += 1 }
        ) {
            Text(verbatim: "Sheet Body Content")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }

        let host = NSHostingView(rootView: sheet.frame(width: 560, height: 420))
        let window = makeTestHostWindow(width: 560, height: 420)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertGreaterThanOrEqual(
            host.fittingSize.height,
            MacSheetMetrics.headerMinHeight + MacSheetMetrics.footerHeight
        )
        XCTAssertEqual(closeCount, 0)

        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        let handled = window.performKeyEquivalent(with: escapeEvent)
        XCTAssertTrue(handled, "MacSourcesModalSheet header close button must handle Escape (.cancelAction)")
        XCTAssertEqual(closeCount, 1)
    }

    // MARK: - Helpers

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoriesToCleanUp.append(directory)
        return directory
    }

    private func makeTestHostWindow(width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -3000, y: -3000, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        windowsToClose.append(window)
        return window
    }
}
#endif
