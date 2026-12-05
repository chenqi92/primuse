import PalveniConnect
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 「Palveni Connect」设置页:控制端地址、登录(表单在 `PalveniConnectSignInForm.swift`,给哪几种方式见
/// `PalveniConnectSignInOptions`)、账号与数据中转额度、这台设备的名字、节点列表,以及加节点(输入节点上显示的
/// 代码,或生成一次性加入密钥)。
struct PalveniConnectSettingsView: View {
    @Environment(MusicIntelligenceService.self) private var intelligence

    @State private var serverText = ""
    @State private var serverError: String?
    @State private var confirmsServerChange = false
    @State private var deviceNameText = ""
    @State private var nodeCode = ""
    @FocusState private var nodeCodeFocused: Bool
    @State private var confirmsSignOut = false
    @State private var confirmsUnlink = false
    @State private var confirmsUnlinkPalveni = false
    @State private var confirmsDeleteAccount = false
    @State private var copiedKey = false

    private var service: PalveniConnectService { .shared }

    var body: some View {
        content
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
                String(localized: "palveni_connect_unlink_palveni_confirm"),
                isPresented: $confirmsUnlinkPalveni,
                titleVisibility: .visible
            ) {
                Button(String(localized: "palveni_connect_unlink_palveni"), role: .destructive) {
                    Task { _ = await service.unlinkPalveniAccount() }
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
                Text("palveni_connect_delete_account_confirm_message")
            }
            .confirmationDialog(
                String(localized: "palveni_connect_server_change_confirm"),
                isPresented: $confirmsServerChange,
                titleVisibility: .visible
            ) {
                Button(String(localized: "palveni_connect_server_change_action"), role: .destructive) {
                    applyServer()
                }
                Button(String(localized: "cancel"), role: .cancel) {}
            }
    }

    // MARK: - 动作

    private var canSignInWithPrimuseAI: Bool {
        PalveniConnectService.canSignInWithPrimuseAI(intelligence)
    }

    /// 没登录时给哪几种登录方式、哪一种在前、账号密码要不要先收起来。
    private var signInOptions: PalveniConnectSignInOptions {
        PalveniConnectSignInOptions(
            isDefaultServer: service.usesDefaultServer,
            primuseAI: .init(
                canSignIn: canSignInWithPrimuseAI,
                builtInAI: intelligence.builtInQuotaAccess,
                storeReceiptMissing: service.primuseAIStoreReceiptMissing
            ),
            offersPalveniAccount: true
        )
    }

    /// 登录段的说明,再提一句登录以后才能加节点(部署好节点的人常常在找从哪里配对)。
    private var signInNote: String {
        String(localized: String.LocalizationValue(signInOptions.note.localizationKey))
            + String(localized: "palveni_connect_sign_in_add_node_hint")
    }

    /// 节点列表空着(而且不是正在读)时,列表里直接说明两种加法并给按钮。
    private var showsAddNodeGuide: Bool { service.nodes.isEmpty && !service.isLoadingNodes }

    private func createEnrollKey() {
        copiedKey = false
        Task { await service.createEnrollKey() }
    }

    private var serverTextChanged: Bool {
        serverText.trimmingCharacters(in: .whitespacesAndNewlines) != service.serverOverride
    }

    private func saveServer() {
        let trimmed = serverText.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty
            ? PalveniConnectService.bundledControlURL
            : PalveniConnectServerAddress.normalizedOrNil(trimmed)
        if service.isSignedIn, target != service.controlURL {
            confirmsServerChange = true
        } else {
            applyServer()
        }
    }

    private func applyServer() {
        let text = serverText
        Task {
            serverError = await service.setServerAddress(text)
            if serverError == nil { serverText = service.serverOverride }
        }
    }

    private func linkPrimuseAI() {
        let relay = intelligence.primuseRelayClient
        Task { _ = await service.linkPrimuseAI(using: relay) }
    }

    /// 登录着时要不要显示「Primuse AI」那一行:能用 Primuse AI,或者已经关联(关掉内置 AI 也能取消关联)。
    private var showsPrimuseAILink: Bool {
        // 只有默认控制端认 Primuse AI 的票据,自建控制端上关联不了,也就不显示。
        service.usesDefaultServer && (canSignInWithPrimuseAI || service.primuseAILinked == true)
    }

    private var primuseAILinkText: LocalizedStringKey {
        service.primuseAILinked == true ? "palveni_connect_primuse_ai_linked" : "palveni_connect_primuse_ai_not_linked"
    }

    private var isLinkingPrimuseAI: Bool { service.isLinking(PalveniConnectService.primuseAIProvider) }

    /// 登录着时要不要显示「Palveni 账号」那一行:只有默认控制端认 palveni.com 签的票据。
    private var showsPalveniLink: Bool { service.usesDefaultServer }

    private var palveniLinkText: LocalizedStringKey {
        service.palveniLinked == true ? "palveni_connect_primuse_ai_linked" : "palveni_connect_primuse_ai_not_linked"
    }

    private var isLinkingPalveni: Bool { service.isLinking(PalveniAccountAuthorization.provider) }

    private func linkPalveniAccount() {
        Task {
            _ = await service.linkPalveniAccount { url in
                try await PalveniAccountWebAuthorizer.shared.open(url)
            }
        }
    }

    /// 登录着时账号一栏下面的说明:数据中转,再加上关联 Palveni 账号、Primuse AI 的用处。
    private var signedInAccountFooter: String {
        var parts = [String(localized: "palveni_connect_data_relay_footer")]
        if showsPalveniLink { parts.append(String(localized: "palveni_connect_link_palveni_footer")) }
        if showsPrimuseAILink { parts.append(String(localized: "palveni_connect_link_primuse_ai_footer")) }
        return parts.joined(separator: " ")
    }

    private func approveNode() {
        let code = nodeCode
        Task {
            if await service.approveNode(code: code) { nodeCode = "" }
        }
    }

    private func copyEnrollKey(_ key: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
        #else
        UIPasteboard.general.string = key
        #endif
        copiedKey = true
    }

    private var dataRelayText: LocalizedStringKey {
        switch service.dataRelay {
        case true?: "palveni_connect_data_relay_available"
        case false?: "palveni_connect_data_relay_unavailable"
        case nil: "palveni_connect_data_relay_unknown"
        }
    }

    private func expiryText(_ key: ConnectEnrollKey) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(key.expiresAt))
        return String(
            format: String(localized: "palveni_connect_enroll_key_expires_format"),
            date.formatted(date: .abbreviated, time: .shortened)
        )
    }

    @ViewBuilder
    private var copyLabel: some View {
        if copiedKey {
            Text("palveni_connect_enroll_key_copied")
        } else {
            Text("palveni_connect_enroll_key_copy")
        }
    }

    private func servicesSummary(_ node: ConnectNode) -> String {
        node.services.map { $0.name.isEmpty ? $0.id : $0.name }.joined(separator: " · ")
    }

    // MARK: - iOS

    #if !os(macOS)
    private var content: some View {
        Form {
            Section {
                TextField(
                    "palveni_connect_server_address",
                    text: $serverText,
                    prompt: Text(verbatim: PalveniConnectService.bundledControlURL ?? "connect.example.com")
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .onSubmit(saveServer)
                if serverTextChanged {
                    Button("palveni_connect_server_save", action: saveServer)
                }
                if let serverError {
                    Text(verbatim: serverError).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("palveni_connect_server_section")
            } footer: {
                Text("palveni_connect_server_footer")
            }

            if service.isConfigured {
                if service.isSignedIn {
                    accountSection
                } else {
                    PalveniConnectSignInSections(options: signInOptions, note: signInNote)
                }
                if service.isSignedIn {
                    nodesSection
                    addNodeSection
                }
                deviceSection
            }
        }
        .navigationTitle(Text("palveni_connect_title"))
        .navigationBarTitleDisplayMode(.inline)
        .pmAnimation(.list, value: service.isSignedIn)
    }

    @ViewBuilder
    private var accountSection: some View {
        Section {
            if let name = service.username {
                // 刚登录、正在恢复上次的会话时在账号这一行转圈,不另插一行进度。
                LabeledContent("palveni_connect_account") {
                    HStack(spacing: 6) {
                        if service.isSettlingSession { ProgressView().controlSize(.small) }
                        Text(verbatim: name)
                    }
                }
                LabeledContent("palveni_connect_data_relay") {
                    Text(dataRelayText).foregroundStyle(.secondary)
                }
                if showsPalveniLink {
                    LabeledContent("palveni_connect_palveni_title") {
                        HStack(spacing: 6) {
                            if isLinkingPalveni { ProgressView().controlSize(.small) }
                            Text(palveniLinkText).foregroundStyle(.secondary)
                        }
                    }
                    if service.palveniLinked == true {
                        Button("palveni_connect_unlink_palveni", role: .destructive) { confirmsUnlinkPalveni = true }
                            .disabled(service.isBusy)
                    } else {
                        Button(action: linkPalveniAccount) {
                            Label(
                                isLinkingPalveni ? "palveni_connect_linking" : "palveni_connect_link_palveni",
                                systemImage: "link"
                            )
                        }
                        .disabled(service.isBusy)
                    }
                }
                if showsPrimuseAILink {
                    LabeledContent("palveni_connect_primuse_ai_title") {
                        HStack(spacing: 6) {
                            if isLinkingPrimuseAI { ProgressView().controlSize(.small) }
                            Text(primuseAILinkText).foregroundStyle(.secondary)
                        }
                    }
                    if service.primuseAILinked == true {
                        Button("palveni_connect_unlink_primuse_ai", role: .destructive) { confirmsUnlink = true }
                            .disabled(service.isBusy)
                    } else {
                        Button(action: linkPrimuseAI) {
                            Label(
                                isLinkingPrimuseAI ? "palveni_connect_linking" : "palveni_connect_link_primuse_ai",
                                systemImage: "link"
                            )
                        }
                        .disabled(service.isBusy)
                    }
                }
                Button("palveni_connect_sign_out", role: .destructive) { confirmsSignOut = true }
                    .disabled(service.isBusy)
                Button(role: .destructive) { confirmsDeleteAccount = true } label: {
                    HStack(spacing: 6) {
                        Text("palveni_connect_delete_account")
                        if service.activity == .deletingAccount { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(service.isBusy)
            }
            if let error = service.lastError {
                Text(verbatim: error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("palveni_connect_account_section")
        } footer: {
            if service.isSignedIn {
                Text(verbatim: signedInAccountFooter)
            }
        }
    }

    private var nodesSection: some View {
        Section {
            if service.nodes.isEmpty, service.isLoadingNodes {
                Text("palveni_connect_nodes_loading").foregroundStyle(.secondary)
            } else if showsAddNodeGuide {
                VStack(alignment: .leading, spacing: 4) {
                    Text("palveni_connect_nodes_empty").font(.subheadline.weight(.semibold))
                    Text("palveni_connect_nodes_empty_guide")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Button { nodeCodeFocused = true } label: {
                    Label("palveni_connect_add_node_enter_code", systemImage: "character.cursor.ibeam")
                }
                Button(action: createEnrollKey) {
                    Label("palveni_connect_enroll_key_create", systemImage: "key")
                }
                .disabled(service.isBusy)
            }
            ForEach(service.nodes, id: \.id) { node in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(node.online ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                        Text(verbatim: node.name).font(.subheadline.weight(.medium))
                        Spacer(minLength: 6)
                        PalveniConnectNodeStateText(online: node.online)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if node.shared {
                        Text(String(format: String(localized: "palveni_connect_node_shared_by_format"), node.ownerName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !node.services.isEmpty {
                        Text(verbatim: servicesSummary(node))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Button("palveni_connect_nodes_refresh") { Task { await service.refreshNodesRetryingDirectPaths() } }
                .disabled(service.isLoadingNodes)
        } header: {
            Text("palveni_connect_nodes_section")
        }
    }

    private var addNodeSection: some View {
        Section {
            TextField("palveni_connect_add_node_code", text: $nodeCode)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($nodeCodeFocused)
                .onSubmit(approveNode)
            Button("palveni_connect_add_node_action", action: approveNode)
                .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
            if let key = service.enrollKey {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: key.key)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    Text(verbatim: expiryText(key))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button { copyEnrollKey(key.key) } label: { copyLabel }
            }
            // 空列表上面已经有这一颗按钮了。
            if !showsAddNodeGuide {
                Button("palveni_connect_enroll_key_create", action: createEnrollKey)
                    .disabled(service.isBusy)
            }
        } header: {
            Text("palveni_connect_add_node_section")
        } footer: {
            Text("palveni_connect_add_node_footer")
        }
    }

    private var deviceSection: some View {
        Section {
            TextField("palveni_connect_device_name", text: $deviceNameText)
                .submitLabel(.done)
                .onSubmit { Task { await service.setDeviceName(deviceNameText) } }
        } header: {
            Text("palveni_connect_device_section")
        } footer: {
            Text("palveni_connect_device_footer")
        }
    }
    #endif

    // MARK: - macOS

    #if os(macOS)
    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("palveni_connect_mac_subtitle")
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 16)

            MacSTSection(
                String(localized: "palveni_connect_server_section"),
                hint: String(localized: "palveni_connect_server_footer")
            ) {
                MacSTGroup {
                    MacSTRow(String(localized: "palveni_connect_server_address"), divider: false) {
                        HStack(spacing: 8) {
                            TextField(
                                "",
                                text: $serverText,
                                prompt: Text(verbatim: PalveniConnectService.bundledControlURL ?? "connect.example.com")
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .onSubmit(saveServer)
                            Button("palveni_connect_server_save", action: saveServer)
                                .disabled(!serverTextChanged)
                        }
                    }
                    if let serverError {
                        macNote(serverError, tint: .red)
                    }
                }
            }

            if service.isConfigured {
                if service.isSignedIn {
                    macAccountSection
                } else {
                    MacPalveniConnectSignInSections(options: signInOptions, note: signInNote)
                }
                if service.isSignedIn {
                    macNodesSection
                    macAddNodeSection
                }
                MacSTSection(
                    String(localized: "palveni_connect_device_section"),
                    hint: String(localized: "palveni_connect_device_footer")
                ) {
                    MacSTGroup {
                        MacSTRow(String(localized: "palveni_connect_device_name"), divider: false) {
                            TextField("", text: $deviceNameText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                                .onSubmit { Task { await service.setDeviceName(deviceNameText) } }
                        }
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private var macAccountSection: some View {
        MacSTSection(String(localized: "palveni_connect_account_section"), hint: signedInAccountFooter) {
            MacSTGroup {
                if let name = service.username {
                    MacSTRow(String(localized: "palveni_connect_account"), divider: false) {
                        HStack(spacing: 6) {
                            if service.isSettlingSession { ProgressView().controlSize(.mini) }
                            Text(verbatim: name).foregroundStyle(PMColor.textMuted)
                        }
                    }
                    MacSTRow(String(localized: "palveni_connect_data_relay")) {
                        Text(dataRelayText).foregroundStyle(PMColor.textMuted)
                    }
                    if showsPalveniLink {
                        MacSTRow(String(localized: "palveni_connect_palveni_title")) {
                            HStack(spacing: 8) {
                                if isLinkingPalveni {
                                    // 在系统浏览器里批准;浏览器那边没回来时可以不等了。
                                    ProgressView().controlSize(.mini)
                                    Button("cancel") { PalveniAccountWebAuthorizer.shared.cancel() }
                                }
                                Text(palveniLinkText).foregroundStyle(PMColor.textMuted)
                                if service.palveniLinked == true {
                                    Button("palveni_connect_unlink_palveni", role: .destructive) { confirmsUnlinkPalveni = true }
                                        .disabled(service.isBusy)
                                } else {
                                    Button("palveni_connect_link_palveni", action: linkPalveniAccount)
                                        .disabled(service.isBusy)
                                }
                            }
                        }
                    }
                    if showsPrimuseAILink {
                        MacSTRow(String(localized: "palveni_connect_primuse_ai_title")) {
                            HStack(spacing: 8) {
                                if isLinkingPrimuseAI { ProgressView().controlSize(.mini) }
                                Text(primuseAILinkText).foregroundStyle(PMColor.textMuted)
                                if service.primuseAILinked == true {
                                    Button("palveni_connect_unlink_primuse_ai", role: .destructive) { confirmsUnlink = true }
                                        .disabled(service.isBusy)
                                } else {
                                    Button("palveni_connect_link_primuse_ai", action: linkPrimuseAI)
                                        .disabled(service.isBusy)
                                }
                            }
                        }
                    }
                    MacSTRow("") {
                        HStack(spacing: 8) {
                            if service.activity == .deletingAccount { ProgressView().controlSize(.mini) }
                            Button("palveni_connect_delete_account", role: .destructive) { confirmsDeleteAccount = true }
                                .disabled(service.isBusy)
                            Button("palveni_connect_sign_out", role: .destructive) { confirmsSignOut = true }
                                .disabled(service.isBusy)
                        }
                    }
                }
                if let error = service.lastError {
                    macNote(error, tint: .red)
                }
            }
        }
    }

    private var macNodesSection: some View {
        MacSTSection(String(localized: "palveni_connect_nodes_section")) {
            MacSTGroup {
                if service.nodes.isEmpty, service.isLoadingNodes {
                    macNote(String(localized: "palveni_connect_nodes_loading"), tint: PMColor.textMuted)
                } else if showsAddNodeGuide {
                    MacSTRow(
                        String(localized: "palveni_connect_nodes_empty"),
                        hint: String(localized: "palveni_connect_nodes_empty_guide"),
                        hintLineLimit: 3,
                        divider: false,
                        block: true
                    ) {
                        HStack(spacing: 8) {
                            Button("palveni_connect_add_node_enter_code") { nodeCodeFocused = true }
                            Button("palveni_connect_enroll_key_create", action: createEnrollKey)
                                .disabled(service.isBusy)
                        }
                    }
                }
                ForEach(Array(service.nodes.enumerated()), id: \.element.id) { index, node in
                    MacSTRow(
                        node.name,
                        hint: node.shared
                            ? String(format: String(localized: "palveni_connect_node_shared_by_format"), node.ownerName)
                            : (node.services.isEmpty ? nil : servicesSummary(node)),
                        divider: index > 0
                    ) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(node.online ? Color.green : PMColor.textFaint)
                                .frame(width: 8, height: 8)
                            PalveniConnectNodeStateText(online: node.online)
                                .foregroundStyle(PMColor.textMuted)
                        }
                    }
                }
                MacSTRow("", divider: !service.nodes.isEmpty || showsAddNodeGuide) {
                    Button("palveni_connect_nodes_refresh") { Task { await service.refreshNodesRetryingDirectPaths() } }
                        .disabled(service.isLoadingNodes)
                }
            }
        }
    }

    private var macAddNodeSection: some View {
        MacSTSection(
            String(localized: "palveni_connect_add_node_section"),
            hint: String(localized: "palveni_connect_add_node_footer")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "palveni_connect_add_node_code"), divider: false) {
                    HStack(spacing: 8) {
                        TextField("", text: $nodeCode)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 180)
                            .focused($nodeCodeFocused)
                            .onSubmit(approveNode)
                        Button("palveni_connect_add_node_action", action: approveNode)
                            .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                // 空列表上面已经有这一颗按钮了。
                if !showsAddNodeGuide {
                    MacSTRow(String(localized: "palveni_connect_enroll_key_create")) {
                        Button("palveni_connect_enroll_key_create", action: createEnrollKey)
                            .disabled(service.isBusy)
                    }
                }
                if let key = service.enrollKey {
                    MacSTRow(expiryText(key), block: true) {
                        HStack(spacing: 8) {
                            Text(verbatim: key.key)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            Button { copyEnrollKey(key.key) } label: { copyLabel }
                        }
                    }
                }
            }
        }
    }

    private func macNote(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5))
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
    }
    #endif
}
