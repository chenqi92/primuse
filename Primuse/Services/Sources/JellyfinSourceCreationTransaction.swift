import Foundation
import Observation
import PrimuseKit
import SMBKit

enum MediaServerSourceCreationPolicy {
    static func requiresPreflight(
        for sourceType: MusicSourceType,
        isEditing: Bool
    ) -> Bool {
        [.jellyfin, .emby].contains(sourceType) && !isEditing
    }
}

enum MediaServerSourceCreationError: LocalizedError {
    case missingPersistenceHandler

    var errorDescription: String? { String(localized: "connection_failed") }
}

struct MediaServerSourceCreationFailure: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case authentication
        case network
        case timeout
        case server
        case credentialPersistence
        case sourcePersistence
        case credentialRollback
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let message: String

    static func connection(_ error: any Error, authType: SourceAuthType = .password) -> Self {
        if let gatewayError = error as? FnConnectGatewayError {
            return Self(
                kind: .authentication,
                title: String(localized: "fnconnect_gateway_section"),
                message: gatewayError.localizedDescription
            )
        }
        if let terminal = error as? SourceConnectionTerminalError {
            return Self(kind: .authentication, title: String(localized: "source_auth_failed_title"), message: terminal.message)
        }
        switch error {
        case SourceError.authenticationFailed, SMBError.authenticationFailed,
             AudiobookshelfServiceError.authenticationFailed, DaoLiYuServiceError.authenticationFailed,
             TingReaderServiceError.authenticationFailed, SongloftServiceError.authenticationFailed,
             FnMusicServiceError.authenticationFailed, OpenListServiceError.authenticationFailed:
            return authenticationFailure(authType)
        case SourceError.timeout, SMBError.timeout, FTPClientError.timedOut:
            return timeoutFailure()
        default:
            if (error as? FTPClientError)?.isAuthenticationFailure == true
                || SourceFailureClassifier.kind(for: error) == .authFailed {
                return authenticationFailure(authType)
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication:
                return authenticationFailure(authType)
            case NSURLErrorTimedOut:
                return timeoutFailure()
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorInternationalRoamingOff,
                 NSURLErrorDataNotAllowed:
                return localized(
                    kind: .network,
                    title: "source_diag_advice_network_title",
                    message: "source_diag_advice_network_message",
                    suggestion: "source_diag_advice_network_suggestion"
                )
            default:
                break
            }
        }

        return localized(
            kind: .server,
            title: "source_diag_advice_server_title",
            message: "connection_failed",
            suggestion: "source_diag_advice_server_suggestion"
        )
    }

    static func credentialPersistence(rollbackSucceeded: Bool) -> Self {
        guard rollbackSucceeded else {
            return Self(
                kind: .credentialRollback,
                title: String(localized: "credential_save_failed_title"),
                message: String(localized: "credential_save_failed_message")
            )
        }
        return Self(
            kind: .credentialPersistence,
            title: String(localized: "credential_save_failed_title"),
            message: String(localized: "credential_save_failed_message")
        )
    }

    static func sourcePersistence(_ error: any Error, rollbackSucceeded: Bool) -> Self {
        if !rollbackSucceeded {
            return Self(
                kind: .credentialRollback,
                title: String(localized: "credential_save_failed_title"),
                message: String(localized: "credential_save_failed_message")
            )
        }
        return Self(
            kind: .sourcePersistence,
            title: String(localized: "connection_failed"),
            message: error.localizedDescription
        )
    }

    private static func authenticationFailure(_ authType: SourceAuthType) -> Self {
        Self(kind: .authentication, title: String(localized: "source_auth_failed_title"),
             message: authType == .password ? String(localized: "auth_username_password_invalid")
                : String(localized: "source_diag_advice_auth_message"))
    }

    private static func timeoutFailure() -> Self {
        localized(
            kind: .timeout,
            title: "source_diag_advice_timeout_title",
            message: "source_diag_advice_timeout_message",
            suggestion: "source_diag_advice_timeout_suggestion"
        )
    }

    private static func localized(
        kind: Kind,
        title: String.LocalizationValue,
        message: String.LocalizationValue,
        suggestion: String.LocalizationValue
    ) -> Self {
        let message = String(localized: message)
        let suggestion = String(localized: suggestion)
        return Self(
            kind: kind,
            title: String(localized: title),
            message: suggestion.isEmpty ? message : "\(message)\n\n\(suggestion)"
        )
    }
}

struct SourceDraftCredentials: Sendable {
    let secret: String
    let accessCode: String?
    let headers: [SourceCustomHeader]
    var mediaServerLoader: MediaServerSource.RequestDataLoader?

    init(source: MusicSource, password: String, sshKey: String, accessCode: String, headers: [SourceCustomHeader]) {
        switch source.authType {
        case .none: secret = ""
        case .sshKey: secret = sshKey.trimmingCharacters(in: .whitespacesAndNewlines)
        default: secret = password
        }
        self.accessCode = source.type == .fnMusic && source.effectiveFnMusicConnectionMode == .fnConnect
            && !accessCode.isEmpty ? accessCode : nil
        self.headers = source.type.isSubsonicFamily ? headers : []
    }

    @MainActor
    func validate(_ source: MusicSource, using manager: SourceManager, allowsOpenListOTP: Bool) async throws {
        let connector = manager.draftConnector(for: source, credentials: self)
        do {
            try await SourceAuthAlert.$suppressesAlerts.withValue(true) {
                try await connector.connect()
            }
        } catch {
            await connector.disconnect()
            // OpenList 的验证码在选目录时输入。该流程会一直等到选完目录才真正添加。
            if allowsOpenListOTP, source.type == .openList, OpenListSessionStore.needsOneTimeCode(sourceID: source.id) {
                return
            }
            throw error
        }
        await connector.disconnect()
    }
}

@MainActor
@Observable
final class MediaServerSourceCreationTransaction {
    private let timeout: TimeInterval
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    @ObservationIgnored private var pendingSave: (@MainActor () -> Void)?
    @ObservationIgnored private var verified: VerifiedDraft?

    private(set) var isRunning = false
    private(set) var isTesting = false
    private(set) var testResult: ConnectionResult?
    private(set) var didCommit = false
    private(set) var failure: MediaServerSourceCreationFailure?

    init(timeout: TimeInterval = 15) {
        self.timeout = timeout
    }
}

extension MediaServerSourceCreationTransaction {
    typealias Preflight = @Sendable (MusicSource, String) async throws -> Void

    /// 仅当前表单存活期间使用。每次提交都会新建源，临时 ID 和展示设置不参与登录。
    private struct VerifiedDraft: Equatable {
        var source: MusicSource
        var secret: Data
        var accessCode: String?
        var headers: [SourceCustomHeader]
        var addressSignature: String

        init(_ source: MusicSource, _ secret: String, _ accessCode: String?, _ headers: [SourceCustomHeader], _ signature: String) {
            self.source = source
            self.source.id = ""
            self.source.name = ""
            self.source.modifiedAt = .distantPast
            self.source.readOnlyMode = nil
            self.source.excludedServerLibraryIDs = []
            self.secret = Data(secret.utf8)
            self.accessCode = accessCode
            self.headers = headers
            self.addressSignature = signature
        }
    }

    enum ConnectionResult: Equatable {
        case connected
        case failed(MediaServerSourceCreationFailure)
    }

    func hasVerifiedAddress(_ signature: String) -> Bool {
        testResult == .connected && verified?.addressSignature == signature
    }

    func invalidateTest() {
        verified = nil
        testResult = nil
    }

    func addressTestFailed() {
        testResult = .failed(.connection(URLError(.cannotConnectToHost)))
    }

    var canSaveAnyway: Bool { failure != nil && pendingSave != nil }

    func saveAnyway(after failureID: UUID) {
        guard failure?.id == failureID, let save = pendingSave, !isRunning, !didCommit else { return }
        clearFailure()
        save()
    }

    func submit(
        source: MusicSource,
        secret: String,
        gatewayCredential: FnConnectGatewayCredential? = nil,
        headers: [SourceCustomHeader] = [],
        accessCode: String? = nil,
        addressSignature: String = "",
        updateTestAddress: @escaping @MainActor (MusicSource) -> String = { _ in "" },
        validate: @escaping Preflight,
        testOnly: Bool = false,
        confirmedOffline: Bool = false,
        persistUnverified: (@MainActor (MusicSource) throws -> Void)? = nil,
        persistCredential: @escaping @MainActor (String, String) -> Bool,
        removeCredential: @escaping @MainActor (String) -> Bool,
        persistSource: @escaping @MainActor (MusicSource) throws -> Void,
        onCommit: @escaping @MainActor (MusicSource) -> Void
    ) {
        guard !isRunning, !didCommit else { return }

        generation &+= 1
        let requestGeneration = generation
        let timeout = timeout
        clearFailure()
        let reuse = !testOnly && gatewayCredential == nil && hasVerifiedAddress(addressSignature)
            && verified == VerifiedDraft(source, secret, accessCode, headers, addressSignature)
        invalidateTest()

        let commit: @MainActor (MusicSource, @MainActor (MusicSource) throws -> Void) -> Void = { [weak self] source, persist in
            guard let self, self.generation == requestGeneration, !self.didCommit else { return }
            self.isRunning = true
            defer { self.isRunning = false }
            guard persistCredential(source.id, secret) else {
                self.failure = .credentialPersistence(rollbackSucceeded: removeCredential(source.id))
                return
            }
            do {
                try persist(source)
            } catch {
                self.failure = .sourcePersistence(error, rollbackSucceeded: removeCredential(source.id))
                return
            }
            self.didCommit = true
            onCommit(source)
        }
        if confirmedOffline, !testOnly, let persistUnverified {
            commit(source, persistUnverified)
            return
        }
        if reuse {
            commit(source, persistSource)
            return
        }

        isRunning = true
        isTesting = testOnly
        task = Task { @MainActor [weak self] in
            do {
                let validated = try await FnConnectGatewayContext.$overrideCredential.withValue(gatewayCredential) {
                    try await FnConnectGatewayContext.$sourceID.withValue(source.id) {
                        // 超时后连接器可能仍在退出，不能让迟到的清理覆盖已保存的请求头。
                        if !headers.isEmpty { SourceCustomHeaders.register(source: source, headers: headers) }
                        defer {
                            if !headers.isEmpty { SourceCustomHeaderStore.shared.unregister(sourceID: source.id) }
                        }
                        return try await AsyncOperationTimeout.run(seconds: timeout) {
                            try await WebDAVDraftValidation.resolve(source) { try await validate($0, secret) }
                        }
                    }
                }
                guard let self, self.generation == requestGeneration, !Task.isCancelled else { return }
                self.task = nil
                self.isTesting = false
                if testOnly {
                    self.isRunning = false
                    let signature = validated.connectionConfiguration == source.connectionConfiguration
                        ? addressSignature : updateTestAddress(validated)
                    self.verified = VerifiedDraft(validated, secret, accessCode, headers, signature)
                    self.testResult = .connected
                } else {
                    commit(validated, persistSource)
                }
            } catch {
                guard let self, self.generation == requestGeneration else { return }
                self.task = nil
                self.isTesting = false
                self.isRunning = false
                guard !OperationCancellationPolicy.isCancellation(error) else { return }
                let reason = MediaServerSourceCreationFailure.connection(error, authType: source.authType)
                self.testResult = .failed(reason)
                guard !testOnly else { return }
                if let persistUnverified { self.pendingSave = { commit(source, persistUnverified) } }
                self.failure = reason
            }
        }
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
        isTesting = false
        isRunning = false
        invalidateTest()
        clearFailure()
    }

    func clearFailure() {
        pendingSave = nil
        failure = nil
    }
}
