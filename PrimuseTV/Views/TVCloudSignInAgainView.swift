#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 长按网盘源「重新登录」。只做登录,不改音乐源这一行(不动修改时间、不回传音乐源快照),沿用原来的
/// sourceID,曲库、扫描目录、播放记录都不动。登录得到的令牌是这台电视自己的一条链
/// (`CloudCredentialOwnership`),优先于手机同步来的那份,不影响 iPhone、Mac 上的登录。
struct TVCloudSignInAgainView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: MusicSource

    private enum Stage: Equatable {
        case form
        case deviceAuth(clientID: String, clientSecret: String?)
        case companion
    }

    @State private var stage: Stage?
    @State private var method: CloudSignInAgainMethod?
    @State private var apiToken = ""
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var pan115Auth = TVPan115AuthState()
    @State private var saving = false
    @State private var saveFailed = false

    private var hasBuiltInClient: Bool { BuiltInCloudCredentials.hasBuiltIn(for: source.type) }
    private var effectivePan115Method: TVPan115AuthFormPolicy.Method {
        pan115Auth.effectiveMethod(
            isEditingSource: false,
            hasClientID: hasBuiltInClient || !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    /// 长按菜单里给不给「重新登录」:电视能自己连的网盘都给,只有用内置 client 直接换令牌的 123 云盘不需要。
    static func isOffered(for type: MusicSourceType) -> Bool {
        TVCloudConnectorFactory.supportedTypes.contains(type)
            && !(type == .pan123 && BuiltInCloudCredentials.hasBuiltIn(for: type))
    }

    static func method(for source: MusicSource, store: TVStore) -> CloudSignInAgainMethod? {
        guard TVCloudConnectorFactory.supportedTypes.contains(source.type) else { return nil }
        let stored = TVCredentialStore.credential(for: source, bundle: store.credentialBundle).clientID
        return CloudSignInAgainPolicy.method(
            for: source.type,
            usesCompanion: LANCloudAuthorizationLink.supportedProviders.contains(source.type),
            usesDeviceCode: CloudDeviceAuthSupport.providers.contains(source.type),
            hasBuiltInClient: BuiltInCloudCredentials.hasBuiltIn(for: source.type),
            hasStoredClient: stored?.isEmpty == false
        )
    }

    var body: some View {
        Group {
            switch stage {
            case .companion?:
                TVCloudCompanionAuthView(source: source) { mode in finish(googleDriveAccessMode: mode) }
            case .deviceAuth(let id, let secret)?:
                TVCloudAuthView(source: source, clientID: id, clientSecret: secret) { finish() }
            case .form?:
                form
            case nil:
                ZStack {
                    TVColor.bg.ignoresSafeArea()
                    ProgressView().tint(TVColor.brand)
                }
            }
        }
        .onAppear(perform: start)
        .alert(PMString("ext.tv.sources.saveFailed"), isPresented: $saveFailed) {
            Button(PMString("ext.tv.sources.ok"), role: .cancel) {}
        } message: {
            Text(PMString("ext.tv.sources.saveFailedBody"))
        }
    }

    private var form: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.45)
            TVColor.bg.opacity(0.38).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: PMString("ext.tv.sources.signInAgain") + " · " + source.name)
                        .tvFont(size: 36, weight: .bold, relativeTo: .title2)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(1)
                    Text(PMString("ext.tv.sources.signInAgainBody"))
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if method == .pan115 {
                    TVPan115AuthFieldsView(
                        state: $pan115Auth,
                        clientID: $clientID,
                        isEditing: false,
                        hasBuiltInClient: hasBuiltInClient,
                        autofocusFirstField: true
                    )
                    .disabled(saving || pan115Auth.isExchanging)
                } else if method == .apiToken {
                    TVFormField(label: PMString("ext.tv.sources.form.cloudAPIToken"), text: $apiToken, secure: true, autofocus: true)
                    Text(PMString("ext.tv.sources.form.cloudAPITokenHint"))
                        .tvFont(.meta).foregroundStyle(TVColor.textFaint)
                } else {
                    TVFormField(label: PMString("ext.tv.sources.form.cloudClientID"), text: $clientID, mono: true, autofocus: true)
                    if TVPan115AuthFormPolicy.requiresClientSecret(for: source.type) {
                        TVFormField(label: PMString("ext.tv.sources.form.cloudClientSecret"), text: $clientSecret, secure: true)
                    }
                    Text(PMString("ext.tv.sources.form.cloudClientHint"))
                        .tvFont(.meta).foregroundStyle(TVColor.textFaint)
                }
                HStack(spacing: 16) {
                    TVPillButton(
                        title: submitButtonTitle,
                        systemImage: submitUsesQRCode ? "qrcode" : "checkmark",
                        style: .solid
                    ) { submit() }
                    .disabled(!canSubmit || saving || pan115Auth.isExchanging)
                    TVPillButton(title: PMString("ext.tv.sources.cancel"), systemImage: "xmark") { dismiss() }
                }
                .focusSection()
            }
            .padding(48)
            .frame(width: 980, alignment: .leading)
            .tvPanel(radius: 28)
        }
        .onExitCommand { dismiss() }
    }

    private var submitUsesQRCode: Bool {
        if method == .pan115 { return effectivePan115Method == .qrCode }
        return method == .clientThenDeviceCode
    }

    private var submitButtonTitle: String {
        if submitUsesQRCode { return PMString("ext.tv.sources.form.cloudSignIn") }
        if method == .pan115 { return String(localized: "connect") }
        return PMString("ext.tv.sources.form.save")
    }

    private var canSubmit: Bool {
        func filled(_ value: String) -> Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if method == .pan115 {
            return TVPan115AuthFormPolicy.canSubmit(
                method: effectivePan115Method,
                isEditingSource: false,
                refreshToken: pan115Auth.refreshToken,
                appID: clientID,
                hasBuiltInClient: hasBuiltInClient
            )
        }
        if method == .apiToken { return filled(apiToken) }
        guard filled(clientID) else { return false }
        return !TVPan115AuthFormPolicy.requiresClientSecret(for: source.type) || filled(clientSecret)
    }

    private func start() {
        guard stage == nil else { return }
        method = Self.method(for: source, store: store)
        switch method {
        case .companion?:
            stage = .companion
        case .pan115?:
            let stored = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
            clientID = BuiltInCloudCredentials.credentials(for: .pan115)?.clientId ?? stored.clientID ?? ""
            stage = .form
        case .deviceCode?:
            let stored = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
            if let builtIn = BuiltInCloudCredentials.credentials(for: source.type) {
                stage = .deviceAuth(clientID: builtIn.clientId, clientSecret: builtIn.clientSecret)
            } else if let id = stored.clientID, !id.isEmpty {
                stage = .deviceAuth(clientID: id, clientSecret: stored.clientSecret)
            } else {
                stage = .form
            }
        case .clientThenDeviceCode?, .apiToken?, .clientCredentials?:
            stage = .form
        case nil:
            dismiss()
        }
    }

    private func submit() {
        saving = true
        Task { @MainActor in
            if method == .pan115, effectivePan115Method == .refreshToken {
                let ok = await TVPan115AuthRunner.exchangeAndPersist(sourceID: source.id, state: $pan115Auth)
                saving = false
                if ok { finish() }
                return
            }
            let client = await TVCloudConnectorFactory.stageCredentials(
                sourceID: source.id,
                type: source.type,
                apiToken: apiToken,
                clientID: clientID,
                clientSecret: clientSecret
            )
            saving = false
            if submitUsesQRCode {
                guard let client else {
                    saveFailed = true
                    return
                }
                stage = .deviceAuth(clientID: client.id, clientSecret: client.secret)
            } else {
                finish()
            }
        }
    }

    private func finish(googleDriveAccessMode: GoogleDrivePickerPolicy.AccessMode? = nil) {
        store.didSignInAgainOnThisTV(sourceID: source.id, googleDriveAccessMode: googleDriveAccessMode)
        dismiss()
    }
}
#endif
