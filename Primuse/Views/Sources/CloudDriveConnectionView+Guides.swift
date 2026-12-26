import SwiftUI
import os
import PrimuseKit

/// 云盘连接页里不碰页面状态的那部分:安装指引、授权中页面、OAuth 地址与配置、凭据读取。
extension CloudDriveConnectionView {
    /// 选择器回来、还没存下的一次 Google Drive 授权。
    struct PendingGoogleDriveAuthorization {
        let tokens: CloudTokenManager.Tokens
        let credentials: CloudTokenManager.AppCredentials
        let identity: GoogleDriveSource.AccountIdentity
        let loginIntent: CloudOAuthLoginIntent
        /// 这个整盘源里不在所选文件中的歌数与总数;nil 表示此刻数不出来。
        var outsideSongCount: Int?
        var totalSongCount: Int?

        var migrationMessage: String {
            guard let outsideSongCount, let totalSongCount else {
                return String(localized: "gdrive_migration_confirm_message_unknown")
            }
            return String(
                format: String(localized: "gdrive_migration_confirm_message_format"),
                outsideSongCount,
                totalSongCount
            )
        }
    }

    var googleDriveAccessChangeNotice: some View {
        GoogleDriveAccessChangeNotice()
            .frame(maxWidth: 430, alignment: .leading)
            .padding(.horizontal, 24)
    }

    /// 供全局认证失败弹窗与编辑页直接拉起的云盘「重新登录」弹框，自带所需环境对象与 macOS 尺寸。
    @MainActor
    static func reauthorizationSheet(for source: MusicSource) -> some View {
        let services = AppServices.shared
        let latest = services.sourcesStore.source(id: source.id) ?? source
        let onFilesPicked: (() -> Void)? = latest.type.usesExternalFilePicker ? {
            Task {
                await services.scanService.scanAfterPickedFilesChange(
                    sourceID: latest.id,
                    sourceManager: services.sourceManager,
                    library: services.musicLibrary,
                    sourceStore: services.sourcesStore,
                    scraperService: services.scraperService
                )
            }
        } : nil
        return CloudDriveConnectionView(
            source: latest,
            selectedDirectories: .constant(latest.scannedDirectories),
            requestReauthorization: true,
            onFilesPicked: onFilesPicked
        )
        .environment(services.sourceManager)
        .environment(services.sourcesStore)
        .environment(services.musicLibrary)
        .environment(services.themeService)
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 500, idealHeight: 560)
        #endif
    }

    var checkingView: some View {
        VStack(spacing: 20) {
            Spacer()
            ProgressView().scaleEffect(1.3)
            Text(String(localized: "cloud_oauth_checking"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    var authSubtitle: String {
        switch source.type {
        case .drime: return String(localized: "drime_auth_subtitle")
        case .pan115: return String(localized: "pan115_auth_subtitle")
        case .aliyunDrive: return String(localized: "auth_method")
        default: return String(localized: "cloud_oauth_browser_subtitle")
        }
    }

    struct AliyunLogin {
        var usesToken = false
        var token = ""
        var pending: CloudTokenManager.AliyunAuthorization?
    }

    var aliyunLoginView: some View {
        VStack(spacing: 12) {
            Picker("auth_method", selection: $aliyunLogin.usesToken) {
                Text("cloud_auth_button").tag(false)
                Text(verbatim: "Refresh Token").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 430)
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .disabled(isAuthorizing)
            .onChange(of: aliyunLogin.usesToken) { _, _ in errorMessage = "" }
            if aliyunLogin.usesToken {
                aliyunTokenForm
            } else if step == .needsSetup {
                setupGuideView
            } else {
                authPromptView
            }
        }
    }

    private var aliyunTokenForm: some View {
        let input = AliyunRefreshRequest(clientID: setupClientID, clientSecret: setupClientSecret,
                                          refreshToken: aliyunLogin.token)
        return ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "key.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.blue.gradient)
                VStack(spacing: 12) {
                    TextField("cloud_client_id_or_app_key", text: $setupClientID)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        #endif
                    RevealableSecureField(title: "Refresh Token", text: $aliyunLogin.token)
                    RevealableSecureField(title: "cloud_client_secret_optional", text: $setupClientSecret)
                }
                .textFieldStyle(.roundedBorder)
                .disabled(isAuthorizing)
                Button {
                    if let input { connectAliyun(input) }
                } label: {
                    if isAuthorizing { ProgressView() }
                    else { Label("connect", systemImage: "link.badge.plus").frame(maxWidth: 240) }
                }
                .buttonStyle(.borderedProminent)
                .prominentLabelOnAccent()
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(isAuthorizing || input == nil)
                if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: 430)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .task {
            let saved = await CloudTokenManager(sourceID: source.id).getAppCredentials()
            if setupClientID.isEmpty { setupClientID = saved?.clientId ?? currentSource.username ?? "" }
        }
    }

    private func connectAliyun(_ input: AliyunRefreshRequest) {
        guard !isAuthorizing else { return }
        isAuthorizing = true
        errorMessage = ""
        authorizationTask = Task {
            defer { isAuthorizing = false }
            do {
                let manager = CloudTokenManager(sourceID: source.id)
                let grant = try await manager.authorizeAliyun(input, pending: aliyunLogin.pending)
                try Task.checkCancellation()
                aliyunLogin.pending = grant
                let verified = try await grant.resolvingDrive()
                try Task.checkCancellation()
                aliyunLogin.pending = verified
                try sourceManager.credentialsWillChange(for: source.id)
                do {
                    try await manager.saveAliyunAuthorization(verified)
                    try sourceManager.credentialsDidChange(for: source.id)
                } catch {
                    sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
                    throw error
                }
                aliyunLogin.pending = nil
                aliyunLogin.token = ""
                setupClientSecret = ""
                try Task.checkCancellation()
                if let creationStage {
                    creationStage.draft.wrappedValue.username = input.clientID
                } else if currentSource.username != input.clientID {
                    sourcesStore.update(source.id) { $0.username = input.clientID }
                }
                await sourceManager.refreshConnector(for: source.id, force: true)
                await linkMountToCloudAccount()
                try await finishAuthorization()
            } catch {
                guard !Task.isCancelled, !OperationCancellationPolicy.isCancellation(error) else { return }
                errorMessage = (error as? CloudDriveError).map(credentialMessage) ?? error.localizedDescription
                if aliyunLogin.token.isEmpty { step = .failed }
            }
        }
    }

    /// 没有内置凭据、也还没填过自己客户端的网盘（如阿里云盘）：照指引申请好，客户端 ID / 密钥直接填在这一页。
    var setupGuideView: some View {
        ScrollView {
            VStack(spacing: 24) {
                Spacer().frame(height: 30)

                Image(systemName: "key.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.orange.gradient)

                VStack(spacing: 8) {
                    Text(String(localized: "cloud_setup_needs_creds_title"))
                        .font(.title3).fontWeight(.bold)
                    Text(String(localized: "cloud_setup_inline_desc"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }

                VStack(alignment: .leading, spacing: 12) {
                    guideStep(number: 1, text: platformGuideText)
                    guideStep(number: 2, text: String(localized: "cloud_setup_step_create_app"))
                }
                .padding(.horizontal, 30)

                VStack(spacing: 10) {
                    TextField("cloud_client_id_or_app_key", text: $setupClientID)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        #endif
                    RevealableSecureField(title: "cloud_client_secret_optional", text: $setupClientSecret)
                }
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 430)
                .padding(.horizontal, 30)

                Button {
                    saveSetupCredentials()
                } label: {
                    Label("next", systemImage: "arrow.right.circle")
                        .fontWeight(.semibold)
                        .frame(maxWidth: 240)
                }
                .buttonStyle(.borderedProminent)
                .prominentLabelOnAccent()
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(isAuthorizing || setupClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 430)
                }

                Spacer().frame(height: 40)
            }
        }
    }

    /// 存下自己的客户端：和原来编辑表单保存时同一个凭据事务（`applyEditedAppCredentials`，
    /// 已有源留空密钥时保留原来的），客户端 ID 写进源（新建时写进草稿，这时还没建连接器），再回到授权页。
    func saveSetupCredentials() {
        let clientID = setupClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty, !isAuthorizing else { return }
        isAuthorizing = true
        errorMessage = ""
        let manager = sourceManager, sourceID = source.id, secret = setupClientSecret
        let isNewSource = creationStage != nil
        Task {
            defer { isAuthorizing = false }
            let outcome = await CloudTokenManager(sourceID: sourceID).applyEditedAppCredentials(
                isEditing: !isNewSource,
                enteredClientID: clientID,
                enteredClientSecret: secret,
                willChange: { try manager.credentialsWillChange(for: sourceID) },
                didChange: { try manager.credentialsDidChange(for: sourceID) },
                markUncertain: { manager.credentialsChangeOutcomeUncertain(for: sourceID) }
            )
            guard outcome != .failed else {
                errorMessage = String(localized: "credential_save_failed_message")
                return
            }
            if let creationStage {
                creationStage.draft.wrappedValue.username = clientID
            } else if sourcesStore.source(id: sourceID)?.username != clientID {
                sourcesStore.update(sourceID) { $0.username = clientID }
            }
            setupClientSecret = ""
            plog("☁️ Own app credentials saved on the connection page type=\(source.type.rawValue) new=\(isNewSource)")
            checkStatus()
        }
    }

    var platformGuideText: String {
        switch source.type {
        case .baiduPan: return String(localized: "cloud_guide_baidu")
        case .aliyunDrive: return String(localized: "cloud_guide_aliyun")
        case .googleDrive: return String(localized: "cloud_guide_google")
        case .oneDrive: return String(localized: "cloud_guide_onedrive")
        case .dropbox: return String(localized: "cloud_guide_dropbox")
        case .pan115: return String(localized: "cloud_guide_pan115")
        case .pan123: return String(localized: "cloud_guide_pan123")
        case .guangya: return String(localized: "cloud_guide_guangya")
        case .pcloud: return String(localized: "cloud_guide_pcloud")
        default: return String(localized: "cloud_guide_default")
        }
    }

    func guideStep(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            #if os(macOS)
            // macOS 用 SF Symbol 数字圆,跟系统字号风格一致,颜色用 accent。
            Image(systemName: "\(number).circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 1)
            #else
            Text("\(number)")
                .font(.caption).fontWeight(.bold)
                .foregroundStyle(.textOnAccent)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.gradient)
                .clipShape(Circle())
            #endif
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }

    var googleDrivePermissionDisclosure: some View {
        Label {
            Text(String(localized: currentSource.usesGoogleDrivePersonalClient
                ? "gdrive_personal_disclosure" : "google_drive_file_access_disclosure"))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "externaldrive.fill.badge.checkmark")
                .foregroundStyle(Color.accentColor)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 430, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 24)
    }

    var cloudIcon: String {
        switch source.type {
        case .googleDrive: return "externaldrive.badge.icloud"
        case .oneDrive: return "cloud.fill"
        case .dropbox: return "shippingbox.fill"
        default: return "cloud.fill"
        }
    }

    var authorizingView: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 18)

            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                Image(systemName: cloudIcon)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 72, height: 72)

            VStack(spacing: 7) {
                Text(String(format: String(localized: "cloud_authorizing_title_format"), source.type.displayName))
                    .font(.title3.weight(.semibold))
                Text(String(localized: "cloud_authorizing_waiting"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "cloud_authorizing_steps"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                oauthStep(number: 1, text: String(format: String(localized: "cloud_authorizing_step1_format"), oauthProviderHost))
                oauthStep(number: 2, text: String(localized: "cloud_authorizing_step2"))
                oauthStep(number: 3, text: String(format: String(localized: "cloud_authorizing_step3_format"), oauthCallbackDisplay))
                oauthStep(number: 4, text: String(localized: "cloud_authorizing_step4"))
            }
            .padding(18)
            .frame(maxWidth: 430, alignment: .leading)
            .background(.quaternary.opacity(0.24), in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: 0.5)
            }

            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(String(format: String(localized: "cloud_authorizing_listening_format"), oauthBridgeDisplay))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(.quaternary.opacity(0.22), in: .capsule)

            Text(String(localized: "cloud_authorizing_hint"))
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Spacer(minLength: 18)
        }
        .padding(.horizontal, 34)
    }

    func oauthStep(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: "\(number).circle.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var oauthProviderHost: String {
        switch source.type {
        case .baiduPan: return "pan.baidu.com"
        case .aliyunDrive: return "open.aliyundrive.com"
        case .googleDrive: return "accounts.google.com"
        case .oneDrive: return "login.microsoftonline.com"
        case .dropbox: return "dropbox.com"
        case .pan115: return "115.com"
        case .pan123: return "123pan.com"
        case .guangya: return "guangyapan.com"
        case .pcloud: return "my.pcloud.com"
        default: return String(localized: "cloud_host_default")
        }
    }

    var oauthCallbackDisplay: String {
        switch source.type {
        case .baiduPan:
            BaiduPanSource.oauthConfig(clientId: "", clientSecret: nil).redirectURI
        case .aliyunDrive:
            AliyunDriveSource.oauthConfig(clientId: "", clientSecret: nil).redirectURI
        case .googleDrive:
            googlePersonalClientFlow.redirectDisplay ?? GoogleDriveSource.oauthConfig(clientId: "").redirectURI
        case .oneDrive:
            OneDriveSource.oauthConfig(clientId: "").redirectURI
        case .dropbox:
            DropboxSource.oauthConfig(clientId: "", clientSecret: nil).redirectURI
        case .pan115:
            U115Source.oauthConfig(clientId: "", clientSecret: nil).redirectURI
        case .pan123:
            Pan123Source.redirectURI
        case .guangya:
            GuangYaSource.redirectURI
        case .pcloud:
            PCloudSource.redirectURI
        default:
            "\(CloudOAuthConfig.callbackScheme)://callback"
        }
    }

    var oauthBridgeDisplay: String {
        #if os(macOS)
        "MacOAuthBridge.shared"
        #else
        "OAuth URL Scheme"
        #endif
    }

    func resolvedCredentials(using tokenManager: CloudTokenManager) async throws -> CloudTokenManager.AppCredentials? {
        // App-owned credentials must win over stale per-source values entered
        // before built-in support existed. This applies to both Baidu and 123.
        if source.type == .baiduPan || source.type == .pan123,
           let builtIn = BuiltInCloudCredentials.credentials(for: source.type) {
            return .init(clientId: builtIn.clientId, clientSecret: builtIn.clientSecret)
        }

        let hasCustomCredentials = source.type == .pan115 || !(source.username?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        if hasCustomCredentials {
            switch await tokenManager.lookupAppCredentials() {
            case .found(let creds) where !creds.clientId.isEmpty:
                return creds
            case .temporarilyUnavailable(let status):
                throw CloudDriveError.credentialTemporarilyUnavailable(status)
            case .failed(let status):
                throw CloudDriveError.credentialReadFailed(status)
            case .found, .notFound:
                break
            }
        }

        if let builtIn = BuiltInCloudCredentials.credentials(for: source.type) {
            return .init(clientId: builtIn.clientId, clientSecret: builtIn.clientSecret)
        }

        switch await tokenManager.lookupAppCredentials() {
        case .found(let creds) where !creds.clientId.isEmpty:
            return creds
        case .temporarilyUnavailable(let status):
            throw CloudDriveError.credentialTemporarilyUnavailable(status)
        case .failed(let status):
            throw CloudDriveError.credentialReadFailed(status)
        case .found, .notFound:
            return nil
        }
    }

    /// 整盘源里有多少首歌不在这次能看到的已授权文件里。nil 表示这个源没有歌、不用问;
    /// 数不出来(曲库还没装好、列不出已授权文件)时两项都是 nil,照样要问。
    /// 只按源流式遍历曲库目录,内存里只有已授权文件的 ID(上界是用户选的文件数)。
    static func legacySongImpact(
        sourceID: String,
        reader: LibraryCatalogReader?,
        preview: GoogleDriveSource
    ) async -> (outside: Int?, total: Int?)? {
        guard let reader else { return (nil, nil) }
        guard (try? await reader.containsSongs(sourceID: sourceID)) != false else { return nil }
        guard let authorized = try? await preview.authorizedFileIDs() else { return (nil, nil) }
        let counts = OSAllocatedUnfairLock(initialState: (outside: 0, total: 0))
        do {
            try await reader.visitSongIdentities(.source(sourceID)) { identity in
                let fileID = identity.filePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let isOutside = !authorized.contains(fileID)
                counts.withLock { state in
                    state.total += 1
                    if isOutside { state.outside += 1 }
                }
                return true
            }
        } catch {
            return (nil, nil)
        }
        let result = counts.withLock { $0 }
        return (outside: result.outside as Int?, total: result.total as Int?)
    }

    /// 授权没走完:写明原因,停在能重试的页面。只有弹框关掉、这次授权自己被取消了才不用写;别处重建连接时也会让正在做的请求
    /// 抛出取消错误,这时弹框还开着,不能什么都不做、留着它一直转圈。
    func showAuthorizationFailure(_ error: any Error) {
        guard !Task.isCancelled else { return }
        if case OAuthError.userCancelled = error {
            pmWithAnimation(.pageSwitch) { step = .readyToAuth }
        } else {
            errorMessage = (error as? CloudDriveError).map(credentialMessage) ?? error.localizedDescription
            pmWithAnimation(.pageSwitch) { step = .failed }
        }
    }

    func credentialMessage(for error: CloudDriveError) -> String {
        switch error {
        case .credentialTemporarilyUnavailable:
            return String(localized: "credential_temporarily_unavailable")
        case .credentialReadFailed:
            return String(localized: "credential_read_failed")
        default:
            return error.localizedDescription
        }
    }

    func oauthConfig(for type: MusicSourceType, clientId: String, clientSecret: String?) -> CloudOAuthConfig {
        switch type {
        case .baiduPan:
            return BaiduPanSource.oauthConfig(clientId: clientId, clientSecret: clientSecret)
        case .aliyunDrive:
            return AliyunDriveSource.oauthConfig(clientId: clientId, clientSecret: clientSecret)
        case .googleDrive:
            return GoogleDriveSource.oauthConfig(clientId: clientId)
        case .oneDrive:
            return OneDriveSource.oauthConfig(clientId: clientId)
        case .dropbox:
            return DropboxSource.oauthConfig(clientId: clientId, clientSecret: clientSecret)
        case .pan115:
            return U115Source.oauthConfig(clientId: clientId, clientSecret: clientSecret)
        case .pan123:
            return Pan123Source.oauthConfig(clientId: clientId, clientSecret: clientSecret)
        case .guangya:
            return GuangYaSource.oauthConfig(clientId: clientId)
        case .pcloud:
            return PCloudSource.oauthConfig(clientId: clientId)
        default:
            // Fallback — shouldn't happen
            return CloudOAuthConfig(
                provider: type,
                authURL: "", tokenURL: "",
                clientId: clientId, clientSecret: clientSecret,
                scopes: [], redirectURI: "\(CloudOAuthConfig.callbackScheme)://callback"
            )
        }
    }
}
