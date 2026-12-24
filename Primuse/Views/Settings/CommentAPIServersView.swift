import PrimuseKit
import SwiftUI

/// 「评论 API 服务」设置页：用户自行配置评论接口地址与可选凭据，按列表顺序依次尝试。
/// 本应用不内置任何评论源；未配置启用源、也没开「评分与评论」时，播放页不展示查看评论入口。
struct CommentAPIServersView: View {
    @Environment(AudioPlayerService.self) private var player
    @State private var store: CommentAPIServerStore
    @State private var moderationStore: SongCommentModerationStore
    @State private var editorTarget: CommentAPIServerEditorTarget?
    @State private var isReordering = false
    @State private var showsClearModerationConfirm = false

    init(
        store: CommentAPIServerStore = .shared,
        moderationStore: SongCommentModerationStore = .shared
    ) {
        _store = State(initialValue: store)
        _moderationStore = State(initialValue: moderationStore)
    }

    var body: some View {
        #if os(macOS)
        macBody
            .sheet(item: $editorTarget) { target in
                CommentAPIServerEditorSheet(original: target.server, store: store, player: player)
            }
            .confirmationDialog(
                String(localized: "comments_moderation_clear_confirm"),
                isPresented: $showsClearModerationConfirm,
                titleVisibility: .visible
            ) {
                Button(String(localized: "comments_moderation_clear_all"), role: .destructive) {
                    moderationStore.clearAll()
                }
                Button(String(localized: "cancel"), role: .cancel) {}
            }
        #else
        iosBody
            .sheet(item: $editorTarget) { target in
                CommentAPIServerEditorSheet(original: target.server, store: store, player: player)
            }
            .confirmationDialog(
                String(localized: "comments_moderation_clear_confirm"),
                isPresented: $showsClearModerationConfirm,
                titleVisibility: .visible
            ) {
                Button(String(localized: "comments_moderation_clear_all"), role: .destructive) {
                    moderationStore.clearAll()
                }
                Button(String(localized: "cancel"), role: .cancel) {}
            }
        #endif
    }

    // MARK: - iOS

    #if !os(macOS)
    private var iosBody: some View {
        Form {
            Section {
                if store.servers.isEmpty {
                    Text("comments_server_none")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(store.servers.enumerated()), id: \.element.id) { index, server in
                        iosServerRow(server, index: index)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { // crash-pattern: allow swipe-destructive-deferred 当场删
                                    store.remove(id: server.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                Button {
                                    editorTarget = CommentAPIServerEditorTarget(server: server)
                                } label: {
                                    Label("edit", systemImage: "pencil")
                                }
                            }
                    }
                    .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                }
            } header: {
                HStack {
                    SettingsInfoHeader("comments_server_list") {
                        Text("comments_server_protocol_footer")
                    }
                    Spacer()
                    if store.servers.count > 1 {
                        Button(isReordering ? String(localized: "done") : String(localized: "reorder")) {
                            pmWithAnimation(.list) { isReordering.toggle() }
                        }
                        .font(.caption)
                        .textCase(nil)
                    }
                }
            }

            Section {
                Button {
                    editorTarget = CommentAPIServerEditorTarget(server: nil)
                } label: {
                    Label("comments_server_add", systemImage: "plus.circle")
                }
            } footer: {
                Text("comments_server_privacy_footer")
            }

            #if os(iOS)
            if store.hasEnabledServers {
                Section {
                    NavigationLink {
                        NowPlayingControlsEditorView()
                    } label: {
                        Label("player_style_editor_title", systemImage: "rectangle.bottomthird.inset.filled")
                    }
                    NavigationLink {
                        NowPlayingCarouselSettingsView()
                    } label: {
                        Label("player_carousel_title", systemImage: "rotate.3d")
                    }
                } header: {
                    SettingsInfoHeader("comments_player_placement_header") {
                        Text("comments_player_placement_footer")
                    }
                }
            }
            #endif

            if !moderationStore.isEmpty {
                Section {
                    if moderationStore.hiddenCommentCount > 0 {
                        LabeledContent("comments_moderation_hidden_comments") {
                            Text("\(moderationStore.hiddenCommentCount)")
                                .monospacedDigit()
                        }
                    }
                    if !moderationStore.moderation.blockedAuthorKeys.isEmpty {
                        NavigationLink {
                            BlockedCommentAuthorsView(store: moderationStore)
                        } label: {
                            LabeledContent("comments_moderation_blocked_authors") {
                                Text("\(moderationStore.blockedAuthorCount)")
                                    .monospacedDigit()
                            }
                        }
                    }
                    Button("comments_moderation_clear_all", role: .destructive) {
                        showsClearModerationConfirm = true
                    }
                } header: {
                    Text("comments_moderation_section")
                }
            }
        }
        .navigationTitle("comments_service_title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, isReordering ? .constant(.active) : .constant(.inactive))
        #endif
    }

    private func iosServerRow(_ server: CommentAPIServer, index: Int) -> some View {
        HStack(spacing: 12) {
            Button {
                editorTarget = CommentAPIServerEditorTarget(server: server)
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: server.name.isEmpty
                                 ? String(format: String(localized: "comments_server_row_title_format"), index + 1)
                                 : server.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(server.isEnabled ? .primary : .secondary)
                            if server.hasCredentials {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel(Text("credentials"))
                            }
                        }
                        Text(verbatim: server.address)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "pencil")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("", isOn: Binding(
                get: { server.isEnabled },
                set: { store.setEnabled($0, id: server.id) }
            ))
            .labelsHidden()
        }
    }
    #endif

    // MARK: - macOS

    #if os(macOS)
    private var macBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Label(String(localized: "comments_server_list"), systemImage: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    SettingsInfoButton {
                        Text("comments_server_protocol_footer")
                    }
                    Spacer()
                    Button {
                        editorTarget = CommentAPIServerEditorTarget(server: nil)
                    } label: {
                        Label(String(localized: "comments_server_add"), systemImage: "plus")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider().overlay(PMColor.divider)

                if store.servers.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 24))
                            .foregroundStyle(PMColor.textFaint)
                        Text("comments_server_none")
                            .font(.system(size: 13))
                            .foregroundStyle(PMColor.textMuted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ForEach(Array(store.servers.enumerated()), id: \.element.id) { index, server in
                        if index > 0 {
                            Divider().overlay(PMColor.divider).padding(.leading, 14)
                        }
                        macServerRow(server, index: index)
                    }
                }
            }
            .background(PMColor.bgElev, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }

            if !moderationStore.isEmpty {
                macModerationCard
            }

            Text("comments_server_privacy_footer")
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func macServerRow(_ server: CommentAPIServer, index: Int) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: server.name.isEmpty
                         ? String(format: String(localized: "comments_server_row_title_format"), index + 1)
                         : server.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(server.isEnabled ? PMColor.text : PMColor.textMuted)
                    if server.hasCredentials {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(PMColor.textFaint)
                            .accessibilityLabel(Text("credentials"))
                    }
                }
                Text(verbatim: server.address)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)

            if store.servers.count > 1 {
                HStack(spacing: 2) {
                    Button {
                        store.move(fromOffsets: IndexSet(integer: index), toOffset: max(0, index - 1))
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(index == 0)
                    .opacity(index == 0 ? 0.35 : 0.85)

                    Button {
                        store.move(fromOffsets: IndexSet(integer: index), toOffset: min(store.servers.count, index + 2))
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(index == store.servers.count - 1)
                    .opacity(index == store.servers.count - 1 ? 0.35 : 0.85)
                }
            }

            Button {
                editorTarget = CommentAPIServerEditorTarget(server: server)
            } label: {
                Text("edit")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Toggle("", isOn: Binding(
                snapshot: server.isEnabled,
                set: { store.setEnabled($0, id: server.id) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()

            Button(role: .destructive) {
                store.remove(id: server.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("delete"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var macModerationCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(String(localized: "comments_moderation_section"), systemImage: "eye.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Spacer()
                Button("comments_moderation_clear_all", role: .destructive) {
                    showsClearModerationConfirm = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().overlay(PMColor.divider)

            VStack(alignment: .leading, spacing: 8) {
                if moderationStore.hiddenCommentCount > 0 {
                    HStack {
                        Text("comments_moderation_hidden_comments")
                            .font(.system(size: 12.5))
                            .foregroundStyle(PMColor.textMuted)
                        Spacer()
                        Text("\(moderationStore.hiddenCommentCount)")
                            .font(.system(size: 12.5).monospacedDigit())
                            .foregroundStyle(PMColor.text)
                    }
                }
                ForEach(moderationStore.moderation.blockedAuthorKeys, id: \.self) { key in
                    HStack {
                        Text(verbatim: moderationStore.moderation.blockedAuthorNames[key] ?? key)
                            .font(.system(size: 12.5))
                            .foregroundStyle(PMColor.text)
                        Spacer()
                        Button("comments_moderation_unblock") {
                            moderationStore.unblockAuthor(key: key)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(PMColor.brand)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(PMColor.bgElev, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
    }
    #endif
}

private struct CommentAPIServerEditorTarget: Identifiable {
    let id = UUID()
    let server: CommentAPIServer?
}

/// 新增 / 编辑评论 API 服务表单（iOS 与 macOS 共用）。
struct CommentAPIServerEditorSheet: View {
    let original: CommentAPIServer?
    let store: CommentAPIServerStore
    let player: AudioPlayerService

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var addressDraft: CommentServerAddressDraft
    @State private var auth: CommentServerAuthorizationDraft
    @State private var headers: SourceCustomHeadersDraft
    @State private var palveniConnect: PalveniConnectBinding?
    @State private var saveFailed = false
    @State private var probeResult: SongCommentProbeResult?
    @State private var isProbing = false
    @State private var probeTask: Task<Void, Never>?
    @FocusState private var addressIsFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    init(original: CommentAPIServer?, store: CommentAPIServerStore, player: AudioPlayerService) {
        self.original = original
        self.store = store
        self.player = player
        _name = State(initialValue: original?.name ?? "")
        _addressDraft = State(initialValue: CommentServerAddressDraft(address: original?.address ?? ""))
        _auth = State(initialValue: CommentServerAuthorizationDraft(authorization: original?.authorization))
        _headers = State(initialValue: SourceCustomHeadersDraft(headers: original?.customHeaders ?? []))
        _palveniConnect = State(initialValue: original?.palveniConnect)
    }

    private var hasAuthorizationConflict: Bool {
        auth.method != .none && headers.headers.contains { $0.name.lowercased() == "authorization" }
    }

    private var canSubmit: Bool {
        addressDraft.address != nil && auth.isValid && headers.isValid && !hasAuthorizationConflict
    }

    private var showsInvalidAddress: Bool {
        addressDraft.address == nil && !addressDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            MacSheetHeader(
                Text(original == nil ? LocalizedStringKey("comments_server_add") : LocalizedStringKey("comments_server_edit")),
                systemImage: "bubble.left.and.text.bubble.right",
                onClose: close
            )
            formContent
                .frame(maxHeight: .infinity)
                .tint(PMColor.brand)
            MacSheetFooter {
                Button("cancel", action: close)
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                Button("save", action: save)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .frame(width: 520, height: 560)
        .background(PMColor.bg)
        .onDisappear { probeTask?.cancel() }
        #else
        NavigationStack {
            formContent
                .navigationTitle(original == nil
                                 ? String(localized: "comments_server_add")
                                 : String(localized: "comments_server_edit"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel", systemImage: "xmark", action: close)
                            .labelStyle(.iconOnly)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("save", systemImage: "checkmark", action: save)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmit)
                    }
                }
        }
        .onDisappear { probeTask?.cancel() }
        #endif
    }

    private var formContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                card { addressSection }
                card { authenticationSection }
                card {
                    headersSection
                    Divider().padding(.leading, 40)
                    CommentServerPalveniConnectSection(binding: $palveniConnect, address: addressDraft.address ?? "")
                }
                connectionTest
            }
            .textFieldStyle(.plain)
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        #if os(iOS)
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
        .onChange(of: addressDraft) { invalidateProbe() }
        .onChange(of: auth) { invalidateProbe() }
        .onChange(of: headers.rows) { invalidateProbe() }
        .onChange(of: palveniConnect) { invalidateProbe() }
        .alert("credential_save_failed_title", isPresented: $saveFailed) {
            Button("ok", role: .cancel) {}
        }
    }

    private func card(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            #if os(macOS)
            .pmCard(cornerRadius: 12, overOpaqueBackground: true)
            #else
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            #endif
    }

    @ViewBuilder private var addressSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    addressTitle.fixedSize()
                    Spacer(minLength: 0)
                    schemePicker.frame(width: 146)
                }
                VStack(alignment: .leading, spacing: 10) {
                    addressTitle
                    schemePicker
                }
            }
            TextField("comments_server_address_placeholder", text: Binding(
                get: { addressDraft.text }, set: { addressDraft.edit($0) }
            ), axis: .vertical)
            .focused($addressIsFocused)
            .accessibilityLabel(Text("comments_server_address"))
            .lineLimit(1...5)
            .font(.callout)
            .lineSpacing(3)
            #if os(iOS)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
            .environment(\.layoutDirection, .leftToRight)
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if addressIsFocused || showsInvalidAddress {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(showsInvalidAddress ? AnyShapeStyle(.red) : AnyShapeStyle(.tint), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { addressIsFocused = true }
            if showsInvalidAddress {
                errorText("comments_server_invalid_address")
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 4)
        fieldRow("comments_server_name") {
            TextField("comments_server_name_placeholder", text: $name)
        }
    }

    private var addressTitle: some View {
        HStack(spacing: 10) {
            CommentSettingSymbol(name: "link")
            SettingsInfoHeader("comments_server_address") {
                Text("comments_server_address_hint")
            }
            .font(.body.weight(.semibold))
        }
    }

    private var schemePicker: some View {
        Picker("source_address_transport", selection: $addressDraft.scheme) {
            Text(verbatim: "HTTPS").tag(CommentServerAddressDraft.Scheme.https)
            Text(verbatim: "HTTP").tag(CommentServerAddressDraft.Scheme.http)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
    }

    private func fieldRow(_ title: LocalizedStringKey, @ViewBuilder field: () -> some View) -> some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                             : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            Text(title)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            field()
                .accessibilityLabel(Text(title))
                .multilineTextAlignment(stacked ? .leading : .trailing)
                .frame(minWidth: 96, maxWidth: .infinity)
        }
        .font(.callout)
        .padding(.vertical, stacked ? 10 : 4)
        .frame(minHeight: 46)
    }

    @ViewBuilder private var authenticationSection: some View {
        Menu {
            Picker("auth_method", selection: $auth.method) {
                Text("comments_server_auth_none").tag(CommentServerAuthorizationDraft.Method.none)
                Text(verbatim: "Authorization").tag(CommentServerAuthorizationDraft.Method.authorization)
                Text("comments_server_auth_basic").tag(CommentServerAuthorizationDraft.Method.basic)
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 10) {
                CommentSettingSymbol(name: "key.fill")
                Text("auth_method").font(.body.weight(.semibold))
                Spacer(minLength: 0)
                Group {
                    switch auth.method {
                    case .none: Text("comments_server_auth_none")
                    case .authorization: Text(verbatim: "Authorization")
                    case .basic: Text("comments_server_auth_basic")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        switch auth.method {
        case .none:
            EmptyView()
        case .authorization:
            Divider()
            HStack(spacing: 10) {
                #if os(iOS)
                RevealableSecureField(title: "comments_server_auth", text: $auth.rawValue, textContentType: nil)
                #else
                RevealableSecureField(title: "comments_server_auth", text: $auth.rawValue)
                #endif
                SettingsInfoButton { Text("comments_server_auth_footer") }
            }
            .font(.callout)
            .frame(minHeight: 48)
        case .basic:
            Divider()
            fieldRow("username") {
                TextField("", text: $auth.username)
                    .textContentType(.username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            Divider()
            fieldRow("password") {
                RevealableSecureField(title: "", text: $auth.password)
            }
        }
        if hasAuthorizationConflict {
            errorText("comments_server_auth_conflict").padding(.bottom, 10)
        } else if auth.method == .basic, !auth.username.isEmpty, !auth.password.isEmpty, !auth.isValid {
            errorText("auth_username_password_invalid").padding(.bottom, 10)
        }
    }

    private func errorText(_ key: LocalizedStringKey) -> some View {
        Text(key).font(.footnote).foregroundStyle(.red)
    }

    private var headersSection: some View {
        @Bindable var draft = headers
        let names = headers.headers.map(\.name).joined(separator: ", ")
        return CommentServerOption(
            title: "custom_headers_title", symbol: "list.bullet.rectangle",
            summary: names, hasError: !headers.isValid || hasAuthorizationConflict
        ) {
            ForEach($draft.rows) { $row in
                headerFields($row)
            }
            HStack {
                if headers.canAddRow {
                    Button { headers.addRow() } label: {
                        Label("custom_headers_add", systemImage: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                }
                Spacer()
                SettingsInfoButton { Text("custom_headers_footer") }
            }
            .frame(minHeight: 36)
        }
    }

    private func headerFields(_ row: Binding<SourceCustomHeadersDraft.Row>) -> some View {
        let id = row.wrappedValue.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                fieldRow("custom_header_name_placeholder") {
                    TextField("", text: row.name)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        #endif
                        .autocorrectionDisabled()
                }
                Button(role: .destructive) { headers.removeRow(id) } label: {
                    Image(systemName: "minus.circle").frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("delete"))
            }
            Divider()
            fieldRow("custom_header_value_placeholder") {
                #if os(iOS)
                RevealableSecureField(title: "", text: row.value, textContentType: nil)
                #else
                RevealableSecureField(title: "", text: row.value)
                #endif
            }
            if let violation = headers.violation(for: id) {
                errorText(LocalizedStringKey(violation.localizationKey)).padding(.bottom, 10)
            }
        }
        .padding(.horizontal, 12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    private var connectionTest: some View {
        let available = player.currentSong != nil && canSubmit
        return VStack(spacing: 8) {
            Button(action: runProbe) {
                HStack(spacing: 8) {
                    if isProbing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "waveform")
                    }
                    Text("comments_server_test")
                }
                .font(.callout.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(.foreground.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(available ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .disabled(!available || isProbing)
            if let probeResult {
                probeResultText(probeResult).font(.footnote)
            } else if player.currentSong == nil {
                Text("comments_server_test_needs_song")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
    }

    private func invalidateProbe() {
        probeTask?.cancel()
        isProbing = false
        probeResult = nil
    }

    @ViewBuilder
    private func probeResultText(_ result: SongCommentProbeResult) -> some View {
        switch result {
        case .found(let total, let loadedCount):
            let count = total ?? loadedCount
            Label(
                String(format: String(localized: "comments_server_test_ok_format"), count),
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
        case .empty:
            Label("comments_server_test_empty", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(
                String(format: String(localized: "comments_server_test_failed_format"), message),
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
        }
    }

    private func runProbe() {
        guard canSubmit, let song = player.currentSong, let normalized = addressDraft.address else { return }
        let server = CommentAPIServer(
            id: original?.id ?? UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            address: normalized,
            authorization: auth.authorization,
            customHeaders: headers.headers,
            palveniConnect: palveniConnect
        )
        let query = SongCommentQuery(song: song)
        probeTask?.cancel()
        probeResult = nil
        isProbing = true
        probeTask = Task {
            let result = await SongCommentService.probe(server: server, query: query)
            guard !Task.isCancelled else { return }
            probeResult = result
            isProbing = false
        }
    }

    private func save() {
        guard canSubmit, let normalized = addressDraft.address else { return }
        let saved: Bool
        if let original {
            saved = store.update(
                id: original.id,
                name: name,
                address: normalized,
                authorization: auth.authorization,
                customHeaders: headers.headers,
                palveniConnect: palveniConnect
            )
        } else {
            saved = store.add(
                name: name,
                address: normalized,
                authorization: auth.authorization,
                customHeaders: headers.headers,
                palveniConnect: palveniConnect
            )
        }
        if saved { close() } else { saveFailed = true }
    }

    private func close() {
        probeTask?.cancel()
        dismiss()
    }
}

struct CommentSettingSymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.subheadline.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .foregroundStyle(.tint)
            .frame(width: 30, height: 30)
            .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }
}

struct CommentServerOption<Content: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    let summary: String
    var hasError = false
    @ViewBuilder let content: () -> Content
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { expanded.toggle() }
        } label: {
            HStack(spacing: 10) {
                CommentSettingSymbol(name: symbol)
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if hasError {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                } else if !expanded && !summary.isEmpty {
                    Text(verbatim: summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(expanded ? "library_release_date_expanded" : "library_release_date_collapsed"))
        if expanded {
            VStack(alignment: .leading, spacing: 10, content: content)
                .font(.callout)
                .padding(.bottom, 10)
        }
    }
}

#if !os(macOS)
private struct BlockedCommentAuthorsView: View {
    let store: SongCommentModerationStore

    var body: some View {
        List {
            ForEach(store.moderation.blockedAuthorKeys, id: \.self) { key in
                HStack {
                    Text(verbatim: store.moderation.blockedAuthorNames[key] ?? key)
                    Spacer()
                    Button("comments_moderation_unblock") {
                        store.unblockAuthor(key: key)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .navigationTitle("comments_moderation_blocked_authors")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
#endif
