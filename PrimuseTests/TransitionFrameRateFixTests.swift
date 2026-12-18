import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@Observable
@MainActor
private final class RenderHostTestDriver {
    var step = 1
    var isShowing = true
    var prefersLight = false
    var isInteractive = true
    var coversUnderlying = false
    var capsule = CGRect(x: 16, y: 740, width: 360, height: 56)
    var scheme: ColorScheme = .light
}

@Observable
@MainActor
private final class CoveredScopeTestDriver {
    var isCovered = false
}

@MainActor
final class TransitionFrameRateFixTests: XCTestCase {
    func testPlayerRenderHostSkipsRootReassignmentWhenEquatableContentAndEnvironmentMatch() async throws {
        final class Probe {
            var bodyEvaluations = 0
            var observedSchemes: [ColorScheme] = []
            var observedStates: [Int] = []
        }

        struct EquatableSurface: View, @MainActor Equatable {
            let step: Int
            let probe: Probe

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.step == rhs.step
            }

            @Environment(\.colorScheme) private var colorScheme

            var body: some View {
                let _ = { probe.bodyEvaluations += 1 }()
                Color.clear
                    .onChange(of: colorScheme, initial: true) { _, scheme in
                        probe.observedSchemes.append(scheme)
                    }
                    .onChange(of: step, initial: true) { _, value in
                        probe.observedStates.append(value)
                    }
            }
        }

        struct Harness: View {
            let driver: RenderHostTestDriver
            let probe: Probe
            @State private var motion = PlayerOverlayMotion()

            var body: some View {
                PlayerRenderHost(
                    content: EquatableSurface(step: driver.step, probe: probe),
                    motion: motion,
                    capsule: driver.capsule,
                    containerSize: CGSize(width: 393, height: 852),
                    isShowing: driver.isShowing,
                    prefersLightStatusBar: driver.prefersLight,
                    isInteractive: driver.isInteractive,
                    coversUnderlyingContent: driver.coversUnderlying
                )
                .environment(\.colorScheme, driver.scheme)
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let driver = RenderHostTestDriver()
        let probe = Probe()
        let host = UIHostingController(rootView: Harness(driver: driver, probe: probe))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKeyAndVisible()
        }

        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let initialEvaluations = probe.bodyEvaluations
        XCTAssertGreaterThanOrEqual(initialEvaluations, 1)

        // Phase / capsule / status-bar flips with identical Equatable content and environment must not re-dirty rootView.
        driver.capsule.origin.y = 736
        driver.prefersLight = true
        driver.coversUnderlying = true
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        driver.isInteractive = false
        driver.isShowing = false
        driver.coversUnderlying = false
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(probe.bodyEvaluations, initialEvaluations)

        // Changing a relevant environment value or Equatable content must still propagate immediately.
        driver.scheme = .dark
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(probe.observedSchemes.last, .dark)

        driver.step = 2
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(probe.observedStates.last, 2)
    }

    func testPlayerCoveredHomeScopeCoversImmediatelyAndDelaysUncoverUntilSettle() async throws {
        final class CoverProbe {
            var latest = false
        }

        struct Child: View {
            let probe: CoverProbe
            @Environment(\.playerCoversContent) private var covered

            var body: some View {
                Color.clear
                    .onChange(of: covered, initial: true) { _, value in
                        probe.latest = value
                    }
            }
        }

        struct Harness: View {
            @Bindable var driver: CoveredScopeTestDriver
            let probe: CoverProbe

            var body: some View {
                PlayerCoveredHomeScope(isCovered: $driver.isCovered) {
                    Child(probe: probe)
                }
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let driver = CoveredScopeTestDriver()
        let probe = CoverProbe()
        let host = UIHostingController(rootView: Harness(driver: driver, probe: probe))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKeyAndVisible()
        }

        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(probe.latest)

        driver.isCovered = true
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(probe.latest)

        driver.isCovered = false
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(probe.latest, "Uncover release stays held during dismissal spring settle")

        try await Task.sleep(for: .milliseconds(340))
        XCTAssertFalse(probe.latest, "Uncover release completes after settle window")
    }

    func testSourcesStoreCachesDerivedCollectionsAndInvalidatesOnMutations() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourcesStoreDerivedCache.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = SourcesStore(storageDirectoryURL: root, publishesKeychainOptOuts: false)
        var s1 = MusicSource(id: "s1", name: "Alpha", type: .navidrome, isEnabled: true)
        let s2 = MusicSource(id: "s2", name: "Beta", type: .webdav, isEnabled: false)
        store.add(s1)
        store.add(s2)

        XCTAssertEqual(store.sources.map(\.id), ["s1", "s2"])
        XCTAssertEqual(store.enabledSourceIDs, ["s1"])

        store.setEnabledOnThisDevice("s2", true)
        XCTAssertEqual(store.enabledSourceIDs, ["s1", "s2"])

        store.remove(id: "s1")
        XCTAssertEqual(store.sources.map(\.id), ["s2"])
        XCTAssertEqual(store.enabledSourceIDs, ["s2"])

        store.restore(id: "s1")
        XCTAssertEqual(Set(store.sources.map(\.id)), ["s1", "s2"])
        XCTAssertEqual(store.enabledSourceIDs, ["s1", "s2"])

        s1.isEnabled = false
        store.upsert(s1)
        XCTAssertEqual(store.enabledSourceIDs, ["s2"])
    }

    func testApplyMirrorPlaylistBatchShortCircuitsUnchangedPlaylistsIncludingPendingEntries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MirrorBatchShortCircuit.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let library = MusicLibrary(storageDirectory: root)
        for _ in 0..<40 where !library.isReady {
            try await Task.sleep(for: .milliseconds(25))
        }

        let song = Song(id: "matched-song-1", title: "Matched", duration: 180, fileFormat: .mp3, filePath: "/1.mp3", sourceID: "src-1")
        library.addSongs([song])

        let localID = ServerPlaylistIdentity.playlistID(sourceID: "src-1", serverPlaylistID: "pl-1")
        let pendingID = PlaylistPendingEntry.idPrefix + ServerPlaylistIdentity.playlistID(sourceID: "src-1", serverPlaylistID: "missing-track")
        let makeItem: (String) -> MusicLibrary.MirrorPlaylistBatchItem = { title in
            let pending = PlaylistPendingEntry(
                id: pendingID,
                title: "Missing Song",
                artists: ["Artist"],
                album: "Album",
                duration: 200,
                origin: "fnMusic",
                externalID: "missing-track",
                serverSourceID: "src-1"
            )
            return MusicLibrary.MirrorPlaylistBatchItem(
                localID: localID,
                name: title,
                description: "Daily Mix",
                coverArtPath: "cover-1",
                memberIDs: [song.id, pendingID],
                pendingEntries: [pending],
                metadataOnlyRetainingMembers: false,
                preservingExistingSongs: false
            )
        }

        let prefix = ServerPlaylistIdentity.playlistIDPrefix(sourceID: "src-1")
        let firstMutated = library.applyMirrorPlaylistBatch(
            [makeItem("Favorites")],
            pruneWithPrefix: prefix,
            keepingIDs: [localID]
        )
        XCTAssertTrue(firstMutated)

        let collectionRevAfterFirst = library.playlistCollectionRevision
        let savedPending = library.pendingEntry(id: pendingID)
        XCTAssertNotNil(savedPending)

        // Re-applying identical mirror state (even with a freshly timestamped PlaylistPendingEntry) must short-circuit.
        try await Task.sleep(for: .milliseconds(15))
        let secondMutated = library.applyMirrorPlaylistBatch(
            [makeItem("Favorites")],
            pruneWithPrefix: prefix,
            keepingIDs: [localID]
        )
        XCTAssertFalse(secondMutated)
        XCTAssertEqual(library.playlistCollectionRevision, collectionRevAfterFirst)
        XCTAssertEqual(library.pendingEntry(id: pendingID), savedPending)

        // Actual title change must still apply and increment playlistCollectionRevision.
        let thirdMutated = library.applyMirrorPlaylistBatch(
            [makeItem("Favorites Renamed")],
            pruneWithPrefix: prefix,
            keepingIDs: [localID]
        )
        XCTAssertTrue(thirdMutated)
        XCTAssertGreaterThan(library.playlistCollectionRevision, collectionRevAfterFirst)
    }
}
