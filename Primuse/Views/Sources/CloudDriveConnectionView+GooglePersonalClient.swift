import SwiftUI
import PrimuseKit

/// Google Drive 用自己的 Google Cloud 凭据连接(#585)的那一页状态:说明页开着没有,关上以后要做什么。
/// 登录要等说明页完全收起再开系统登录页,两个页面不能同时出场。
struct GooglePersonalClientFlowState {
    enum Action: Equatable {
        case connect(GooglePersonalClientRequest)
        case switchToStandard
    }

    var isPresented = false
    var pendingAction: Action?
    /// 正在用自己的客户端登录时的回跳地址,登录等待页上照实写出来。
    var redirectDisplay: String?
}

/// Google Drive 的两种连接方式:标准方式在 Google 选择器里挑文件;用自己的凭据(#585)授权整盘(可写或只读),
/// 授权完和别的网盘一样进选目录。
extension CloudDriveConnectionView {
    /// 存储里最新的这个源:授权途中访问方式会变,`source` 是打开这一页时的样子。新建时是还没落库的草稿。
    var currentSource: MusicSource {
        creationStage?.draft.wrappedValue ?? sourcesStore.source(id: source.id) ?? source
    }

    /// 向 SourceManager 要连接器时用的源。新建时是草稿，每次盖一个新的修改时间：草稿不在库里，凭据一改，
    /// 连接器就一直等库里那一行来校验；新的修改时间让它认这份草稿是最新的（库里的源由 `update` 盖时间，同一个道理）。
    /// 这样同一个草稿重试授权、重新填令牌也连得上。已有源照旧用 `source`。
    var connectorSource: MusicSource {
        guard creationStage != nil else { return source }
        var draft = currentSource
        draft.modifiedAt = Date()
        return draft
    }

    private static var signsInOnMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    /// 授权按钮:用自己的凭据的源重新登录还用那个客户端、写回照上次授权的选;存着的客户端读不到,
    /// 或者是另一类设备用的(Mac 的桌面应用客户端到了 iPhone 上),就请用户在说明页再填一次。其余走选择器。
    func startGoogleDriveAuthorization(loginIntent: CloudOAuthLoginIntent) {
        guard currentSource.usesGoogleDrivePersonalClient else {
            startGoogleDrivePicker(loginIntent: loginIntent)
            return
        }
        Task {
            if let request = await storedPersonalClientRequest() {
                startGooglePersonalAuthorization(request, loginIntent: loginIntent)
            } else {
                googlePersonalClientFlow.isPresented = true
            }
        }
    }

    /// 授权页按钮下面的一行入口。
    @ViewBuilder
    var googleDrivePersonalClientEntry: some View {
        if source.type == .googleDrive {
            Button {
                googlePersonalClientFlow.isPresented = true
            } label: {
                Label("gdrive_personal_entry", systemImage: "key.horizontal")
                    .font(.footnote.weight(.medium))
            }
            .buttonStyle(.borderless)
            .disabled(isAuthorizing)
            .sheet(isPresented: $googlePersonalClientFlow.isPresented, onDismiss: runPendingGooglePersonalClientAction) {
                GoogleDrivePersonalClientSheet(
                    credentialsSourceID: source.id,
                    isUsingPersonalClient: currentSource.usesGoogleDrivePersonalClient
                ) { action in
                    googlePersonalClientFlow.pendingAction = action
                }
            }
        }
    }

    private func runPendingGooglePersonalClientAction() {
        guard let action = googlePersonalClientFlow.pendingAction else { return }
        googlePersonalClientFlow.pendingAction = nil
        switch action {
        case .connect(let request):
            startGooglePersonalAuthorization(request, loginIntent: .standard)
        case .switchToStandard:
            startGoogleDrivePicker(loginIntent: .standard)
        }
    }

    /// 源上存的用户自己的客户端,而且是这类设备能用来登录的那种;写回开关照现有令牌的权限。
    private func storedPersonalClientRequest() async -> GooglePersonalClientRequest? {
        let manager = CloudTokenManager(sourceID: source.id)
        guard case .found(let credentials) = await manager.lookupAppCredentials(),
              GoogleDrivePersonalClientPolicy.isPersonalClient(
                  credentials.clientId,
                  builtInClientID: BuiltInCloudCredentials.credentials(for: .googleDrive)?.clientId
              ),
              GoogleDrivePersonalClientPolicy.canSignIn(withClientSecret: credentials.clientSecret, onMac: Self.signsInOnMac),
              let clientID = GoogleDrivePersonalClientPolicy.normalizedClientID(credentials.clientId) else { return nil }
        var allowsWriting = true
        if case .found(let tokens) = await manager.lookupTokens() {
            allowsWriting = GoogleDrivePersonalClientPolicy.grantsWriting(tokenExtra: tokens.extra)
        }
        return .init(clientID: clientID, clientSecret: credentials.clientSecret, allowsWriting: allowsWriting)
    }

    /// 用自己的客户端登录。浏览器回来之前什么都不写;回来没给读文件的权限也不写,请用户重新登录。
    /// iPhone、iPad 走系统登录页、回跳到客户端 ID 的反转 scheme;Mac 在默认浏览器里登录、回跳到本机回环端口。
    func startGooglePersonalAuthorization(_ request: GooglePersonalClientRequest, loginIntent: CloudOAuthLoginIntent) {
        guard !isAuthorizing else { return }
        #if os(iOS)
        guard let config = GoogleDriveSource.personalOAuthConfig(
            clientId: request.clientID, allowsWriting: request.allowsWriting
        ) else { return }
        googlePersonalClientFlow.redirectDisplay = config.redirectURI
        #else
        guard request.clientSecret?.isEmpty == false else { return }
        googlePersonalClientFlow.redirectDisplay = "http://127.0.0.1"
        #endif
        isAuthorizing = true
        pmWithAnimation(.pageSwitch) { step = .authorizing }
        errorMessage = ""

        authorizationTask = Task {
            defer {
                isAuthorizing = false
                googlePersonalClientFlow.redirectDisplay = nil
            }
            do {
                plog("☁️ OAuth starting type=googleDrive personal client sourceID=\(source.id) writes=\(request.allowsWriting) intent=\(String(describing: loginIntent))")
                #if os(iOS)
                let tokens = try await OAuthService.shared.authorize(config: config, loginIntent: loginIntent)
                #else
                let tokens = try await OAuthService.shared.authorizeViaLoopback(loginIntent: loginIntent) { port in
                    GoogleDriveSource.personalDesktopOAuthConfig(
                        clientId: request.clientID,
                        clientSecret: request.clientSecret ?? "",
                        allowsWriting: request.allowsWriting,
                        redirectURI: GoogleDrivePersonalClientPolicy.loopbackRedirectURI(port: port)
                    )
                }
                #endif
                try Task.checkCancellation()
                guard GoogleDrivePersonalClientPolicy.grantsFolderAccess(tokenExtra: tokens.extra) else {
                    plog("☁️ Google Drive personal client returned without Drive access; nothing is changed")
                    errorMessage = String(localized: "gdrive_personal_scope_missing")
                    pmWithAnimation(.pageSwitch) { step = .readyToAuth }
                    return
                }
                let preview = GoogleDriveSource(
                    sourceID: source.id,
                    tokenProvider: { tokens.accessToken },
                    storedAccessMode: .personalClient,
                    tokenExtraProvider: { tokens.extra }
                )
                let identity = try await preview.accountIdentity()
                try await commitGooglePersonalAuthorization(
                    tokens: tokens,
                    credentials: .init(clientId: request.clientID, clientSecret: request.clientSecret),
                    identity: identity,
                    loginIntent: loginIntent
                )
            } catch {
                // 停回授权页、错误写在按钮下面:失败页的「重试」走的是标准方式的选择器。
                if !OperationCancellationPolicy.isCancellation(error) {
                    if case OAuthError.userCancelled = error {} else { errorMessage = error.localizedDescription }
                }
                pmWithAnimation(.pageSwitch) { step = .readyToAuth }
            }
        }
    }

    /// 存下令牌与客户端,再把访问方式和账号一次写进源。从标准方式切过来时扫描范围清空,
    /// 接着进选目录;没选之前不扫,原来的歌也都留着。
    private func commitGooglePersonalAuthorization(
        tokens incomingTokens: CloudTokenManager.Tokens,
        credentials: CloudTokenManager.AppCredentials,
        identity: GoogleDriveSource.AccountIdentity,
        loginIntent: CloudOAuthLoginIntent
    ) async throws {
        let tokenManager = CloudTokenManager(sourceID: source.id)
        let existingExtra: [String: String]?
        switch await tokenManager.lookupTokens() {
        case .found(let stored): existingExtra = stored.extra
        case .notFound: existingExtra = nil
        case .temporarilyUnavailable(let status): throw CloudDriveError.credentialTemporarilyUnavailable(status)
        case .failed(let status): throw CloudDriveError.credentialReadFailed(status)
        }
        let current = currentSource
        let isExplicitSwitch = loginIntent == .differentAccount
        let storedEmail = existingExtra?[GoogleDrivePickerPolicy.accountEmailExtraKey]
        let accountChanged = isExplicitSwitch
            || GoogleDrivePickerPolicy.accountDiffers(storedEmail: storedEmail, incomingEmail: identity.email)
        var incoming = incomingTokens.extra ?? [:]
        if let email = identity.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            incoming[GoogleDrivePickerPolicy.accountEmailExtraKey] = email
        }
        var tokens = incomingTokens
        tokens.extra = GoogleDrivePickerPolicy.mergedTokenExtra(
            existing: existingExtra,
            incoming: incoming,
            replacingAccount: accountChanged
        )

        try sourceManager.credentialsWillChange(for: source.id)
        guard await tokenManager.saveAppCredentials(credentials) else {
            sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
            throw OAuthError.tokenExchangeFailed(String(localized: "credential_save_failed_message"))
        }
        guard await tokenManager.saveTokens(tokens) else {
            do {
                try sourceManager.credentialsDidChange(for: source.id)
            } catch {
                sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
            }
            throw OAuthError.tokenExchangeFailed(String(localized: "cloud_err_token_save_failed"))
        }
        do {
            try sourceManager.credentialsDidChange(for: source.id)
        } catch {
            sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
            throw error
        }

        let accountID: String
        switch GoogleDrivePickerPolicy.accountLink(
            existingAccountID: current.cloudAccountID,
            storedEmail: storedEmail,
            incomingEmail: identity.email,
            isExplicitAccountSwitch: isExplicitSwitch
        ) {
        case .keepExisting(let existingID):
            accountID = existingID
        case .adoptIncoming:
            let account = sourcesStore.account(provider: .googleDrive, accountUID: identity.uid) ?? CloudAccount(
                id: CloudAccount.deriveID(provider: .googleDrive, accountUID: identity.uid),
                provider: .googleDrive,
                accountUID: identity.uid,
                createdAt: Date()
            )
            if let creationStage { creationStage.account.wrappedValue = account } else { sourcesStore.upsertAccount(account) }
            accountID = account.id
        }
        let switchedFromPicker = !current.usesGoogleDrivePersonalClient
        if let creationStage {
            // 新建：访问方式不在作用域指纹里，先写进草稿，接着照常选目录；账号落库时再写。
            creationStage.draft.wrappedValue.googleDriveAccessMode = .personalClient
        } else {
            sourcesStore.update(source.id) { updated in
                updated.googleDriveAccessMode = .personalClient
                updated.cloudAccountID = accountID
                if switchedFromPicker {
                    updated.extraConfig = MusicSource.encodeScannedDirectories([], into: updated.extraConfig, type: updated.type)
                }
            }
        }
        plog("☁️ Google Drive personal client connected: mount=\(source.id) account=\(accountID) accountChanged=\(accountChanged) switchedFromPicker=\(switchedFromPicker)")

        await sourceManager.refreshConnector(for: source.id, force: true)
        try await finishAuthorization()
    }
}
