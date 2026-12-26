#if os(macOS)
import AppKit
import Foundation
import Network
import os
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class CloudDriveOAuthAndSSLTrustTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []
    private var windowsToClose: [NSWindow] = []

    override func tearDown() async throws {
        for window in windowsToClose {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
            window.orderOut(nil)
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

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directoriesToCleanUp.append(dir)
        return dir
    }

    private func makeTestHostWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -3000, y: -3000, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        windowsToClose.append(window)
        return window
    }

    // MARK: - MacOAuthBridge cancel & timeout

    func testMacOAuthBridgeTaskCancellationClearsPendingAndIgnoresLateCallback() async throws {
        let bridge = MacOAuthBridge()
        let authURL = try XCTUnwrap(URL(string: "https://example.com/oauth/authorize"))
        let redirectURI = "primuse://oauth/callback"

        let task = Task<URL, Error> { @MainActor in
            try await OAuthService.shared.presentMacAuthSession(
                url: authURL,
                callbackScheme: "primuse",
                registeredRedirectURI: redirectURI,
                prefersEphemeralSession: false,
                bridge: bridge,
                timeout: 60,
                openURL: { _ in true }
            )
        }

        for _ in 0..<50 where !bridge.hasPendingCallback {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(bridge.hasPendingCallback)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancelled OAuth session to throw OAuthError.userCancelled")
        } catch OAuthError.userCancelled {
            // Expected
        } catch {
            XCTFail("Expected OAuthError.userCancelled, got \(error)")
        }

        XCTAssertFalse(bridge.hasPendingCallback)
        let lateURL = try XCTUnwrap(URL(string: "primuse://oauth/callback?code=stale&state=123"))
        XCTAssertFalse(bridge.handle(lateURL), "Late callback after cancellation must not be consumed")
    }

    func testMacOAuthBridgeTimeoutAndRequestIDIsolation() async throws {
        let bridge = MacOAuthBridge()
        let redirectURI = "primuse://oauth/callback"

        let timedOutError: Error? = await withCheckedContinuation { continuation in
            bridge.expectCallback(
                scheme: "primuse",
                registeredRedirectURI: redirectURI,
                timeout: 0.08
            ) { result in
                if case .failure(let error) = result {
                    continuation.resume(returning: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        guard case .some(OAuthError.authSessionFailed(_)) = timedOutError else {
            return XCTFail("Expected OAuthError.authSessionFailed on timeout, got \(String(describing: timedOutError))")
        }
        XCTAssertFalse(bridge.hasPendingCallback)

        // Cancelling a superseded request ID must not cancel the active newer request.
        let firstID = bridge.expectCallback(
            scheme: "primuse",
            registeredRedirectURI: redirectURI,
            timeout: 60
        ) { _ in }
        let deliveredURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
        _ = bridge.expectCallback(
            scheme: "primuse",
            registeredRedirectURI: redirectURI,
            timeout: 60
        ) { result in
            if case .success(let url) = result {
                deliveredURL.withLock { $0 = url }
            }
        }
        bridge.cancel(id: firstID)
        XCTAssertTrue(bridge.hasPendingCallback)

        let callbackURL = try XCTUnwrap(URL(string: "primuse://oauth/callback?code=fresh&state=ok"))
        XCTAssertTrue(bridge.handle(callbackURL))
        XCTAssertEqual(deliveredURL.withLock { $0 }, callbackURL)
        XCTAssertFalse(bridge.hasPendingCallback)
    }

    // MARK: - OAuthLoopbackReceiver

    func testLoopbackRequestTargetParsesNonUTF8CookieHeader() {
        var raw = Data("GET /oauth/callback?code=abc&state=xyz HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: raw=".utf8)
        raw.append(contentsOf: [0xFF, 0xFE, 0x80, 0xC3, 0x28])
        raw.append(Data("\r\n\r\n".utf8))

        XCTAssertEqual(
            OAuthLoopbackReceiver.requestTarget(in: raw),
            "/oauth/callback?code=abc&state=xyz"
        )
        XCTAssertNil(OAuthLoopbackReceiver.requestTarget(in: Data("GET /partial HTTP/1.1\r\n".utf8)))
        XCTAssertEqual(
            OAuthLoopbackReceiver.requestTarget(in: Data("POST /callback HTTP/1.1\r\n\r\n".utf8)),
            ""
        )
    }

    func testLoopbackCancellationWaitingStateAndPreconnectCleanup() async throws {
        // 1. Pre-cancelled start() fails promptly without hanging.
        let preCancelled = OAuthLoopbackReceiver(timeout: 30)
        let startTask = Task<UInt16, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await preCancelled.start()
        }
        do {
            _ = try await startTask.value
            XCTFail("Expected pre-cancelled loopback start to throw OAuthError.userCancelled")
        } catch OAuthError.userCancelled {
            // Expected
        }

        // 2. Listener entering .waiting fails immediately instead of hanging 600s.
        let waitingReceiver = OAuthLoopbackReceiver(timeout: 600)
        _ = try await waitingReceiver.start()
        let waitingTask = Task<URL, Error> { try await waitingReceiver.callbackURL() }
        try await Task.sleep(for: .milliseconds(20))
        waitingReceiver.simulateListenerStateForTesting(.waiting(.posix(.EACCES)))
        do {
            _ = try await waitingTask.value
            XCTFail("Expected .waiting to fail callbackURL immediately")
        } catch OAuthError.authSessionFailed(_) {
            // Expected
        }

        // 3. Listener entering .cancelled resolves with userCancelled.
        let cancelledReceiver = OAuthLoopbackReceiver(timeout: 600)
        _ = try await cancelledReceiver.start()
        let cancelTask = Task<URL, Error> { try await cancelledReceiver.callbackURL() }
        try await Task.sleep(for: .milliseconds(20))
        cancelledReceiver.simulateListenerStateForTesting(.cancelled)
        do {
            _ = try await cancelTask.value
            XCTFail("Expected .cancelled to throw userCancelled")
        } catch OAuthError.userCancelled {
            // Expected
        }

        // 4. End-to-end: idle browser pre-connection is tracked and cancelled in finish(),
        //    and a callback carrying non-UTF-8 Cookie bytes still succeeds.
        let receiver = OAuthLoopbackReceiver(timeout: 30)
        defer { receiver.cancel() }
        let port = try await receiver.start()
        let callbackTask = Task<URL, Error> { try await receiver.callbackURL() }

        let clientQueue = DispatchQueue(label: "com.primuse.tests.loopback-client")
        let nwPort = try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        let idleConn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
        defer { idleConn.cancel() }
        idleConn.start(queue: clientQueue)

        var sawIdleConnection = false
        for _ in 0..<100 {
            if await receiver.activeConnectionCountForTesting() >= 1 {
                sawIdleConnection = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(sawIdleConnection, "Idle browser pre-connection should be tracked")

        let requestConn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
        defer { requestConn.cancel() }
        var requestBytes = Data("GET /oauth?code=good&state=s1 HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: bin=".utf8)
        requestBytes.append(contentsOf: [0xFF, 0xFE, 0x99])
        requestBytes.append(Data("\r\n\r\n".utf8))
        requestConn.start(queue: clientQueue)
        requestConn.send(content: requestBytes, completion: .contentProcessed { _ in })

        let callbackURL = try await callbackTask.value
        XCTAssertEqual(callbackURL.absoluteString, "http://127.0.0.1:\(port)/oauth?code=good&state=s1")

        let remainingConnections = await receiver.activeConnectionCountForTesting()
        XCTAssertEqual(remainingConnections, 0, "finish() must cancel and clear all idle pre-connections")
    }

    // MARK: - MacTransportPromptPresenter sheet dismissal & zero runModal fallback

    func testMacTransportPromptPresenterAttachesSheetAndEndsSheetOnCancellation() async throws {
        let presenter = MacTransportPromptPresenter()
        let promptID = UUID()
        let prompt = SSLTrustStore.TransportPrompt.insecureHTTP(id: promptID, endpoint: "http://example.com:8080")

        let host = makeTestHostWindow()
        var resolvedDecision: (UUID, Bool)?
        let presented = presenter.present(
            prompt,
            title: "Insecure HTTP",
            message: "Allow cleartext connection?",
            confirmTitle: "Continue",
            cancelTitle: "Cancel",
            hostWindow: host
        ) { id, approved in
            resolvedDecision = (id, approved)
        }

        XCTAssertTrue(presented)
        XCTAssertEqual(presenter.promptID, promptID)
        XCTAssertTrue(presenter.isPresentingSheet)
        XCTAssertNotNil(host.attachedSheet)

        // Cancelling / clearing activePromptID ends the NSAlert sheet immediately.
        presenter.dismissIfStale(activePromptID: nil)
        for _ in 0..<20 where resolvedDecision == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(presenter.promptID)
        XCTAssertFalse(presenter.isPresentingSheet)
        XCTAssertNil(host.attachedSheet)
        XCTAssertEqual(resolvedDecision?.0, promptID)
        XCTAssertEqual(resolvedDecision?.1, false)
    }

    // MARK: - Async OpenListCredentialPrompt sheet cancellation

    func testOpenListCredentialPromptCancelsSheetAsynchronouslyWithoutBlockingMainThread() async throws {
        let host = makeTestHostWindow()
        let prompt = OpenListCredentialPrompt(
            sourceID: "openlist-\(UUID().uuidString)",
            kind: .folderPassword(path: "/Private/Lossless")
        )

        let task = Task<String?, Never> { @MainActor in
            await prompt.askWithAlert(for: host)
        }
        for _ in 0..<30 where host.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(host.attachedSheet)

        task.cancel()
        let answer = await task.value
        XCTAssertNil(answer)
        for _ in 0..<30 where host.attachedSheet != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(host.attachedSheet)
    }

    // MARK: - SourceMetadataStatusView inline footer policy

    func testSourceMetadataStatusViewDefaultsInlineShowsModalFooterFalse() {
        let publicWebDAV = MusicSource(
            id: "pub-webdav",
            name: "Public WebDAV",
            type: .webdav,
            host: "music.example.com",
            port: 8080,
            useSsl: false
        )
        let inlineMetadata = SourceMetadataStatusView(source: publicWebDAV)
        XCTAssertFalse(inlineMetadata.showsModalFooter)
        let modalMetadata = SourceMetadataStatusView(source: publicWebDAV, showsModalFooter: true)
        XCTAssertTrue(modalMetadata.showsModalFooter)
    }

    // MARK: - SendToTVSheet source creation policy alignment

    func testSendToTVSheetCommitsPreflightAndLocalSourcesDurably() throws {
        let dir = try makeTempDirectory("send-to-tv-sources")
        let store = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("store"))
        let library = MusicLibrary(
            storageDirectory: dir.appendingPathComponent("library"),
            startsPreparing: false,
            catalogMirroring: .disabled
        )
        librariesToCleanUp.append(library)
        let manager = SourceManager(sourcesProvider: { await MainActor.run { store.sources } })
        let scanService = ScanService()
        let scraper = MusicScraperService(sourceManager: manager)

        let navidrome = MusicSource(
            id: "tv-navidrome-\(UUID().uuidString)",
            name: "Home Navidrome",
            type: .navidrome,
            host: "192.168.1.50",
            port: 4533
        )
        try SendToTVSheet.commitAddedSource(
            navidrome,
            sourcesStore: store,
            scanService: scanService,
            sourceManager: manager,
            library: library,
            scraperService: scraper
        )
        scanService.cancelScan(for: navidrome.id)

        // Reloading from disk confirms addDurably persisted immediately without coalescing delay.
        let reloaded = SourcesStore(storageDirectoryURL: dir.appendingPathComponent("store"))
        XCTAssertNotNil(reloaded.source(id: navidrome.id))
    }
}
#endif
