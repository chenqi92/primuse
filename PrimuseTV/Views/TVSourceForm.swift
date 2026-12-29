#if os(tvOS)
import Foundation
import PrimuseKit
import SMBKit

/// 表单的 Identifiable 载体:editing == nil 为新增(可带内网发现预填的 host/port/name)。
struct TVSourceForm: Identifiable {
    let id = UUID()
    var editing: MusicSource?
    var type: MusicSourceType
    var prefillHost: String? = nil
    var prefillPort: Int? = nil
    var prefillName: String? = nil
    var prefillUseSsl: Bool? = nil
    var prefillPalveniConnect: PalveniConnectBinding? = nil

    init(
        editing: MusicSource?,
        type: MusicSourceType,
        prefillHost: String? = nil,
        prefillPort: Int? = nil,
        prefillName: String? = nil,
        prefillUseSsl: Bool? = nil,
        prefillPalveniConnect: PalveniConnectBinding? = nil
    ) {
        self.editing = editing
        self.type = type
        self.prefillHost = prefillHost
        self.prefillPort = prefillPort
        self.prefillName = prefillName
        self.prefillUseSsl = prefillUseSsl
        self.prefillPalveniConnect = prefillPalveniConnect
    }

    init(prefill: PalveniConnectSourcePrefill) {
        self.init(
            editing: nil,
            type: prefill.sourceType,
            prefillName: prefill.name,
            prefillPalveniConnect: prefill.binding
        )
    }
}

/// 协议三态。「自动」不是一个取值,而是"不要写死" —— 交给候选规划去逐个试,
/// 这正是旧表单做不到的事:那里的 SSL 开关永远有一个确定答案。
enum TVSourceAddressTransportChoice: String, CaseIterable, Identifiable {
    case automatic
    case cleartext
    case secure

    var id: String { rawValue }

    var manualUseSsl: Bool? {
        switch self {
        case .automatic: return nil
        case .cleartext: return false
        case .secure: return true
        }
    }

    static func choice(forUseSsl useSsl: Bool?) -> TVSourceAddressTransportChoice {
        guard let useSsl else { return .automatic }
        return useSsl ? .secure : .cleartext
    }
}

/// 表单里的一行地址。地址串本身是主输入,端口与协议是它的高级选项。
struct TVSourceAddressRow: Identifiable, Equatable {
    let id: UUID
    var savedRoute: SourceConnectionCandidateKind?
    var address: String = ""
    /// 空字符串 = 自动。**绝不预填真实端口**:预填出来的值会在用户填了域名之后
    /// 继续生效,把 `https://emby.example.com` 连成 `:8096`。
    var portText: String = ""
    var transport: TVSourceAddressTransportChoice = .automatic
    var showsAdvancedOptions = false
    var treatDotlessTokenAsHostname = false

    var manualPort: Int? {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), (1...65_535).contains(value) else { return nil }
        return value
    }

    /// 端口框里写了东西却不是个能用的端口。留空是合法的(自动),写错不是。
    var hasInvalidManualPort: Bool {
        portText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && manualPort == nil
    }

    var draft: SourceAddressFormPolicy.AddressDraft {
        SourceAddressFormPolicy.AddressDraft(
            address: address,
            manualPort: manualPort,
            manualUseSsl: transport.manualUseSsl,
            treatDotlessTokenAsHostname: treatDotlessTokenAsHostname,
            savedRoute: savedRoute
        )
    }

    mutating func selectTransport(_ choice: TVSourceAddressTransportChoice, sourceType: MusicSourceType) {
        var updated = draft
        updated.selectTransport(choice.manualUseSsl, sourceType: sourceType)
        address = updated.address
        transport = choice
    }

    mutating func editAddress(_ value: String, sourceType: MusicSourceType) {
        var updated = draft
        updated.editAddress(value, sourceType: sourceType)
        address = updated.address
        transport = .choice(forUseSsl: updated.manualUseSsl)
    }

    /// 从一个已存的端点/标识回显。高级选项留在「自动」—— 端口与协议已经写进
    /// 地址串里了,再在下面重复一遍会让用户以为有两个地方要改。
    init(draft: SourceAddressFormPolicy.AddressDraft) {
        if case let .alternative(routeID) = draft.savedRoute {
            id = routeID
        } else {
            id = UUID()
        }
        savedRoute = draft.savedRoute
        address = draft.address
        portText = draft.manualPort.map(String.init) ?? ""
        transport = .choice(forUseSsl: draft.manualUseSsl)
        treatDotlessTokenAsHostname = draft.treatDotlessTokenAsHostname
    }

    init(address: String = "", id: UUID = UUID()) {
        self.id = id
        self.address = address
    }
}

/// 保留一份只在当前表单内有效的快照。名称、修改时间和刚取得的设备令牌不参与登录判断。
struct TVSourceDraftLogin: Equatable, Sendable {
    enum Result: Equatable, Sendable {
        case connected
        case corrected(SourceConnectionConfiguration)
        case needsTwoFactor
        case failed(String)
        case cancelled
    }

    private let source: MusicSource
    private let credential: SourceCredential

    init(source: MusicSource, password: String, accessCode: String) {
        var identity = source
        identity.name = ""
        identity.modifiedAt = .distantPast
        identity.deviceId = nil
        self.source = identity
        var credential = SourceCredential()
        if source.authType != .none {
            credential.username = source.username
            credential.password = password
            if source.authType == .apiKey { credential.token = password }
            if source.type == .fnMusic, source.effectiveFnMusicConnectionMode == .fnConnect, !accessCode.isEmpty {
                credential.extra[FnMusicAPIProtocol.fnConnectAccessCodeCredentialKey] = accessCode
            }
        }
        self.credential = credential
    }

    @MainActor
    func check() async -> Result {
        if source.type == .drime {
            let token = (credential.token ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let connector = DrimeSource(sourceID: source.id, tokenProvider: { token })
            do {
                try await AsyncOperationTimeout.run(seconds: 15) { try await connector.connect() }
                return .connected
            } catch {
                if OperationCancellationPolicy.isCancellation(error) { return .cancelled }
                return .failed(TVSourceErrorText.message(error: error))
            }
        }
        let scanner = TVSourceScanner()
        scanner.isTestingDraft = true
        return await Self.check(source: source) { candidate in
            await scanner.makeLister(source: candidate, credential: credential)
        }
    }

    static func check(
        source: MusicSource,
        makeLister: @escaping @Sendable (MusicSource) async -> (any TVDirectoryLister)?
    ) async -> Result {
        struct MissingCredential: Error {}
        do {
            let checked = try await AsyncOperationTimeout.run(seconds: 15) {
                try await WebDAVDraftValidation.resolve(source) { candidate in
                    guard let lister = await makeLister(candidate) else { throw MissingCredential() }
                    _ = try await lister.list("/")
                }
            }
            try Task.checkCancellation()
            if let config = checked.connectionConfiguration, config != source.connectionConfiguration {
                return .corrected(config)
            }
            return .connected
        } catch is MissingCredential {
            return .failed(PMString("ext.tv.test.missingCredential"))
        } catch {
            if OperationCancellationPolicy.isCancellation(error) { return .cancelled }
            if SourceFailureClassifier.requiresTwoFactor(error) { return .needsTwoFactor }
            switch error {
            case SourceError.authenticationFailed, SMBError.authenticationFailed,
                 FnMusicServiceError.authenticationFailed, AudiobookshelfServiceError.authenticationFailed,
                 DaoLiYuServiceError.authenticationFailed, TingReaderServiceError.authenticationFailed,
                 SongloftServiceError.authenticationFailed:
                return .failed(PMString("ext.tv.test.authFailed"))
            default:
                if (error as? FTPClientError)?.isAuthenticationFailure == true {
                    return .failed(PMString("ext.tv.test.authFailed"))
                }
                return .failed(TVSourceErrorText.message(error: error))
            }
        }
    }
}
#endif
