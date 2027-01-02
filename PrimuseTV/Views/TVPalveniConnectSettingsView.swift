#if os(tvOS)
import PalveniConnect
import PrimuseKit
import SwiftUI

/// Apple TV 的「Palveni Connect」设置页。Apple TV 自己登录、自己注册成一台设备:控制端地址、登录(默认控制端上
/// 是「开启远程访问」,账号密码收在下面一行里;自建控制端只有账号密码)、账号与数据中转额度、节点列表、加节点、
/// 这台设备的名字,以及一键开启的同意(第一次开启前弹出,同意过之后可以查看、撤回)。
struct TVPalveniConnectSettingsView: View {
    private struct PendingServicePick: Identifiable {
        let node: ConnectNode
        let item: ConnectService
        let candidates: [MusicSourceType]
        var id: String { "\(node.id)/\(item.id)" }
    }

    var onAddSource: ((PalveniConnectSourcePrefill) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicIntelligenceService.self) private var intelligence

    @State private var serverText = ""
    @State private var serverError: String?
    @State private var username = ""
    @State private var password = ""
    @State private var showsPasswordSignIn = false
    @State private var nodeCode = ""
    @State private var deviceNameText = ""
    @State private var confirmsSignOut = false
    @State private var confirmsDeleteAccount = false
    @State private var pendingServicePick: PendingServicePick?
    /// 一键开启、关联之前的同意页;同意过之后点开是说明页,可以撤回。
    @State private var consentRequest: TVPalveniConnectConsentRequest?

    private var service: PalveniConnectService { .shared }

    private var familyButton: some View {
        PalveniFamilyButton(
            official: service.usesDefaultServer,
            session: { try service.familySession() },
            refresh: { await service.refreshNodes() }
        )
        .disabled(service.isBusy)
    }

    static var summary: String {
        let service = PalveniConnectService.shared
        if let name = service.username { return name }
        return String(localized: service.isConfigured ? "palveni_connect_signed_out" : "palveni_connect_not_configured")
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    HStack(alignment: .top, spacing: 40) {
                        VStack(alignment: .leading, spacing: 24) {
                            serverSection
                            if service.isConfigured {
                                accountSection
                                if service.isSignedIn {
                                    nodesSection
                                    familyButton
                                    addNodeSection
                                }
                                deviceSection
                                if service.usesDefaultServer, service.hasRemoteAccessConsent {
                                    consentSection
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        sideNotes
                            .frame(width: 440, alignment: .leading)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
            }
        }
        .foregroundStyle(TVColor.text)
        .onExitCommand { dismiss() }
        .task {
            serverText = service.serverOverride
            deviceNameText = service.deviceName
            service.start()
            if service.isSignedIn { await service.refreshAccount() }
        }
        .confirmationDialog(
            String(localized: "palveni_connect_sign_out_confirm"),
            isPresented: $confirmsSignOut,
            titleVisibility: .visible
        ) {
            Button(String(localized: "palveni_connect_sign_out"), role: .destructive) {
                Task { await service.signOut() }
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            String(localized: "palveni_connect_delete_account_confirm_title"),
            isPresented: $confirmsDeleteAccount,
            titleVisibility: .visible
        ) {
            Button(String(localized: "palveni_connect_delete_account"), role: .destructive) {
                Task { _ = await service.deleteAccount() }
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "palveni_connect_delete_account_confirm_message"))
        }
        .fullScreenCover(item: $consentRequest) { request in
            TVPalveniConnectConsentScreen(request: request)
        }
        .confirmationDialog(
            String(localized: "select_source_type"),
            isPresented: Binding(
                get: { pendingServicePick != nil },
                set: { if !$0 { pendingServicePick = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingServicePick
        ) { pick in
            ForEach(pick.candidates, id: \.self) { type in
                Button(type.displayName) {
                    pendingServicePick = nil
                    finishAdding(pick.item, on: pick.node, as: type)
                }
            }
            Button(String(localized: "cancel"), role: .cancel) { pendingServicePick = nil }
        }
        .accessibilityIdentifier("tv.palveniConnect.settings")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 24) {
            Text(String(localized: "palveni_connect_title")).tvFont(.pageTitle)
            Spacer(minLength: 0)
            TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
        }
        .focusSection()
        .padding(.bottom, 28)
    }

    private var serverSection: some View {
        TVAISection(title: String(localized: "palveni_connect_server_section")) {
            VStack(alignment: .leading, spacing: 16) {
                TVTextFieldBox {
                    TextField(PalveniConnectService.bundledControlURL ?? "connect.example.com", text: $serverText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                HStack(spacing: 18) {
                    TVPillButton(title: String(localized: "palveni_connect_server_save"), systemImage: "checkmark") {
                        let text = serverText
                        Task {
                            serverError = await service.setServerAddress(text)
                            if serverError == nil { serverText = service.serverOverride }
                        }
                    }
                    .disabled(serverText.trimmingCharacters(in: .whitespacesAndNewlines) == service.serverOverride)
                    if let serverError {
                        Text(verbatim: serverError).tvFont(.meta, weight: .medium).foregroundStyle(TVColor.bad)
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
        }
    }

    @ViewBuilder
    private var accountSection: some View {
        TVAISection(title: String(localized: "palveni_connect_account_section")) {
            if let name = service.username {
                TVAINoteRow(icon: "person.crop.circle", tint: TVColor.text, text: name)
                TVAIDivider()
                TVAINoteRow(icon: "arrow.triangle.branch", tint: TVColor.textMuted, text: dataRelayText)
                TVAIDivider()
                if service.dataRelay == false {
                    // 电视打不开网页:和音乐源页的入口一样,开源仓库的地址直接写在说明下面。
                    TVAINoteRow(
                        icon: "server.rack",
                        tint: TVColor.textMuted,
                        text: String(localized: "palveni_connect_data_relay_self_host")
                            + "\n" + TVPalveniConnectSourcesLabel.repository
                    )
                    TVAIDivider()
                }
                oneTapLinkRow
                TVAIActionRow(
                    icon: "rectangle.portrait.and.arrow.right",
                    title: String(localized: "palveni_connect_sign_out"),
                    tint: TVColor.bad,
                    isEnabled: !service.isBusy
                ) { confirmsSignOut = true }
                TVAIDivider()
                TVAIActionRow(
                    icon: "trash",
                    title: String(localized: "palveni_connect_delete_account"),
                    tint: TVColor.bad,
                    isEnabled: !service.isBusy
                ) { confirmsDeleteAccount = true }
            } else {
                signInRows
            }
            if let error = service.lastError {
                TVAIDivider()
                TVAINoteRow(icon: "exclamationmark.triangle", tint: TVColor.warn, text: error)
            }
        }
    }

    /// 没登录时的登录表单,规则和 iPhone、Mac 一样(见 `PalveniConnectSignInOptions`):默认控制端上「开启远程访问」
    /// 是主按钮,账号密码收在下面一行里按一下才展开;自建控制端直接是账号密码,上面写账号找谁要。
    @ViewBuilder
    private var signInRows: some View {
        let options = service.signInOptions
        let note = String(localized: String.LocalizationValue(options.note.localizationKey))
        if options.offersPrimuseAI {
            remoteAccessRow(
                caption: note,
                caveat: options.primuseAICaveat.map { String(localized: String.LocalizationValue($0.localizationKey)) }
            )
        } else {
            TVAINoteRow(icon: "info.circle", tint: TVColor.textMuted, text: note)
        }
        TVAIDivider()
        if options.collapsesPassword {
            TVAIActionRow(
                icon: "person.badge.key",
                title: String(localized: "palveni_connect_sign_in_password_existing"),
                trailing: showsPasswordSignIn ? "chevron.up" : "chevron.down"
            ) { showsPasswordSignIn.toggle() }
            if showsPasswordSignIn {
                TVAIDivider()
                passwordSignInFields
            }
        } else {
            passwordSignInFields
        }
    }

    /// 「开启远程访问」:第一次按(或撤回同意之后)先弹同意页,同意了再开启。
    private func remoteAccessRow(caption: String, caveat: String?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            TVPillButton(
                title: String(localized: "palveni_connect_enable_remote_access"),
                systemImage: TVPalveniConnectConsentScreen.systemImage,
                style: .solid
            ) {
                let relay = intelligence.primuseRelayClient
                afterConsent { Task { _ = await PalveniConnectService.shared.signInWithPrimuseAI(using: relay) } }
            }
            .disabled(service.isBusy)
            Text(caption)
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            if let caveat {
                Text(caveat)
                    .tvFont(.meta)
                    .foregroundStyle(TVColor.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
    }

    /// 同意过就当场做 `action`;没同意过先弹同意页,点了同意再做。
    private func afterConsent(_ action: @escaping @MainActor () -> Void) {
        if service.hasRemoteAccessConsent {
            action()
        } else {
            consentRequest = TVPalveniConnectConsentRequest(onAgree: action)
        }
    }

    private var passwordSignInFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            TVTextFieldBox {
                TextField(String(localized: "palveni_connect_username"), text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            TVTextFieldBox {
                SecureField(String(localized: "palveni_connect_password"), text: $password)
            }
            TVPillButton(title: String(localized: "palveni_connect_sign_in"), systemImage: "person.badge.key") {
                let name = username
                let secret = password
                Task {
                    if await service.signIn(username: name, password: secret) { password = "" }
                }
            }
            .disabled(service.isBusy || username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
    }

    /// 登录着时「让一键开启也进入这个账号」:只给默认控制端上还没关联的账号(用账号密码或以前用 palveni.com 账号
    /// 登录的),和 iPhone、Mac 一样;一键开启建的账号本来就是它,不显示。
    @ViewBuilder
    private var oneTapLinkRow: some View {
        if service.offersOneTapLink {
            TVAIActionRow(
                icon: "link",
                title: String(localized: service.isLinking(PalveniConnectService.primuseAIProvider)
                    ? "palveni_connect_linking" : "palveni_connect_link_remote_access"),
                subtitle: String(localized: "palveni_connect_link_remote_access_footer"),
                isEnabled: !service.isBusy
            ) {
                let relay = intelligence.primuseRelayClient
                afterConsent { Task { _ = await PalveniConnectService.shared.linkPrimuseAI(using: relay) } }
            }
            TVAIDivider()
        }
    }

    /// 一键开启的同意:按一下是说明页,可以撤回。撤回只是不再一键开启,不退出登录。
    private var consentSection: some View {
        TVAISection(title: String(localized: "palveni_connect_consent_row")) {
            TVAIActionRow(
                icon: "checkmark.shield",
                title: String(localized: "palveni_connect_consent_review"),
                value: String(localized: "palveni_connect_consent_given")
            ) { consentRequest = TVPalveniConnectConsentRequest() }
            TVAIDivider()
            TVAINoteRow(
                icon: "info.circle",
                tint: TVColor.textMuted,
                text: String(localized: "palveni_connect_consent_row_footer")
            )
        }
    }

    private var nodesSection: some View {
        TVAISection(title: String(localized: "palveni_connect_nodes_section")) {
            if service.nodes.isEmpty {
                TVAINoteRow(
                    icon: "externaldrive.badge.questionmark",
                    tint: TVColor.textMuted,
                    text: String(localized: service.isLoadingNodes ? "palveni_connect_nodes_loading" : "palveni_connect_nodes_empty")
                )
            }
            ForEach(Array(service.nodes.enumerated()), id: \.element.id) { index, node in
                if index > 0 { TVAIDivider() }
                TVAINoteRow(
                    icon: node.online ? "checkmark.circle.fill" : "moon.zzz",
                    tint: node.online ? TVColor.ok : TVColor.textMuted,
                    text: nodeLine(node)
                )
                if onAddSource != nil {
                    let compatible = node.services.compactMap { item -> (ConnectService, [MusicSourceType])? in
                        let candidates = PalveniConnectServiceKindPolicy.candidateTypes(
                            serviceID: item.id,
                            serviceName: item.name,
                            kind: item.kind,
                            among: TVStore.addableTypes
                        )
                        return candidates.isEmpty ? nil : (item, candidates)
                    }
                    if compatible.isEmpty {
                        TVAIDivider()
                        TVAINoteRow(
                            icon: "info.circle",
                            tint: TVColor.textMuted,
                            text: String(localized: "palveni_connect_source_no_matching_services")
                        )
                    } else {
                        ForEach(compatible, id: \.0.id) { item, candidates in
                            TVAIDivider()
                            TVAIActionRow(
                                icon: "plus.circle.fill",
                                title: item.name.isEmpty ? item.id : item.name,
                                subtitle: item.kind,
                                value: String(localized: "add_source"),
                                isEnabled: service.controlURL != nil
                            ) {
                                if candidates.count == 1, let only = candidates.first {
                                    finishAdding(item, on: node, as: only)
                                } else {
                                    pendingServicePick = PendingServicePick(node: node, item: item, candidates: candidates)
                                }
                            }
                        }
                    }
                }
            }
            TVAIDivider()
            TVAIActionRow(
                icon: "arrow.clockwise",
                title: String(localized: "palveni_connect_nodes_refresh"),
                isEnabled: !service.isLoadingNodes
            ) { Task { await service.refreshNodesRetryingDirectPaths() } }
        }
    }

    private var addNodeSection: some View {
        TVAISection(title: String(localized: "palveni_connect_add_node_section")) {
            // 加入密钥在前(推荐):它只属于这个账号,猜不到;代码在同一网络之外要输完整的 16 位。
            VStack(alignment: .leading, spacing: 16) {
                TVPillButton(title: String(localized: "palveni_connect_enroll_key_create"), systemImage: "key") {
                    Task { await service.createEnrollKey() }
                }
                .disabled(service.isBusy)
                if let key = service.enrollKey {
                    Text(verbatim: key.key).tvFont(.cardTitle, weight: .bold).monospaced()
                    Text(verbatim: expiryText(key)).tvFont(.meta).foregroundStyle(TVColor.textFaint)
                }
                TVTextFieldBox(mono: true) {
                    TextField(String(localized: "palveni_connect_add_node_code"), text: $nodeCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }
                TVPillButton(title: String(localized: "palveni_connect_add_node_action"), systemImage: "plus") {
                    let code = nodeCode
                    Task { if await service.approveNode(code: code) { nodeCode = "" } }
                }
                .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
        }
    }

    private var deviceSection: some View {
        TVAISection(title: String(localized: "palveni_connect_device_section")) {
            VStack(alignment: .leading, spacing: 16) {
                TVTextFieldBox {
                    TextField(String(localized: "palveni_connect_device_name"), text: $deviceNameText)
                        .onSubmit { Task { await service.setDeviceName(deviceNameText) } }
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
        }
    }

    /// 音乐源页的入口只留一句话,它是什么、怎么部署写在这里;电视打不开网页,开源仓库的地址直接写出来。
    private var sideNotes: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "palveni_connect_sources_footer"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    String(localized: "palveni_connect_open_source"),
                    systemImage: "chevron.left.forwardslash.chevron.right"
                )
                .tvFont(.meta, weight: .semibold)
                .foregroundStyle(TVColor.textMuted)
                Text(verbatim: TVPalveniConnectSourcesLabel.repository)
                    .tvFont(.meta, weight: .semibold)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Rectangle().fill(TVColor.divider).frame(height: 1)
            Text(String(localized: "palveni_connect_add_node_footer"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            Text(String(localized: "palveni_connect_device_footer"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var dataRelayText: String {
        switch service.dataRelay {
        case true?: String(localized: "palveni_connect_data_relay_available")
        case false?: String(localized: "palveni_connect_data_relay_unavailable")
        case nil: String(localized: "palveni_connect_data_relay_unknown")
        }
    }

    private func nodeLine(_ node: ConnectNode) -> String {
        var parts = [node.name]
        parts.append(String(localized: node.online ? "palveni_connect_node_online" : "palveni_connect_node_offline"))
        if node.shared {
            parts.append(String(format: String(localized: "palveni_connect_node_shared_by_format"), node.ownerName))
        }
        if onAddSource == nil {
            let services = node.services.map { $0.name.isEmpty ? $0.id : $0.name }
            if !services.isEmpty { parts.append(services.joined(separator: ", ")) }
        }
        return parts.joined(separator: " · ")
    }

    private func finishAdding(_ item: ConnectService, on node: ConnectNode, as type: MusicSourceType) {
        guard let onAddSource, let controlURL = service.controlURL else { return }
        let prefill = PalveniConnectServiceKindPolicy.makePrefill(
            controlURL: controlURL,
            nodeID: node.id,
            nodeName: node.name,
            serviceID: item.id,
            serviceName: item.name,
            serviceKind: item.kind,
            sourceType: type
        )
        dismiss()
        onAddSource(prefill)
    }

    private func expiryText(_ key: ConnectEnrollKey) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(key.expiresAt))
        return String(
            format: String(localized: "palveni_connect_enroll_key_expires_format"),
            date.formatted(date: .abbreviated, time: .shortened)
        )
    }
}

/// 一次「先问过再一键开启远程访问」:同意后接着做 `onAgree`。已经同意过时弹出来的是说明页,可以撤回。
/// iPhone、iPad、Mac 的那一份是 `PalveniConnectConsentRequest`。
struct TVPalveniConnectConsentRequest: Identifiable {
    let id = UUID()
    let onAgree: @MainActor () -> Void

    init(onAgree: @escaping @MainActor () -> Void = {}) {
        self.onAgree = onAgree
    }
}

/// Apple TV 上一键开启远程访问的同意页,内容和 iPhone、Mac 的同意页(`PalveniConnectConsentSheet`)一样:
/// 还没同意时是「同意并开启 / 暂不开启」,已经同意过再打开是说明页,可以撤回(撤回不退出登录)。
struct TVPalveniConnectConsentScreen: View {
    static let systemImage = "point.3.filled.connected.trianglepath.dotted"

    let request: TVPalveniConnectConsentRequest

    @Environment(\.dismiss) private var dismiss
    /// 打开时就定下来:点同意之后不要在关掉的动画里变成说明页。
    @State private var reviewing: Bool

    init(request: TVPalveniConnectConsentRequest) {
        self.request = request
        _reviewing = State(initialValue: PalveniConnectService.shared.hasRemoteAccessConsent)
    }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.35)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 22) {
                    Image(systemName: reviewing ? "checkmark.shield" : Self.systemImage)
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(TVColor.onBrand)
                        .frame(width: 76, height: 76)
                        .background(TVColor.brand, in: Circle())
                    Text(String(localized: "palveni_connect_consent_title"))
                        .tvFont(.sectionTitle)
                        .foregroundStyle(TVColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(String(localized: "palveni_connect_consent_lead"))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(PalveniConnectSignInOptions.RemoteAccessConsent.points) { point in
                        HStack(alignment: .top, spacing: 18) {
                            Image(systemName: point.systemImage)
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(TVColor.brand)
                                .frame(width: 36)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: String.LocalizationValue(point.titleKey)))
                                    .tvFont(.rowTitle, weight: .semibold)
                                    .foregroundStyle(TVColor.text)
                                Text(String(localized: String.LocalizationValue(point.detailKey)))
                                    .tvFont(.meta)
                                    .foregroundStyle(TVColor.textMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                HStack(spacing: 18) {
                    if reviewing {
                        TVPillButton(title: String(localized: "done"), systemImage: "checkmark", style: .solid) {
                            dismiss()
                        }
                        TVPillButton(
                            title: String(localized: "palveni_connect_consent_withdraw"),
                            systemImage: "arrow.uturn.backward",
                            action: withdraw
                        )
                    } else {
                        TVPillButton(
                            title: String(localized: "palveni_connect_consent_agree"),
                            systemImage: "checkmark",
                            style: .solid,
                            action: agree
                        )
                        TVPillButton(title: String(localized: "palveni_connect_consent_decline"), systemImage: "xmark") {
                            dismiss()
                        }
                    }
                }
                .focusSection()
            }
            .frame(width: 960, alignment: .leading)
            .padding(48)
            .tvPanel(radius: 26)
        }
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("tv.palveniConnect.consent")
    }

    private func agree() {
        PalveniConnectService.shared.recordRemoteAccessConsent()
        let onAgree = request.onAgree
        dismiss()
        onAgree()
    }

    private func withdraw() {
        PalveniConnectService.shared.withdrawRemoteAccessConsent()
        dismiss()
    }
}
#endif
