import PalveniConnect
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 「Palveni Connect」设置页:控制端地址、登录(内置 AI 能用时一键用 primuse-ai 账号,否则账号密码)、
/// 账号与数据中转额度、这台设备的名字、节点列表,以及加节点(输入节点上显示的代码,或生成一次性加入密钥)。
struct PalveniConnectSettingsView: View {
    @Environment(MusicIntelligenceService.self) private var intelligence

    @State private var serverText = ""
    @State private var serverError: String?
    @State private var confirmsServerChange = false
    @State private var username = ""
    @State private var password = ""
    @State private var deviceNameText = ""
    @State private var nodeCode = ""
    @State private var confirmsSignOut = false
    @State private var confirmsUnlink = false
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

    private func signIn() {
        let name = username
        let secret = password
        Task {
            if await service.signIn(username: name, password: secret) {
                password = ""
            }
        }
    }

    private func signInWithPrimuseAI() {
        let relay = intelligence.primuseRelayClient
        Task { _ = await service.signInWithPrimuseAI(using: relay) }
    }

    private func linkPrimuseAI() {
        let relay = intelligence.primuseRelayClient
        Task { _ = await service.linkPrimuseAI(using: relay) }
    }

    /// 登录着时要不要显示「Primuse AI」那一行:能用 Primuse AI,或者已经关联(关掉内置 AI 也能取消关联)。
    private var showsPrimuseAILink: Bool {
        canSignInWithPrimuseAI || service.primuseAILinked == true
    }

    private var primuseAILinkText: LocalizedStringKey {
        service.primuseAILinked == true ? "palveni_connect_primuse_ai_linked" : "palveni_connect_primuse_ai_not_linked"
    }

    /// 登录着时账号一栏下面的说明:数据中转,再加上关联 Primuse AI 的用处。
    private var signedInAccountFooter: String {
        let relay = String(localized: "palveni_connect_data_relay_footer")
        guard showsPrimuseAILink else { return relay }
        return relay + " " + String(localized: "palveni_connect_link_primuse_ai_footer")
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
                accountSection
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
                LabeledContent("palveni_connect_account", value: name)
                LabeledContent("palveni_connect_data_relay") {
                    Text(dataRelayText).foregroundStyle(.secondary)
                }
                if showsPrimuseAILink {
                    LabeledContent("palveni_connect_primuse_ai_title") {
                        Text(primuseAILinkText).foregroundStyle(.secondary)
                    }
                    if service.primuseAILinked == true {
                        Button("palveni_connect_unlink_primuse_ai", role: .destructive) { confirmsUnlink = true }
                            .disabled(service.isBusy)
                    } else {
                        Button(action: linkPrimuseAI) {
                            Label("palveni_connect_link_primuse_ai", systemImage: "link")
                        }
                        .disabled(service.isBusy)
                    }
                }
                Button("palveni_connect_sign_out", role: .destructive) { confirmsSignOut = true }
                    .disabled(service.isBusy)
            } else {
                if canSignInWithPrimuseAI {
                    Button(action: signInWithPrimuseAI) {
                        Label("palveni_connect_sign_in_primuse_ai", systemImage: "sparkles")
                    }
                    .disabled(service.isBusy)
                }
                TextField("palveni_connect_username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                RevealableSecureField(title: "palveni_connect_password", text: $password)
                    .onSubmit(signIn)
                Button("palveni_connect_sign_in", action: signIn)
                    .disabled(service.isBusy || username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
            }
            if service.activity == .signingIn || service.activity == .restoring
                || service.activity == .linkingIdentity {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let error = service.lastError {
                Text(verbatim: error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("palveni_connect_account_section")
        } footer: {
            if service.isSignedIn {
                Text(verbatim: signedInAccountFooter)
            } else if canSignInWithPrimuseAI {
                Text("palveni_connect_sign_in_primuse_ai_footer")
            }
        }
    }

    private var nodesSection: some View {
        Section {
            if service.nodes.isEmpty {
                if service.isLoadingNodes {
                    Text("palveni_connect_nodes_loading").foregroundStyle(.secondary)
                } else {
                    Text("palveni_connect_nodes_empty").foregroundStyle(.secondary)
                }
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
            Button("palveni_connect_enroll_key_create") {
                copiedKey = false
                Task { await service.createEnrollKey() }
            }
            .disabled(service.isBusy)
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
                macAccountSection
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
        MacSTSection(
            String(localized: "palveni_connect_account_section"),
            hint: service.isSignedIn
                ? signedInAccountFooter
                : (canSignInWithPrimuseAI ? String(localized: "palveni_connect_sign_in_primuse_ai_footer") : nil)
        ) {
            MacSTGroup {
                if let name = service.username {
                    MacSTRow(String(localized: "palveni_connect_account"), divider: false) {
                        Text(verbatim: name).foregroundStyle(PMColor.textMuted)
                    }
                    MacSTRow(String(localized: "palveni_connect_data_relay")) {
                        Text(dataRelayText).foregroundStyle(PMColor.textMuted)
                    }
                    if showsPrimuseAILink {
                        MacSTRow(String(localized: "palveni_connect_primuse_ai_title")) {
                            HStack(spacing: 8) {
                                if service.activity == .linkingIdentity { ProgressView().controlSize(.small) }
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
                        Button("palveni_connect_sign_out", role: .destructive) { confirmsSignOut = true }
                            .disabled(service.isBusy)
                    }
                } else {
                    if canSignInWithPrimuseAI {
                        MacSTRow(String(localized: "palveni_connect_sign_in_primuse_ai"), divider: false) {
                            Button("palveni_connect_sign_in", action: signInWithPrimuseAI)
                                .disabled(service.isBusy)
                        }
                    }
                    MacSTRow(String(localized: "palveni_connect_username"), divider: canSignInWithPrimuseAI) {
                        TextField("", text: $username)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                    }
                    MacSTRow(String(localized: "palveni_connect_password")) {
                        SecureField("", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                            .onSubmit(signIn)
                    }
                    MacSTRow("") {
                        HStack(spacing: 8) {
                            if service.activity == .signingIn || service.activity == .restoring {
                                ProgressView().controlSize(.small)
                            }
                            Button("palveni_connect_sign_in", action: signIn)
                                .disabled(service.isBusy || username.trimmingCharacters(in: .whitespaces).isEmpty
                                    || password.isEmpty)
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
                if service.nodes.isEmpty {
                    if service.isLoadingNodes {
                        macNote(String(localized: "palveni_connect_nodes_loading"), tint: PMColor.textMuted)
                    } else {
                        macNote(String(localized: "palveni_connect_nodes_empty"), tint: PMColor.textMuted)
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
                MacSTRow("", divider: !service.nodes.isEmpty) {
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
                            .onSubmit(approveNode)
                        Button("palveni_connect_add_node_action", action: approveNode)
                            .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                MacSTRow(String(localized: "palveni_connect_enroll_key_create")) {
                    Button("palveni_connect_enroll_key_create") {
                        copiedKey = false
                        Task { await service.createEnrollKey() }
                    }
                    .disabled(service.isBusy)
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
