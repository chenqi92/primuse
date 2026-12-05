#if os(tvOS)
import PalveniConnect
import PrimuseKit
import SwiftUI

/// Apple TV 的「Palveni Connect」设置页。Apple TV 自己登录、自己注册成一台设备:控制端地址、登录(默认控制端上
/// Primuse AI 和账号密码二选一,自建控制端只有账号密码)、账号与数据中转额度、节点列表、加节点和这台设备的名字。
struct TVPalveniConnectSettingsView: View {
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
    @State private var confirmsUnlink = false

    private var service: PalveniConnectService { .shared }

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
                                    addNodeSection
                                }
                                deviceSection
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
            String(localized: "palveni_connect_unlink_primuse_ai_confirm"),
            isPresented: $confirmsUnlink,
            titleVisibility: .visible
        ) {
            Button(String(localized: "palveni_connect_unlink_primuse_ai"), role: .destructive) {
                Task { _ = await service.unlinkPrimuseAI() }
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
                primuseAILinkRows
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

    /// 没登录时的登录表单,规则和 iPhone、Mac 一样(见 `PalveniConnectSignInOptions`),只是电视上没有网页登录窗口,
    /// 不给 Palveni 账号:能用 Primuse AI 时它是主按钮,账号密码收在下面一行里按一下才展开;否则直接是账号密码,
    /// 上面写为什么没有 Primuse AI 或者账号找谁要。这个版本拿不出购买凭证时,账号密码在前,Primuse AI 退到后面并说明。
    @ViewBuilder
    private var signInRows: some View {
        let options = PalveniConnectSignInOptions(
            isDefaultServer: service.usesDefaultServer,
            primuseAI: .init(
                canSignIn: PalveniConnectService.canSignInWithPrimuseAI(intelligence),
                builtInAI: intelligence.builtInQuotaAccess,
                storeReceiptMissing: service.primuseAIStoreReceiptMissing
            ),
            // tvOS 没有网页登录窗口,不提供 Palveni 账号登录。
            offersPalveniAccount: false
        )
        let note = String(localized: String.LocalizationValue(options.note.localizationKey))
        if options.primary == .primuseAI {
            primuseAIRow(solid: true, caption: note)
        } else if !options.offersPrimuseAI {
            TVAINoteRow(icon: "info.circle", tint: TVColor.textMuted, text: note)
        }
        if options.offersPrimuseAI, options.primary != .primuseAI {
            passwordSignInFields
            TVAIDivider()
            primuseAIRow(
                solid: false,
                caption: options.primuseAICaveat.map { String(localized: String.LocalizationValue($0.localizationKey)) } ?? note
            )
        } else {
            TVAIDivider()
            if options.collapsesPassword {
                TVAIActionRow(
                    icon: "person.badge.key",
                    title: String(localized: "palveni_connect_sign_in_password_choice"),
                    subtitle: String(localized: "palveni_connect_sign_in_password_choice_hint"),
                    trailing: showsPasswordSignIn ? "chevron.up" : "chevron.down"
                ) { showsPasswordSignIn.toggle() }
            }
            if !options.collapsesPassword || showsPasswordSignIn {
                if options.collapsesPassword { TVAIDivider() }
                passwordSignInFields
            }
        }
    }

    private func primuseAIRow(solid: Bool, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            TVPillButton(
                title: String(localized: "palveni_connect_sign_in_primuse_ai"),
                systemImage: "sparkles",
                style: solid ? .solid : .glass
            ) {
                let relay = intelligence.primuseRelayClient
                Task { _ = await service.signInWithPrimuseAI(using: relay) }
            }
            .disabled(service.isBusy)
            Text(caption)
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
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

    /// 登录着时关联 Primuse AI:能用 Primuse AI 或者已经关联时才出现,和 iPhone、Mac 一样。
    @ViewBuilder
    private var primuseAILinkRows: some View {
        // 只有默认控制端认 Primuse AI 的票据,自建控制端上不显示。
        if !service.usesDefaultServer {
            EmptyView()
        } else if service.primuseAILinked == true {
            TVAIActionRow(
                icon: "link",
                title: String(localized: "palveni_connect_unlink_primuse_ai"),
                subtitle: String(localized: "palveni_connect_primuse_ai_title") + " · "
                    + String(localized: "palveni_connect_primuse_ai_linked"),
                tint: TVColor.bad,
                isEnabled: !service.isBusy
            ) { confirmsUnlink = true }
            TVAIDivider()
        } else if PalveniConnectService.canSignInWithPrimuseAI(intelligence) {
            TVAIActionRow(
                icon: "link",
                title: String(localized: "palveni_connect_link_primuse_ai"),
                subtitle: String(localized: "palveni_connect_link_primuse_ai_footer"),
                isEnabled: !service.isBusy
            ) {
                let relay = intelligence.primuseRelayClient
                Task { _ = await service.linkPrimuseAI(using: relay) }
            }
            TVAIDivider()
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
            VStack(alignment: .leading, spacing: 16) {
                TVTextFieldBox(mono: true) {
                    TextField(String(localized: "palveni_connect_add_node_code"), text: $nodeCode)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }
                HStack(spacing: 18) {
                    TVPillButton(title: String(localized: "palveni_connect_add_node_action"), systemImage: "plus") {
                        let code = nodeCode
                        Task { if await service.approveNode(code: code) { nodeCode = "" } }
                    }
                    .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    TVPillButton(title: String(localized: "palveni_connect_enroll_key_create"), systemImage: "key") {
                        Task { await service.createEnrollKey() }
                    }
                    .disabled(service.isBusy)
                }
                if let key = service.enrollKey {
                    Text(verbatim: key.key).tvFont(.cardTitle, weight: .bold).monospaced()
                    Text(verbatim: expiryText(key)).tvFont(.meta).foregroundStyle(TVColor.textFaint)
                }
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

    private var sideNotes: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "palveni_connect_mac_subtitle"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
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
        let services = node.services.map { $0.name.isEmpty ? $0.id : $0.name }
        if !services.isEmpty { parts.append(services.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private func expiryText(_ key: ConnectEnrollKey) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(key.expiresAt))
        return String(
            format: String(localized: "palveni_connect_enroll_key_expires_format"),
            date.formatted(date: .abbreviated, time: .shortened)
        )
    }
}
#endif
