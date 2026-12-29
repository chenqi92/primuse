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
    func testOnlyJellyfinAndEmbyUseImmediateMediaServerScanAfterPreflight() {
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

    func testNewNetworkSourcesCheckLoginWithoutBlockingOfflineEdits() {
        let checked: Set<MusicSourceType> = [
            .synology, .synologyAudioStation, .qnap, .smb, .webdav, .openList, .ftp, .sftp, .s3, .nfs,
            .jellyfin, .emby, .plex, .navidrome, .subsonic, .airsonic, .gonic, .zspace,
            .fnMusic, .daoliyu, .songloft, .audiobookshelf, .tingReader
        ]
        let actual = MusicSourceType.catalogCases.filter {
            SourceCreationPersistencePolicy.requiresConnectionCheck(for: $0, isEditing: false)
        }
        XCTAssertEqual(Set(actual), checked)
        for type in MusicSourceType.allCases {
            XCTAssertFalse(SourceCreationPersistencePolicy.requiresConnectionCheck(for: type, isEditing: true))
        }
    }

    func testManualConnectionCheckNeverCommitsOrOffersAnOfflineOverride() async {
        let transaction = MediaServerSourceCreationTransaction()
        for accepted in [false, true] {
            transaction.submit(
                source: makeSource(type: .navidrome), secret: "fixture",
                validate: { _, _ in if !accepted { throw SourceError.authenticationFailed } },
                testOnly: true, persistUnverified: { _ in XCTFail() },
                persistCredential: { _, _ in XCTFail(); return false }, removeCredential: { _ in XCTFail(); return false },
                persistSource: { _ in XCTFail() }, onCommit: { _ in XCTFail() }
            )
            await waitUntil { !transaction.isRunning }
            if accepted {
                XCTAssertEqual(transaction.testResult, .connected)
            } else if case .failed(let reason) = transaction.testResult {
                XCTAssertEqual(reason.kind, .authentication)
            } else {
                XCTFail("Show the rejection beside the credentials")
            }
            XCTAssertNil(transaction.failure)
            XCTAssertFalse(transaction.canSaveAnyway)
            XCTAssertFalse(transaction.didCommit)
            transaction.invalidateTest()
            XCTAssertNil(transaction.testResult)
        }
    }

    func testCheckedDraftSkipsLoginOnlyForUnchangedConnection() async {
        enum Change: CaseIterable { case rename, secret, endpoint, headers, code, address, invalidate, retest }
        for change in Change.allCases {
            let transaction = MediaServerSourceCreationTransaction()
            let original = makeSource(type: .navidrome)
            transaction.submit(
                source: original, secret: "key", addressSignature: "route",
                validate: { _, _ in }, testOnly: true,
                persistCredential: { _, _ in XCTFail(); return false }, removeCredential: { _ in false },
                persistSource: { _ in XCTFail() }, onCommit: { _ in XCTFail() }
            )
            await waitUntil { !transaction.isRunning }
            XCTAssertTrue(transaction.hasVerifiedAddress("route"))
            XCTAssertFalse(transaction.hasVerifiedAddress("different"))
            var next = original
            next.id = UUID().uuidString
            next.name = "Renamed"
            next.modifiedAt = Date()
            if change == .endpoint { next.port = 9000 }
            if change == .invalidate { transaction.invalidateTest() }
            var saved: [MusicSource] = []
            transaction.submit(
                source: next, secret: change == .secret ? "key " : "key",
                headers: change == .headers ? [.init(name: "X-Test", value: "value")] : [],
                accessCode: change == .code ? "new" : nil, addressSignature: change == .address ? "another" : "route",
                validate: { _, _ in throw SourceError.authenticationFailed }, testOnly: change == .retest,
                persistCredential: { _, _ in true }, removeCredential: { _ in true },
                persistSource: { saved.append($0) }, onCommit: { _ in }
            )
            await waitUntil { !transaction.isRunning }
            XCTAssertEqual(saved, change == .rename ? [next] : [], "\(change)")
            if change != .rename {
                guard case .failed(let rejection) = transaction.testResult else { return XCTFail("Expected revalidation for \(change)") }
                XCTAssertEqual(rejection.kind, .authentication)
            }
        }
    }

    func testVerifiedWebDAVPathIsShownAndSavedWithoutRepeatingEitherProbe() async throws {
        for manual in [false, true] {
            let transaction = MediaServerSourceCreationTransaction()
            let count = MediaServerPreflightCounter()
            var displayed = makeSource(type: .webdav)
            var saved: [MusicSource] = []
            func submit(test: Bool) {
                transaction.submit(
                    source: displayed, secret: "fixture", addressSignature: displayed.basePath ?? "/",
                    updateTestAddress: { checked in displayed = checked; return checked.basePath ?? "/" },
                    validate: { source, _ in
                        await count.increment()
                        guard source.basePath == "/dav" else {
                            throw RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: 405)
                        }
                    },
                    testOnly: test, persistCredential: { _, _ in true }, removeCredential: { _ in true },
                    persistSource: { saved.append($0) }, onCommit: { _ in }
                )
            }
            if manual {
                submit(test: true)
                await waitUntil { !transaction.isRunning }
                XCTAssertEqual(displayed.basePath, "/dav")
                XCTAssertTrue(transaction.hasVerifiedAddress("/dav"))
                XCTAssertTrue(saved.isEmpty)
            }
            submit(test: false)
            await waitUntil { !transaction.isRunning }
            let checks = await count.value
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(saved.first?.connectionCandidates.first?.endpoint?.pathPrefix, "/dav")
            XCTAssertEqual(saved.first?.basePath, "/dav")
        }
    }

    func testFailedWebDAVGuessCannotChangeOfflineSaveAndAuthIsNeverRetried() async {
        let failures: [(any Error, Int)] = [
            (SourceError.pathNotFound("/"), 2), (SourceError.authenticationFailed, 1),
            (URLError(.timedOut), 1), (URLError(.serverCertificateUntrusted), 1),
            (TrustedHTTPTransportError.permissionRequired(host: "http://dav.example:5244"), 1),
            (SourceError.connectionFailed("Not connected"), 1),
            (RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: 429), 1)
        ]
        for (error, expectedAttempts) in failures {
            let transaction = MediaServerSourceCreationTransaction()
            let source = makeSource(type: .webdav)
            let count = MediaServerPreflightCounter()
            var offline: MusicSource?
            transaction.submit(
                source: source, secret: "fixture",
                validate: { _, _ in
                    await count.increment()
                    throw error
                },
                persistUnverified: { offline = $0 },
                persistCredential: { _, _ in true }, removeCredential: { _ in true },
                persistSource: { _ in XCTFail() }, onCommit: { _ in }
            )
            await waitUntil { !transaction.isRunning }
            let attempts = await count.value
            XCTAssertEqual(attempts, expectedAttempts)
            XCTAssertNil(offline)
            guard let failure = transaction.failure else { return XCTFail("Expected failure") }
            transaction.saveAnyway(after: failure.id)
            XCTAssertEqual(offline, source)
        }
    }

    func testNavidromeRejectsDraftCredentialsBeforePersistence() async throws {
        var source = makeSource(type: .navidrome)
        source.useSsl = true
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RejectedSubsonicLogin.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let draft = SourceDraftCredentials(
            source: source, password: "wrong", sshKey: "", accessCode: "",
            headers: [.init(name: "X-Draft-Test", value: "fixture")]
        )
        let manager = SourceManager(sourcesProvider: { [] }, connectorFactory: { target in
            SubsonicSource(
                sourceID: target.id, sourceType: target.type, host: target.host ?? "", port: target.port,
                useSsl: target.useSsl, basePath: nil, username: target.username ?? "", password: draft.secret,
                session: session
            )
        })
        let transaction = MediaServerSourceCreationTransaction()
        transaction.submit(
            source: source, secret: draft.secret, headers: draft.headers,
            validate: { source, _ in try await draft.validate(source, using: manager, allowsOpenListOTP: false) },
            persistUnverified: { _ in XCTFail("No confirmation") },
            persistCredential: { _, _ in XCTFail("Rejected password must stay in the form"); return false },
            removeCredential: { _ in XCTFail(); return false },
            persistSource: { _ in XCTFail() }, onCommit: { _ in XCTFail() }
        )
        await waitUntil { !transaction.isRunning }
        XCTAssertEqual(transaction.failure?.kind, .authentication)
        XCTAssertTrue(transaction.canSaveAnyway)
        XCTAssertFalse(SourceCustomHeaderStore.shared.registeredSourceIDs.contains(source.id))
        transaction.cancel()
        XCTAssertFalse(transaction.canSaveAnyway)
    }

    func testRejectedLoginRequiresExplicitConfirmationAndNeverStartsAScan() async throws {
        let transaction = MediaServerSourceCreationTransaction()
        var savedSecrets: [String] = []
        var savedIDs: [String] = []
        let source = makeSource(type: .navidrome)
        transaction.submit(
            source: source, secret: " draft ",
            validate: { _, _ in throw SourceError.authenticationFailed },
            persistUnverified: { savedIDs.append($0.id) },
            persistCredential: { _, secret in savedSecrets.append(secret); return true },
            removeCredential: { _ in true },
            persistSource: { _ in XCTFail("Unverified source must not start the normal scan flow") },
            onCommit: { _ in }
        )
        await waitUntil { !transaction.isRunning }
        let failure = try XCTUnwrap(transaction.failure)
        XCTAssertTrue(transaction.canSaveAnyway)
        XCTAssertTrue(savedSecrets.isEmpty)
        XCTAssertTrue(savedIDs.isEmpty)
        transaction.saveAnyway(after: UUID())
        XCTAssertTrue(savedSecrets.isEmpty)
        transaction.saveAnyway(after: failure.id)
        transaction.saveAnyway(after: failure.id)
        XCTAssertEqual(savedSecrets, [" draft "])
        XCTAssertEqual(savedIDs, [source.id])
        XCTAssertFalse(transaction.canSaveAnyway)
    }

    func testEditingAfterRejectionInvalidatesConfirmationAndChecksNewPassword() async throws {
        let transaction = MediaServerSourceCreationTransaction()
        var written: [String] = []
        func submit(_ secret: String) {
            transaction.submit(
                source: makeSource(type: .webdav), secret: secret,
                validate: { _, secret in
                    if secret != "correct" { throw SourceError.authenticationFailed }
                },
                persistUnverified: { _ in XCTFail("An old confirmation cannot save a new draft") },
                persistCredential: { _, secret in written.append(secret); return true },
                removeCredential: { _ in true }, persistSource: { _ in }, onCommit: { _ in }
            )
        }
        submit("incorrect")
        await waitUntil { !transaction.isRunning }
        let rejected = try XCTUnwrap(transaction.failure)
        transaction.clearFailure()
        transaction.saveAnyway(after: rejected.id)
        submit("correct")
        await waitUntil { !transaction.isRunning }
        XCTAssertEqual(written, ["correct"])
        XCTAssertTrue(transaction.didCommit)
    }

    func testFailedCredentialWriteAfterOfflineConfirmationCannotBeOverridden() async throws {
        let transaction = MediaServerSourceCreationTransaction()
        var rolledBack = false
        transaction.submit(
            source: makeSource(type: .sftp), secret: "draft",
            validate: { _, _ in throw URLError(.timedOut) },
            persistUnverified: { _ in XCTFail("Credentials failed") },
            persistCredential: { _, _ in false }, removeCredential: { _ in rolledBack = true; return true },
            persistSource: { _ in XCTFail() }, onCommit: { _ in XCTFail() }
        )
        await waitUntil { !transaction.isRunning }
        transaction.saveAnyway(after: try XCTUnwrap(transaction.failure).id)
        XCTAssertEqual(transaction.failure?.kind, .credentialPersistence)
        XCTAssertTrue(rolledBack)
        XCTAssertFalse(transaction.canSaveAnyway)
    }

    func testDraftOnlyUsesCredentialsForSelectedMethod() {
        var source = makeSource(type: .sftp)
        func draft() -> SourceDraftCredentials {
            .init(source: source, password: " pass ", sshKey: " key ", accessCode: "stale", headers: [])
        }
        XCTAssertEqual(draft().secret, " pass ")
        XCTAssertNil(draft().accessCode)
        source.authType = .sshKey
        XCTAssertEqual(draft().secret, "key")
        source.authType = .none
        XCTAssertEqual(draft().secret, "")
    }

    func testWrongAddressShowsNetworkFailureWithoutPersistence() async {
        let transaction = MediaServerSourceCreationTransaction()
        var credentialWrites = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(),
            secret: "wrong-secret",
            validate: { _, _ in throw URLError(.cannotConnectToHost) },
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
            let transaction = MediaServerSourceCreationTransaction()
            var credentialWrites = 0
            var sourceWrites = 0

            transaction.submit(
                source: source,
                secret: "wrong-secret",
                validate: { _, _ in throw SourceError.authenticationFailed },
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
            let transaction = MediaServerSourceCreationTransaction()
            let validate: MediaServerSourceCreationTransaction.Preflight = { _, _ in
                await preflights.increment()
            }
            var credentials: [String: String] = [:]
            var persistedSources: [MusicSource] = []
            var scanRequests: [String] = []
            let source = makeSource(type: sourceType)

            transaction.submit(
                source: source,
                secret: "correct-secret",
                validate: validate,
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
                validate: validate,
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
        let transaction = MediaServerSourceCreationTransaction(timeout: 0.05)
        var credentialWrites = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(),
            secret: "secret",
            validate: { _, _ in await gate.wait() },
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
        let transaction = MediaServerSourceCreationTransaction(timeout: 5)
        var credentialWrites = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(),
            secret: "secret",
            validate: { _, _ in await gate.wait() },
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
        let transaction = MediaServerSourceCreationTransaction()
        var credentialRemovals = 0
        var sourceWrites = 0

        transaction.submit(
            source: makeSource(type: .emby),
            secret: "secret",
            validate: { _, _ in },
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
        let transaction = MediaServerSourceCreationTransaction()
        var credentials: [String: String] = [:]
        let source = makeSource()

        transaction.submit(
            source: source,
            secret: "secret",
            validate: { _, _ in },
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
        let transaction = MediaServerSourceCreationTransaction()

        transaction.submit(
            source: makeSource(type: .emby),
            secret: "secret",
            validate: { _, _ in },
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

            try await validateMediaServer(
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
                try await validateMediaServer(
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
                try await validateMediaServer(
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

    private func validateMediaServer(
        source: MusicSource,
        secret: String,
        requestDataLoader: @escaping MediaServerSource.RequestDataLoader
    ) async throws {
        var draft = SourceDraftCredentials(source: source, password: secret, sshKey: "", accessCode: "", headers: [])
        draft.mediaServerLoader = requestDataLoader
        try await draft.validate(source, using: AppServices.shared.sourceManager, allowsOpenListOTP: false)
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

private final class RejectedSubsonicLogin: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Draft-Test"), "fixture")
        do {
            let (body, response) = try makeResponse(for: request, status: 200, json:
                #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":40,"message":"Rejected"}}}"#
            )
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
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
