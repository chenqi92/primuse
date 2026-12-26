import SwiftUI
import PrimuseKit

/// 网盘的编辑页：和连接页同一个外壳。账号（重新登录，需要时自己的客户端 ID / 密钥）在上，
/// 每个源都有的名称、内容类型、通过 iCloud 同步放在最下面一组。
/// 状态、弹框、草稿和保存都还在 `AddSourceView` 里（保存仍走它的 `saveSource()`），这里只是布局。
struct CloudDriveManagePage: View {
    let source: MusicSource
    @Binding var name: String
    @Binding var clientID: String
    @Binding var clientSecret: String
    @Binding var syncsViaICloud: Bool
    @Binding var isReadOnly: Bool
    let contentType: SourceContentTypeModel
    let showsContentType: Bool
    let showsICloudSync: Bool
    let showsReadOnly: Bool
    /// 「重新登录」弹框开着没有；关上以后重读一次登录状态。
    let isReauthorizing: Bool
    let onSignInAgain: () -> Void
    let onCancel: () -> Void
    let onSave: () -> Void

    @State private var signInState: CloudDriveSourceFlowPolicy.SignInState?
    #if os(macOS)
    @Environment(ThemeService.self) private var theme
    #endif

    var body: some View {
        page
            .task(id: isReauthorizing) {
                guard !isReauthorizing else { return }
                signInState = await Self.loadSignInState(for: source)
            }
    }
}

extension CloudDriveManagePage {
    /// 要用户自己在开放平台申请客户端的类型。115 的 App ID、Drime 的令牌在连接页里各有各的填法。
    private var needsOwnCredentials: Bool {
        source.type != .pan115 && source.type != .drime && !BuiltInCloudCredentials.hasBuiltIn(for: source.type)
    }

    /// 填了还没保存的客户端 ID / 密钥：要先保存，「重新登录」才会用上，所以那时按钮不能点。
    /// 和库里最新的比：重新登录那一页也能存客户端 ID。
    private var hasUnsavedCredentials: Bool {
        CloudAppCredentialsEditPolicy.hasUnsavedChanges(
            savedClientID: (AppServices.shared.sourcesStore.source(id: source.id) ?? source).username,
            enteredClientID: clientID,
            enteredClientSecret: clientSecret
        )
    }

    private var statusText: String? {
        switch signInState {
        case .signedIn(let account?):
            return String(format: String(localized: "cloud_manage_signed_in_format"), account)
        case .signedIn(nil):
            return String(localized: "cloud_manage_signed_in")
        case .signedOut:
            return String(localized: "cloud_manage_signed_out")
        case nil:
            return nil
        }
    }

    private var headerDetail: String {
        CloudDriveSourceFlowPolicy.headerDetail(
            sourceName: source.name,
            typeName: source.type.displayName,
            statusText: statusText
        )
    }

    /// 钥匙串里有没有这份登录；Google Drive 的令牌附带账号邮箱。读不出来就不写状态。
    static func loadSignInState(for source: MusicSource) async -> CloudDriveSourceFlowPolicy.SignInState? {
        switch await CloudTokenManager(sourceID: source.id).lookupTokens() {
        case .found(let tokens):
            let hasToken = !tokens.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || tokens.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let email = source.type == .googleDrive ? tokens.extra?[GoogleDrivePickerPolicy.accountEmailExtraKey] : nil
            return CloudDriveSourceFlowPolicy.signInState(tokensPresent: hasToken, accountEmail: email)
        case .notFound:
            return CloudDriveSourceFlowPolicy.signInState(tokensPresent: false, accountEmail: nil)
        case .temporarilyUnavailable, .failed:
            return nil
        }
    }

    #if os(iOS)
    private var page: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        SourceTypeIcon(type: source.type, size: 56, glyph: .title2.weight(.medium), cornerRadius: 14)
                        if !headerDetail.isEmpty {
                            Text(verbatim: headerDetail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section {
                    if needsOwnCredentials {
                        TextField("cloud_client_id_or_app_key", text: $clientID)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        RevealableSecureField(title: "cloud_client_secret_optional", text: $clientSecret)
                    }
                    Button(action: onSignInAgain) {
                        Label("audio_station_sign_in", systemImage: "person.badge.key")
                    }
                    .disabled(needsOwnCredentials && hasUnsavedCredentials)
                } header: {
                    Text("Account")
                } footer: {
                    if needsOwnCredentials {
                        Text("cloud_manage_credentials_footer")
                    }
                }
                Section {
                    LabeledContent("source_name") {
                        TextField("", text: $name, prompt: Text(verbatim: source.type.displayName))
                            .multilineTextAlignment(.trailing)
                    }
                    if showsContentType, contentType.showsWholeRow {
                        SourceWholeContentPicker(model: contentType)
                        SourceOverrideResetRow(model: contentType)
                    }
                    if showsReadOnly {
                        SourceReadOnlyToggle(isOn: $isReadOnly)
                    }
                    if showsICloudSync {
                        SourceICloudSyncToggle(isOn: $syncsViaICloud)
                    }
                } header: {
                    Text("settings_title")
                } footer: {
                    if showsContentType {
                        SourceContentTypeFooter(model: contentType)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(source.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save", action: onSave)
                        .fontWeight(.semibold)
                }
            }
        }
    }
    #else
    private var page: some View {
        CloudDriveSheetChrome(title: source.name, subtitle: headerDetail) {
            SourceTypeIcon(type: source.type, size: 30, glyph: .system(size: 15, weight: .semibold), cornerRadius: 7, gradient: false)
        } content: {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    macCard("Account") {
                        if needsOwnCredentials {
                            macRow("cloud_client_id_or_app_key") {
                                TextField("", text: $clientID)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5))
                                    .multilineTextAlignment(.trailing)
                            }
                            macRow("cloud_client_secret") {
                                RevealableSecureField(title: "cloud_client_secret_optional", text: $clientSecret)
                                    .frame(maxWidth: 280)
                            }
                            macNote("cloud_manage_credentials_footer")
                        }
                        macRow("audio_station_sign_in") {
                            Button(action: onSignInAgain) {
                                Label("audio_station_sign_in", systemImage: "person.badge.key")
                            }
                            .buttonStyle(.bordered)
                            .disabled(needsOwnCredentials && hasUnsavedCredentials)
                        }
                    }
                    macCard("settings_title") {
                        macRow("source_name") {
                            TextField("", text: $name, prompt: Text(verbatim: source.type.displayName))
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .multilineTextAlignment(.trailing)
                        }
                        if showsContentType {
                            MacSourceContentTypeRows(model: contentType)
                        }
                        if showsReadOnly {
                            MacSourceReadOnlyRow(isOn: $isReadOnly)
                        }
                        if showsICloudSync {
                            MacSourceICloudSyncRow(isOn: $syncsViaICloud)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
        } actions: {
            CloudDriveSheetButton(title: "cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            CloudDriveSheetButton(title: "save", prominentTint: theme.uiAccentColor, action: onSave)
                .keyboardShortcut(.defaultAction)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 500, idealHeight: 560)
        .foregroundStyle(PMColor.text)
        .tint(theme.uiAccentColor)
    }

    /// 卡片和行的样子照 Mac 添加表单的 `macSection` / `macCustomRow` / `macInfoRow`。
    private func macCard<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.8)
                .textCase(.uppercase)
                .foregroundStyle(PMColor.textFaint)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pmCard(cornerRadius: 10, overOpaqueBackground: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func macRow<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(PMColor.text)
            Spacer(minLength: 20)
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private func macNote(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(PMColor.textFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(alignment: .top) {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
            }
    }
    #endif
}
