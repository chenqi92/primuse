import PalveniConnect
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 「Palveni Connect」设置页:控制端地址、登录(表单和一键开启的同意页在 `PalveniConnectSignInForm.swift`,
/// 给哪几种方式见 `PalveniConnectSignInOptions`)、账号与数据中转额度、这台设备的名字、节点列表,以及加节点
/// (输入节点上显示的代码,或生成一次性加入密钥)。默认控制端上同意过一键开启时,页底可以查看或撤回这份同意。
struct PalveniConnectSettingsView: View {
    var onAddSource: ((PalveniConnectSourcePrefill) -> Void)? = nil
    @Environment(MusicIntelligenceService.self) private var intelligence

    @State private var serverText = ""
    @State private var serverError: String?
    @State private var confirmsServerChange = false
    @State private var deviceNameText = ""
    @State private var nodeCode = ""
    @FocusState private var nodeCodeFocused: Bool
    @State private var confirmsSignOut = false
    @State private var confirmsDeleteAccount = false
    @State private var copiedKey = false
    /// 一键开启、关联之前的同意页;同意过之后在页底点开是说明页,可以撤回。
    @State private var consentRequest: PalveniConnectConsentRequest?

    private var service: PalveniConnectService { .shared }

    private var familyButton: some View {
        PalveniFamilyButton(
            official: service.usesDefaultServer,
            session: { try service.familySession() },
            refresh: { await service.refreshNodes() }
        )
        .disabled(service.isBusy)
    }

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
            .palveniConnectConsentSheet($consentRequest)
    }

    // MARK: - 动作

    /// 没登录时给哪几种登录方式、哪一种在前、账号密码要不要先收起来。
    private var signInOptions: PalveniConnectSignInOptions { service.signInOptions }

    /// 登录段的说明,再提一句登录以后才能加节点(部署好节点的人常常在找从哪里配对)。
    private var signInNote: String {
        String(localized: String.LocalizationValue(signInOptions.note.localizationKey))
            + String(localized: "palveni_connect_sign_in_add_node_hint")
    }

    /// 页底「一键开启的同意」那一段:默认控制端上、同意过时才有,登录没登录都在。
    private var showsConsentReview: Bool { service.usesDefaultServer && service.hasRemoteAccessConsent }

    private func reviewConsent() {
        consentRequest = PalveniConnectConsentRequest()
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

    /// 让一键开启也进入这个账号(用账号密码或以前用 palveni.com 账号登录的):和一键开启一样,没同意过先弹同意页。
    private func linkOneTap() {
        let relay = intelligence.primuseRelayClient
        consentRequest = PalveniConnectConsentRequest.afterConsent {
            Task { _ = await PalveniConnectService.shared.linkPrimuseAI(using: relay) }
        }
    }

    private var isLinkingOneTap: Bool { service.isLinking(PalveniConnectService.primuseAIProvider) }

    /// 写成 `LocalizedStringKey`:两个字面量放在三元式里直接交给 `Label` 会被推断成不做本地化的字符串。
    private var linkOneTapTitle: LocalizedStringKey {
        isLinkingOneTap ? "palveni_connect_linking" : "palveni_connect_link_remote_access"
    }

    /// 账号没有数据中转额度:说明可以自己部署控制端并打开数据中转,旁边给开源仓库的链接。
    private var lacksDataRelay: Bool { service.dataRelay == false }

    /// 登录着时账号一栏下面的说明:数据中转(没有额度时提一句自己部署),再加上关联一键开启的用处。
    private var signedInAccountFooter: String {
        var parts = [String(localized: "palveni_connect_data_relay_footer")]
        if lacksDataRelay { parts.append(String(localized: "palveni_connect_data_relay_self_host")) }
        if service.offersOneTapLink { parts.append(String(localized: "palveni_connect_link_remote_access_footer")) }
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

    private func candidateTypes(for item: ConnectService) -> [MusicSourceType] {
        PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: item.id,
            serviceName: item.name,
            kind: item.kind
        )
    }

    private func startAdding(_ item: ConnectService, on node: ConnectNode, as type: MusicSourceType) {
        guard let onAddSource, let controlURL = service.controlURL else { return }
        onAddSource(PalveniConnectServiceKindPolicy.makePrefill(
            controlURL: controlURL,
            nodeID: node.id,
            nodeName: node.name,
            serviceID: item.id,
            serviceName: item.name,
            serviceKind: item.kind,
            sourceType: type
        ))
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
                SettingsInfoHeader("palveni_connect_server_section") {
                    Text("palveni_connect_server_footer")
                }
            }

            if service.isConfigured {
                if service.isSignedIn {
                    accountSection
                } else {
                    PalveniConnectSignInSections(options: signInOptions, note: signInNote, consentRequest: $consentRequest)
                }
                if service.isSignedIn {
                    nodesSection
                    Section { familyButton }
                    addNodeSection
                }
                deviceSection
                if showsConsentReview { consentSection }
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
                if lacksDataRelay {
                    Link(destination: PalveniConnectSourcesEntry.repositoryURL) {
                        Label("palveni_connect_open_source", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                }
                if service.offersOneTapLink {
                    Button(action: linkOneTap) {
                        Label(linkOneTapTitle, systemImage: "link")
                    }
                    .disabled(service.isBusy)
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
            if service.isSignedIn {
                SettingsInfoHeader("palveni_connect_account_section") {
                    Text(verbatim: signedInAccountFooter)
                }
            } else {
                Text("palveni_connect_account_section")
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
                // 加入密钥在前:它只属于这个账号,猜不到;代码在同一网络之外要输完整的 16 位。
                Button(action: createEnrollKey) {
                    Label("palveni_connect_enroll_key_create", systemImage: "key")
                }
                .disabled(service.isBusy)
                Button { nodeCodeFocused = true } label: {
                    Label("palveni_connect_add_node_enter_code", systemImage: "character.cursor.ibeam")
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
                    if !node.services.isEmpty, onAddSource == nil {
                        Text(verbatim: servicesSummary(node))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .accessibilityElement(children: .combine)
                if onAddSource != nil {
                    let compatible = node.services.filter { !candidateTypes(for: $0).isEmpty }
                    if compatible.isEmpty {
                        Text("palveni_connect_source_no_matching_services")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 14)
                    } else {
                        ForEach(compatible, id: \.id) { item in
                            iosNodeServiceRow(item, on: node)
                        }
                    }
                }
            }
            Button("palveni_connect_nodes_refresh") { Task { await service.refreshNodesRetryingDirectPaths() } }
                .disabled(service.isLoadingNodes)
        } header: {
            Text("palveni_connect_nodes_section")
        }
    }

    @ViewBuilder
    private func iosNodeServiceRow(_ item: ConnectService, on node: ConnectNode) -> some View {
        let candidates = candidateTypes(for: item)
        let title = item.name.isEmpty ? item.id : item.name
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.subheadline)
                Text(verbatim: item.kind)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if service.controlURL != nil, !candidates.isEmpty {
                if candidates.count == 1, let only = candidates.first {
                    Button {
                        startAdding(item, on: node, as: only)
                    } label: {
                        Label("add_source", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                } else {
                    Menu {
                        ForEach(candidates, id: \.self) { type in
                            Button(type.displayName) {
                                startAdding(item, on: node, as: type)
                            }
                        }
                    } label: {
                        Label("add_source", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.medium))
                    }
                }
            }
        }
        .padding(.leading, 14)
    }

    private var addNodeSection: some View {
        Section {
            // 加入密钥在前(推荐),代码在后。空列表上面已经有生成密钥这一颗按钮了。
            if !showsAddNodeGuide {
                Button("palveni_connect_enroll_key_create", action: createEnrollKey)
                    .disabled(service.isBusy)
            }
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
            TextField("palveni_connect_add_node_code", text: $nodeCode)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($nodeCodeFocused)
                .onSubmit(approveNode)
            Button("palveni_connect_add_node_action", action: approveNode)
                .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            SettingsInfoHeader("palveni_connect_add_node_section") {
                Text("palveni_connect_add_node_footer")
            }
        }
    }

    private var deviceSection: some View {
        Section {
            TextField("palveni_connect_device_name", text: $deviceNameText)
                .submitLabel(.done)
                .onSubmit { Task { await service.setDeviceName(deviceNameText) } }
        } header: {
            SettingsInfoHeader("palveni_connect_device_section") {
                Text("palveni_connect_device_footer")
            }
        }
    }

    /// 一键开启的同意:点开是说明页,可以撤回。撤回只是不再一键开启,不退出登录。
    private var consentSection: some View {
        Section {
            Button(action: reviewConsent) {
                LabeledContent("palveni_connect_consent_row") {
                    Text("palveni_connect_consent_given").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } header: {
            SettingsInfoHeader("palveni_connect_consent_row") {
                Text("palveni_connect_consent_row_footer")
            }
        }
    }
    #endif

    // MARK: - macOS

    #if os(macOS)
    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacSTSection(
                String(localized: "palveni_connect_server_section"),
                help: String(localized: "palveni_connect_server_footer")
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
                            .onSubmit(saveServer)
                            Button("palveni_connect_server_save", action: saveServer)
                                .fixedSize()
                                .disabled(!serverTextChanged)
                        }
                        .frame(width: MacPalveniConnectSettingsSheet.controlWidth)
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
                    MacPalveniConnectSignInSections(options: signInOptions, note: signInNote, consentRequest: $consentRequest)
                }
                if service.isSignedIn {
                    macNodesSection
                    MacSTSection {
                        MacSTGroup { familyButton.padding() }
                    }
                    macAddNodeSection
                }
                MacSTSection(
                    String(localized: "palveni_connect_device_section"),
                    help: String(localized: "palveni_connect_device_footer")
                ) {
                    MacSTGroup {
                        MacSTRow(String(localized: "palveni_connect_device_name"), divider: false) {
                            TextField("", text: $deviceNameText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: MacPalveniConnectSettingsSheet.controlWidth)
                                .onSubmit { Task { await service.setDeviceName(deviceNameText) } }
                        }
                    }
                }
                if showsConsentReview {
                    MacSTSection(
                        String(localized: "palveni_connect_consent_row"),
                        help: String(localized: "palveni_connect_consent_row_footer")
                    ) {
                        MacSTGroup {
                            MacSTRow(String(localized: "palveni_connect_consent_row"), divider: false) {
                                HStack(spacing: 8) {
                                    Text("palveni_connect_consent_given").foregroundStyle(PMColor.textMuted)
                                    Button("palveni_connect_consent_review", action: reviewConsent)
                                }
                            }
                        }
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private var macAccountSection: some View {
        MacSTSection(String(localized: "palveni_connect_account_section"), help: signedInAccountFooter) {
            MacSTGroup {
                if let name = service.username {
                    MacSTRow(String(localized: "palveni_connect_account"), divider: false) {
                        HStack(spacing: 6) {
                            if service.isSettlingSession { ProgressView().controlSize(.mini) }
                            Text(verbatim: name).foregroundStyle(PMColor.textMuted)
                        }
                    }
                    MacSTRow(String(localized: "palveni_connect_data_relay")) {
                        HStack(spacing: 8) {
                            Text(dataRelayText).foregroundStyle(PMColor.textMuted)
                            if lacksDataRelay {
                                Link("palveni_connect_open_source", destination: PalveniConnectSourcesEntry.repositoryURL)
                            }
                        }
                    }
                    if service.offersOneTapLink {
                        MacSTRow(String(localized: "palveni_connect_remote_access_title")) {
                            HStack(spacing: 8) {
                                if isLinkingOneTap { ProgressView().controlSize(.mini) }
                                Button("palveni_connect_link_remote_access", action: linkOneTap)
                                    .disabled(service.isBusy)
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
                            Button("palveni_connect_enroll_key_create", action: createEnrollKey)
                                .disabled(service.isBusy)
                            Button("palveni_connect_add_node_enter_code") { nodeCodeFocused = true }
                        }
                    }
                }
                ForEach(Array(service.nodes.enumerated()), id: \.element.id) { index, node in
                    MacSTRow(
                        node.name,
                        hint: node.shared
                            ? String(format: String(localized: "palveni_connect_node_shared_by_format"), node.ownerName)
                            : (onAddSource == nil && !node.services.isEmpty ? servicesSummary(node) : nil),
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
                    if onAddSource != nil {
                        let compatible = node.services.filter { !candidateTypes(for: $0).isEmpty }
                        if compatible.isEmpty {
                            macNote(
                                String(localized: "palveni_connect_source_no_matching_services"),
                                tint: PMColor.textMuted
                            )
                        } else {
                            ForEach(compatible, id: \.id) { item in
                                macNodeServiceRow(item, on: node)
                            }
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

    @ViewBuilder
    private func macNodeServiceRow(_ item: ConnectService, on node: ConnectNode) -> some View {
        let candidates = candidateTypes(for: item)
        let title = item.name.isEmpty ? item.id : item.name
        MacSTRow(title, hint: item.kind, divider: true) {
            if service.controlURL != nil, !candidates.isEmpty {
                if candidates.count == 1, let only = candidates.first {
                    Button("add_source") {
                        startAdding(item, on: node, as: only)
                    }
                } else {
                    Menu("add_source") {
                        ForEach(candidates, id: \.self) { type in
                            Button(type.displayName) {
                                startAdding(item, on: node, as: type)
                            }
                        }
                    }
                    .fixedSize()
                }
            }
        }
    }

    private var macAddNodeSection: some View {
        MacSTSection(
            String(localized: "palveni_connect_add_node_section"),
            help: String(localized: "palveni_connect_add_node_footer")
        ) {
            MacSTGroup {
                // 加入密钥在前(推荐),代码在后。空列表上面已经有生成密钥这一颗按钮了。
                if !showsAddNodeGuide {
                    MacSTRow(String(localized: "palveni_connect_enroll_key_create"), divider: false) {
                        Button("palveni_connect_enroll_key_create", action: createEnrollKey)
                            .disabled(service.isBusy)
                    }
                }
                if let key = service.enrollKey {
                    MacSTRow(expiryText(key), divider: !showsAddNodeGuide, block: true) {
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
                MacSTRow(
                    String(localized: "palveni_connect_add_node_code"),
                    divider: !showsAddNodeGuide || service.enrollKey != nil
                ) {
                    HStack(spacing: 8) {
                        // 完整代码有 16 位(XXXX-XXXX-XXXX-XXXX),输入框放得下整串。
                        TextField("", text: $nodeCode)
                            .textFieldStyle(.roundedBorder)
                            .focused($nodeCodeFocused)
                            .onSubmit(approveNode)
                        Button("palveni_connect_add_node_action", action: approveNode)
                            .fixedSize()
                            .disabled(service.isBusy || nodeCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .frame(width: MacPalveniConnectSettingsSheet.controlWidth)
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
