import Foundation
import PrimuseKit
import XCTest
import SwiftUI
import UIKit
@testable import Primuse

@MainActor
final class SourceAddressFormTests: XCTestCase {
    func testSynologySourceEditorsAcceptReplacementPasswords() async throws {
        for sourceType in [MusicSourceType.synology, .synologyAudioStation] {
            let source = credentialTestSource(type: sourceType)
            let view = AddSourceView(sourceType: sourceType, editingSource: source) { _ in
                XCTFail("Typing must not save the source")
            }
            .environment(ThemeService())
            .environment(AppServices.shared.sourceManager)
            // 表单里的 Palveni Connect 一节要它。
            .environment(AppServices.shared.musicIntelligence)

            try await assertPasswordCanBeEntered(in: view)
            XCTAssertNil(KeychainService.passwordLookup(for: source.id).password)
        }
    }

    func testSynologyRecoveryPromptsWithoutConnectingOrChangingCredentials() async throws {
        for sourceType in [MusicSourceType.synology, .synologyAudioStation] {
            let source = credentialTestSource(type: sourceType)
            let view = SynologyCredentialRecoveryView(source: source) { _ in
                XCTFail("Entering text must not complete authentication")
            }
            .environment(AppServices.shared.sourceManager)

            try await assertPasswordCanBeEntered(in: view)
            XCTAssertNil(KeychainService.passwordLookup(for: source.id).password)
        }
    }

    private func credentialTestSource(type: MusicSourceType) -> MusicSource {
        MusicSource(
            id: "credential-form-test-\(UUID().uuidString)", name: "Credential Test", type: type,
            host: "nas.invalid", port: 5001, useSsl: true,
            synologyConnectionMode: .address, username: "test-user"
        )
    }

    private func assertPasswordCanBeEntered<V: View>(in view: V) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: view)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        var passwordField: UITextField?
        for _ in 0..<30 {
            host.view.layoutIfNeeded()
            passwordField = textFields(in: host.view).first(where: \.isSecureTextEntry)
            if passwordField != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let field = try XCTUnwrap(passwordField, "The recovery/editor must expose a password input")
        XCTAssertTrue(field.isEnabled, "Existing Synology credentials must remain editable")
        XCTAssertTrue(field.isUserInteractionEnabled)
        let candidate = " replacement password "
        field.insertText(candidate)
        try await Task.sleep(for: .milliseconds(100))
        host.view.layoutIfNeeded()
        XCTAssertEqual(field.text, candidate, "Password input must retain whitespace and survive a view update")
    }

    private func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }

    func testLateProbeCannotReplaceTheNewAddressConfirmation() async {
        let controller = SourceAddressProbeController()
        let old = SourceAddressRow(address: "http://old.example.com:8096")
        let new = SourceAddressRow(address: "http://new.example.com:8096")
        let reading = SourceAddressFormPolicy.read([new.draft], sourceType: .jellyfin)
        let previous = await controller.probe(
            rows: [old], reading: SourceAddressFormPolicy.read([old.draft], sourceType: .jellyfin),
            sourceType: .jellyfin, probing: [old.id], load: { _ in
                await controller.invalidate()
                _ = await controller.probe(
                    rows: [new], reading: reading, sourceType: .jellyfin, probing: [new.id],
                    load: { _ in throw URLError(.cannotConnectToHost) }
                )
                throw URLError(.timedOut)
            }
        )
        XCTAssertTrue(previous.isCancelled)
        XCTAssertEqual(controller.phase, .unresolved)
        XCTAssertEqual(Set(controller.attempts.keys), [new.id])
        let warning = reading.saveWarning(rowIDs: [new.id], selected: [:], failedAttempts: controller.attempts)
        XCTAssertTrue(warning?.contains("new.example.com:8096") == true)
    }

    func testTransportSelectionChangesAddressWithoutReplacingTheRow() {
        var row = SourceAddressRow(address: "https://192.168.0.2:5666")
        row.showsAdvancedOptions = true
        let id = row.id
        let signature = row.draft.probeSignature
        row.selectTransport(.cleartext, sourceType: .fnMusic)
        XCTAssertEqual(row.id, id)
        XCTAssertTrue(row.showsAdvancedOptions)
        XCTAssertEqual(row.address, "http://192.168.0.2:5666")
        XCTAssertEqual(row.transport, .cleartext)
        XCTAssertNotEqual(row.draft.probeSignature, signature)
        row.editAddress("https://192.168.0.2:5667", sourceType: .fnMusic)
        XCTAssertEqual(row.transport, .secure)
        XCTAssertEqual(row.draft.manualUseSsl, true)
    }
}

@MainActor
final class MediaServerSourceCreationTransactionTests: XCTestCase {
    func testPreflightPolicyAppliesOnlyToNewJellyfinAndEmbySources() {
        let preflightTypes: Set<MusicSourceType> = [.jellyfin, .emby]
        for sourceType in MusicSourceType.allCases {
            XCTAssertEqual(
                MediaServerSourceCreationPolicy.requiresPreflight(
                    for: sourceType,
                    isEditing: false
                ),
                preflightTypes.contains(sourceType)
            )
            XCTAssertFalse(
                MediaServerSourceCreationPolicy.requiresPreflight(
                    for: sourceType,
                    isEditing: true
                )
            )
        }
    }

    func testWrongAddressShowsNetworkFailureWithoutPersistence() async {
        let transaction = MediaServerSourceCreationTransaction { _, _ in
            throw URLError(.cannotConnectToHost)
        }
        var credentialWrites = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(),
            secret: "wrong-secret",
            persistCredential: { _, _ in credentialWrites += 1; return true },
            removeCredential: { _ in true },
            persistSource: { _ in sourceWrites += 1 },
            onCommit: { _ in }
        )
        await waitUntil { !transaction.isRunning }

        XCTAssertEqual(transaction.failure?.kind, .network)
        XCTAssertFalse(transaction.failure?.title.isEmpty ?? true)
        XCTAssertFalse(transaction.failure?.message.isEmpty ?? true)
        XCTAssertEqual(credentialWrites, 0)
        XCTAssertEqual(sourceWrites, 0)
    }

    func testRejectedAccountOrPasswordShowsAuthenticationFailureWithoutPersistence() async {
        for source in [
            makeSource(username: "missing-account"),
            makeSource(username: "qa-user")
        ] {
            let transaction = MediaServerSourceCreationTransaction { _, _ in
                throw SourceError.authenticationFailed
            }
            var credentialWrites = 0
            var sourceWrites = 0

            transaction.submit(
                source: source,
                secret: "wrong-secret",
                persistCredential: { _, _ in credentialWrites += 1; return true },
                removeCredential: { _ in true },
                persistSource: { _ in sourceWrites += 1 },
                onCommit: { _ in }
            )
            await waitUntil { !transaction.isRunning }

            XCTAssertEqual(transaction.failure?.kind, .authentication)
            XCTAssertEqual(credentialWrites, 0)
            XCTAssertEqual(sourceWrites, 0)
        }
    }

    func testSuccessfulAuthenticationCommitsCredentialSourceAndScanOnce() async {
        for sourceType in [MusicSourceType.jellyfin, .emby] {
            let preflights = MediaServerPreflightCounter()
            let transaction = MediaServerSourceCreationTransaction { _, _ in
                await preflights.increment()
            }
            var credentials: [String: String] = [:]
            var persistedSources: [MusicSource] = []
            var scanRequests: [String] = []
            let source = makeSource(type: sourceType)

            transaction.submit(
                source: source,
                secret: "correct-secret",
                persistCredential: { credentials[$0] = $1; return true },
                removeCredential: { credentials[$0] = nil; return true },
                persistSource: {
                    persistedSources.append($0)
                    scanRequests.append($0.id)
                },
                onCommit: { _ in }
            )
            transaction.submit(
                source: source,
                secret: "correct-secret",
                persistCredential: { _, _ in XCTFail("duplicate credential write"); return true },
                removeCredential: { _ in true },
                persistSource: { _ in XCTFail("duplicate source write") },
                onCommit: { _ in XCTFail("duplicate commit") }
            )
            await waitUntil { transaction.didCommit }

            let preflightCount = await preflights.value
            XCTAssertEqual(preflightCount, 1)
            XCTAssertEqual(credentials, [source.id: "correct-secret"])
            XCTAssertEqual(persistedSources.map(\.id), [source.id])
            XCTAssertEqual(scanRequests, [source.id])
            XCTAssertNil(transaction.failure)
        }
    }

    func testTimeoutLeavesFormFailedAndDoesNotPersist() async {
        let gate = MediaServerPreflightGate()
        let transaction = MediaServerSourceCreationTransaction(timeout: 0.05) { _, _ in
            await gate.wait()
        }
        var credentialWrites = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(),
            secret: "secret",
            persistCredential: { _, _ in credentialWrites += 1; return true },
            removeCredential: { _ in true },
            persistSource: { _ in sourceWrites += 1 },
            onCommit: { _ in }
        )
        await waitUntil { !transaction.isRunning }

        XCTAssertEqual(transaction.failure?.kind, .timeout)
        XCTAssertEqual(credentialWrites, 0)
        XCTAssertEqual(sourceWrites, 0)
        await gate.release()
    }

    func testCancelBeforeLatePreflightCompletionNeverCommits() async {
        let gate = MediaServerPreflightGate()
        let transaction = MediaServerSourceCreationTransaction(timeout: 5) { _, _ in
            await gate.wait()
        }
        var credentialWrites = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(),
            secret: "secret",
            persistCredential: { _, _ in credentialWrites += 1; return true },
            removeCredential: { _ in true },
            persistSource: { _ in sourceWrites += 1 },
            onCommit: { _ in }
        )
        await gate.waitUntilStarted()
        transaction.cancel()
        await gate.release()
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(transaction.isRunning)
        XCTAssertFalse(transaction.didCommit)
        XCTAssertNil(transaction.failure)
        XCTAssertEqual(credentialWrites, 0)
        XCTAssertEqual(sourceWrites, 0)
    }

    func testCredentialPersistenceFailureRollsBackAndDoesNotPersistSource() async {
        let transaction = MediaServerSourceCreationTransaction { _, _ in }
        var credentialRemovals = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(type: .emby),
            secret: "secret",
            persistCredential: { _, _ in false },
            removeCredential: { _ in credentialRemovals += 1; return true },
            persistSource: { _ in sourceWrites += 1 },
            onCommit: { _ in XCTFail("failed credential persistence committed") }
        )
        await waitUntil { !transaction.isRunning }

        XCTAssertEqual(credentialRemovals, 1)
        XCTAssertEqual(sourceWrites, 0)
        XCTAssertEqual(transaction.failure?.kind, .credentialPersistence)
        XCTAssertFalse(transaction.didCommit)
    }

    func testSourcePersistenceFailureRollsBackCredential() async {
        let transaction = MediaServerSourceCreationTransaction { _, _ in }
        var credentials: [String: String] = [:]
        let source = makeSource()

        transaction.submit(
            source: source,
            secret: "secret",
            persistCredential: { credentials[$0] = $1; return true },
            removeCredential: { credentials[$0] = nil; return true },
            persistSource: { _ in throw MediaServerCreationTestError.persistence },
            onCommit: { _ in XCTFail("failed persistence committed") }
        )
        await waitUntil { !transaction.isRunning }

        XCTAssertTrue(credentials.isEmpty)
        XCTAssertEqual(transaction.failure?.kind, .sourcePersistence)
        XCTAssertFalse(transaction.didCommit)
    }

    func testCredentialRollbackFailureIsReported() async {
        let transaction = MediaServerSourceCreationTransaction { _, _ in }

        transaction.submit(
            source: makeSource(type: .emby),
            secret: "secret",
            persistCredential: { _, _ in true },
            removeCredential: { _ in false },
            persistSource: { _ in throw MediaServerCreationTestError.persistence },
            onCommit: { _ in XCTFail("failed source persistence committed") }
        )
        await waitUntil { !transaction.isRunning }

        XCTAssertEqual(transaction.failure?.kind, .credentialRollback)
        XCTAssertFalse(transaction.didCommit)
    }

    func testRealMediaServerLoginPreflightAcceptsJellyfinAndEmbyResponses() async throws {
        for sourceType in [MusicSourceType.jellyfin, .emby] {
            let requests = MediaServerRequestRecorder()

            try await MediaServerSourceCreationPreflight.validate(
                source: makeSource(type: sourceType),
                secret: "correct-secret",
                requestDataLoader: { request in
                    await requests.record(request)
                    return try makeResponse(
                        for: request,
                        status: 200,
                        json: #"{"AccessToken":"qa-token","User":{"Id":"qa-user-id"}}"#
                    )
                }
            )

            let recordedRequests = await requests.values
            XCTAssertEqual(recordedRequests.count, 1)
            XCTAssertEqual(recordedRequests.first?.url?.path, "/Users/AuthenticateByName")
            XCTAssertEqual(recordedRequests.first?.httpMethod, "POST")
        }
    }

    func testRealMediaServerLoginPreflightMapsHTTP401ToAuthenticationFailure() async {
        for sourceType in [MusicSourceType.jellyfin, .emby] {
            do {
                try await MediaServerSourceCreationPreflight.validate(
                    source: makeSource(type: sourceType),
                    secret: "wrong-secret",
                    requestDataLoader: { request in
                        try makeResponse(
                            for: request,
                            status: 401,
                            json: #"{"Message":"Unauthorized"}"#
                        )
                    }
                )
                XCTFail("Expected authentication failure for \(sourceType)")
            } catch let error as SourceError {
                guard case .authenticationFailed = error else {
                    return XCTFail("Unexpected source error: \(error)")
                }
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testRealMediaServerPreflightPropagatesNetworkFailure() async {
        for sourceType in [MusicSourceType.jellyfin, .emby] {
            do {
                try await MediaServerSourceCreationPreflight.validate(
                    source: makeSource(type: sourceType),
                    secret: "secret",
                    requestDataLoader: { _ in throw URLError(.cannotConnectToHost) }
                )
                XCTFail("Expected network failure for \(sourceType)")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotConnectToHost)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    private func makeSource(
        type: MusicSourceType = .jellyfin,
        username: String = "qa-user"
    ) -> MusicSource {
        MusicSource(
            id: UUID().uuidString,
            name: "Media Server QA",
            type: type,
            host: "media-server-preflight.invalid",
            port: 8096,
            useSsl: false,
            username: username,
            authType: .password
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(condition())
    }
}

final class JellyfinUserCreationErrorTests: XCTestCase {
    func testAmbiguousBadRequestIsOnlyADuplicateWhenTheAccountExists() async throws {
        let rejected = ServerAdmin.Failure.rejected("Error processing request.")
        let cases: [(name: String, listStatus: Int, expected: ServerAdmin.Failure)] = [
            ("LISTENER", 200, .duplicateName), ("new-user", 200, rejected), ("listener", 403, rejected),
        ]
        for test in cases {
            let connector = MediaServerSource(
                sourceID: UUID().uuidString, kind: .jellyfin, host: "jellyfin.invalid",
                port: nil, useSsl: true, basePath: nil, username: "admin", secret: "fixture",
                authType: .apiKey, requestDataLoader: { request in
                    switch (request.httpMethod, request.url?.path) {
                    case ("GET", "/Users/Me"):
                        return try makeResponse(for: request, status: 200, json: #"{"Id":"admin","Name":"admin"}"#)
                    case ("POST", "/Users/New"):
                        return try makeResponse(for: request, status: 400, json: "Error processing request.")
                    case ("GET", "/Users"):
                        return try makeResponse(for: request, status: test.listStatus,
                                                json: #"[{"Id":"existing","Name":"Listener"}]"#)
                    default:
                        XCTFail("Unexpected request to \(request.url?.path ?? "")")
                        throw URLError(.unsupportedURL)
                    }
                }
            )
            do {
                try await connector.createServerAdminUser(.init(userName: test.name))
                XCTFail("Rejected user creation should throw")
            } catch let error as ServerAdmin.Failure {
                XCTAssertEqual(error, test.expected)
            }
        }
    }
}

private func makeResponse(
    for request: URLRequest,
    status: Int,
    json: String
) throws -> (Data, URLResponse) {
    guard let url = request.url,
          let response = HTTPURLResponse(
              url: url,
              statusCode: status,
              httpVersion: "HTTP/1.1",
              headerFields: ["Content-Type": "application/json"]
          ) else {
        throw URLError(.badURL)
    }
    return (Data(json.utf8), response)
}

private enum MediaServerCreationTestError: LocalizedError {
    case persistence

    var errorDescription: String? { "Source persistence failed" }
}

private actor MediaServerPreflightGate {
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        started = true
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        while !started { await Task.yield() }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor MediaServerPreflightCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

private actor MediaServerRequestRecorder {
    private(set) var values: [URLRequest] = []

    func record(_ request: URLRequest) {
        values.append(request)
    }
}
