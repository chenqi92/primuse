import SwiftUI
#if os(iOS)
import SafariServices
#elseif os(macOS)
import AppKit
#endif
import PrimuseKit

/// 听歌记录上报 (scrobble) 设置 — Last.fm / ListenBrainz。
/// Last.fm 走 desktop auth flow (in-app Safari + 内置 API key);
/// ListenBrainz 走用户 token 直接粘贴。
struct ScrobbleSettingsView: View {
    @State private var settings = ScrobbleSettingsStore.shared
    @State private var service = ScrobbleService.shared

    @State private var listenBrainzDraft = ListenBrainzConnectionDraft()
    @State private var listenBrainzValid: Bool? = nil  // nil=未测试, true=有效, false=无效
    /// 点了验证但限流、服务故障或断网,确认不了 token 有效还是无效。
    @State private var listenBrainzUnconfirmed = false
    @State private var isValidatingLB = false
    @State private var lastFmAPIKey: String = ""
    @State private var lastFmAPISecret: String = ""
    @State private var lastFmConnected: Bool = false
    /// 已登录, 但 Last.fm 拒绝了这次登录的 session (被撤销或失效), 要重新登录。
    @State private var lastFmRejected = false
    @State private var lastFmUsername: String = ""
    @State private var isLoggingInLastFm: Bool = false
    @State private var lastFmError: String?
    @State private var showLastFmSignOutConfirm = false
    /// 「使用自己的 application」高级区是否展开。如果用户已经粘过自己的
    /// key, 默认展开让他们能看见; 否则收起 (大部分人用 app 内置 default)。
    @State private var showLastFmAdvanced = false
    /// 两步授权流程暂存的 token —— 第一步打开 Last.fm 授权页时拿到,
    /// 第二步在网页关闭/返回应用后拿这个去换 sessionKey。
    /// nil = 还没开始 / 已经完成 / 取消; non-nil = 等待用户授权确认中。
    @State private var lastFmPendingToken: String?
    #if os(iOS)
    @State private var lastFmAuthSession: LastFmAuthSession?
    #endif
    @State private var credentialSaveError: String?

    @State private var showClearQueueConfirm = false

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .onAppear { loadStoredTokens() }
        .onChange(of: listenBrainzDraft) { _, _ in refreshListenBrainzStatus() }
        .onChange(of: service.rejectedCredentials) { _, _ in refreshCredentialRejections() }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard lastFmPendingToken != nil,
                  !lastFmConnected,
                  !isLoggingInLastFm else { return }
            Task { await confirmLastFmAuthorization(showError: false) }
        }
        .sheet(item: $lastFmAuthSession, onDismiss: {
            guard lastFmPendingToken != nil,
                  !lastFmConnected,
                  !isLoggingInLastFm else { return }
            Task { await confirmLastFmAuthorization(showError: true) }
        }) { session in
            LastFmAuthSafariView(url: session.url)
                .ignoresSafeArea()
        }
        #else
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard lastFmPendingToken != nil,
                  !lastFmConnected,
                  !isLoggingInLastFm else { return }
            Task { await confirmLastFmAuthorization(showError: false) }
        }
        #endif
        .alert("scrobble_lastfm_signout_confirm", isPresented: $showLastFmSignOutConfirm) {
            Button("scrobble_lastfm_signout", role: .destructive) {
                guard LastFmCredentialsStore.signOut() else {
                    credentialSaveError = String(localized: "credential_save_failed_message")
                    return
                }
                lastFmConnected = false
                lastFmRejected = false
                lastFmUsername = ""
                lastFmPendingToken = nil
                NotificationCenter.default.post(name: .scrobbleSettingsChanged, object: nil)
            }
            Button("cancel", role: .cancel) {}
        }
        .alert(String(localized: "scrobble_lastfm_err_title"),
               isPresented: Binding(get: { lastFmError != nil },
                                    set: { if !$0 { lastFmError = nil } })) {
            Button("ok", role: .cancel) {}
        } message: { Text(lastFmError ?? "") }
        .alert(String(localized: "credential_save_failed_title"),
               isPresented: Binding(get: { credentialSaveError != nil },
                                    set: { if !$0 { credentialSaveError = nil } })) {
            Button("ok", role: .cancel) {}
        } message: { Text(credentialSaveError ?? "") }
        #if os(macOS)
        // iOS 的清空确认挂在表单里的按钮上（见 queueSection）。
        .confirmationDialog("scrobble_clear_queue_confirm", isPresented: $showClearQueueConfirm, titleVisibility: .visible) {
            Button("clear_all", role: .destructive) {
                service.clearQueue()
            }
            Button("cancel", role: .cancel) {}
        }
        #endif
    }

    private var iosBody: some View {
        Form {
            listenRuleSection
            Section {
                Toggle(isOn: $settings.reportPlaybackToServer) {
                    SettingsInfoLabel("scrobble_report_to_server") {
                        Text("scrobble_report_to_server_footer")
                    }
                }
                .settingsAnchor("scrobble.server")
            }
            Section {
                Toggle(isOn: $settings.isEnabled.pmAnimated()) {
                    SettingsInfoLabel("scrobble_enabled") {
                        Text("scrobble_overall_footer")
                    }
                }
                .settingsAnchor("scrobble.enabled")
                if settings.isEnabled {
                    Toggle("scrobble_send_now_playing", isOn: $settings.sendNowPlaying)
                    .settingsAnchor("scrobble.nowPlaying")
                    .pmFadeTransition()
                }
            }

            // Section 里有 ForEach, 位移会在 Form 里引发多轮重布局, 只用透明度。
            if settings.isEnabled {
                listenBrainzSection
                    .pmFadeTransition()
                lastFmSection
                    .pmFadeTransition()
                queueSection
                    .pmFadeTransition()
            }
        }
        .navigationTitle("scrobble_title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }


    #if os(macOS)
    /// 设置窗口里「听歌记录」那一页的内容：统一走 `MacSTSection` / `MacSTGroup` / `MacSTRow`，
    /// Last.fm 授权直接在系统浏览器打开并页内两步切换，不再弹出闪退式二级 Sheet。
    private var macBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            macRulesSection
            macMasterSection

            if settings.isEnabled {
                macLastFmSection
                    .pmAppearFade(.contentAppear)
                macListenBrainzSection
                    .pmAppearFade(.contentAppear)
                macQueueSection
                    .pmAppearFade(.contentAppear)
            } else {
                macDisabledState
                    .pmAppearFade(.contentAppear)
            }

            macFooterStatusLine
        }
    }

    private var macFooterStatusLine: some View {
        HStack(spacing: 8) {
            Image(systemName: service.recentReports.isEmpty ? "lock.shield" : "checkmark.seal.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(service.recentReports.isEmpty ? PMColor.textFaint : PMColor.ok)
            Text(verbatim: macFooterStatus)
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private var macFooterStatus: String {
        let n = service.recentReports.count
        if n == 0 { return String(localized: "scrobble_mac_footer_empty") }
        return String(format: String(localized: "scrobble_mac_footer_success_format"), n)
    }

    private var macRulesSection: some View {
        MacSTSection(String(localized: "listen_rule_section")) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "listen_rule_percent"),
                    help: String(localized: "listen_rule_percent_info"),
                    divider: false
                ) {
                    MacSTPicker(
                        selection: listenPercentBinding,
                        options: ListenCountRule.percentChoices.map { ($0, Self.percentText($0)) },
                        width: 110
                    )
                }
                .settingsAnchor("scrobble.listenPercent")

                MacSTRow(
                    String(localized: "listen_rule_long_track"),
                    help: String(localized: "listen_rule_long_track_info")
                ) {
                    MacSTToggle(isOn: $settings.listenCountRule.countsAfterFourMinutes)
                }
                .settingsAnchor("scrobble.listenLongTrack")

                MacSTRow(
                    String(localized: "listen_rule_local_history"),
                    help: String(localized: "listen_rule_local_history_info")
                ) {
                    MacSTToggle(isOn: $settings.countsListeningHistoryByRule)
                }
                .settingsAnchor("scrobble.listenLocalHistory")

                MacSTRow(
                    String(localized: "scrobble_report_to_server"),
                    help: String(localized: "scrobble_report_to_server_footer")
                ) {
                    MacSTToggle(isOn: $settings.reportPlaybackToServer)
                }
                .settingsAnchor("scrobble.server")
            }
        }
    }

    private var macMasterSection: some View {
        MacSTSection(String(localized: "scrobble_title")) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "scrobble_enabled"),
                    hint: String(localized: "scrobble_mac_enabled_subtitle"),
                    help: String(localized: "scrobble_overall_footer"),
                    divider: false
                ) {
                    MacSTToggle(isOn: $settings.isEnabled)
                }
                .settingsAnchor("scrobble.enabled")

                if settings.isEnabled {
                    MacSTRow(
                        String(localized: "scrobble_send_now_playing"),
                        hint: String(localized: "scrobble_mac_now_playing_subtitle")
                    ) {
                        MacSTToggle(isOn: $settings.sendNowPlaying)
                    }
                    .settingsAnchor("scrobble.nowPlaying")
                    .pmFadeTransition(motion: .list)
                }
            }
        }
    }

    private var macListenBrainzSection: some View {
        MacSTSection(ScrobbleProviderID.listenBrainz.displayName) {
            MacSTGroup {
                MacSTRow(
                    ScrobbleProviderID.listenBrainz.displayName,
                    hint: listenBrainzDraft.matchesSavedCredentials && listenBrainzValid == true
                        ? String(localized: "scrobble_mac_token_saved")
                        : String(localized: "scrobble_mac_user_token_login"),
                    help: String(localized: "scrobble_lb_server_footer"),
                    divider: false
                ) {
                    MacSTToggle(isOn: providerToggleBinding(.listenBrainz))
                }

                if settings.enabledProviders.contains(.listenBrainz) {
                    MacSTRow("", block: true) {
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("scrobble_lb_server_placeholder", text: $listenBrainzDraft.serverText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .autocorrectionDisabled()
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(PMColor.bg, in: .rect(cornerRadius: 6))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(listenBrainzDraft.baseURL == nil ? PMColor.bad : PMColor.cardBorder, lineWidth: 0.5)
                                }

                            if listenBrainzDraft.baseURL == nil {
                                Text("scrobble_lb_server_invalid")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(PMColor.bad)
                            }

                            macSecretField("scrobble_user_token", text: $listenBrainzDraft.token)
                                .disabled(listenBrainzDraft.baseURL == nil)

                            HStack(spacing: 8) {
                                MacSTButton(title: String(localized: "save"), systemImage: "key.fill", prominent: true) {
                                    saveListenBrainzCredentials()
                                }
                                .disabled(!listenBrainzDraft.canSave)

                                MacSTButton(
                                    title: isValidatingLB ? String(localized: "scrobble_mac_validating") : String(localized: "scrobble_validate"),
                                    systemImage: "checkmark.shield"
                                ) {
                                    Task { await validateListenBrainz() }
                                }
                                .disabled(listenBrainzDraft.trimmedToken.isEmpty || isValidatingLB)

                                if let valid = listenBrainzValid {
                                    Label(valid ? String(localized: "scrobble_token_valid") : String(localized: "scrobble_token_invalid"), systemImage: valid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(valid ? PMColor.ok : PMColor.bad)
                                } else if listenBrainzUnconfirmed {
                                    Label(String(localized: "scrobble_token_unconfirmed"), systemImage: "exclamationmark.circle.fill")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(PMColor.textMuted)
                                }

                                Spacer()

                                if listenBrainzDraft.baseURL == ListenBrainzServerAddress.officialURL {
                                    Link(destination: URL(string: "https://listenbrainz.org/profile/")!) {
                                        Image(systemName: "arrow.up.right.square")
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(PMColor.textMuted)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .settingsAnchor("scrobble.listenBrainz")
    }

    private var macLastFmSection: some View {
        MacSTSection(ScrobbleProviderID.lastFm.displayName) {
            MacSTGroup {
                MacSTRow(
                    ScrobbleProviderID.lastFm.displayName,
                    hint: lastFmSubtitle,
                    help: String(localized: "scrobble_lastfm_advanced_hint"),
                    divider: false
                ) {
                    MacSTToggle(isOn: providerToggleBinding(.lastFm))
                }

                if settings.enabledProviders.contains(.lastFm) {
                    if lastFmConnected {
                        MacSTRow(lastFmConnectionStatus) {
                            MacSTButton(
                                title: String(localized: "scrobble_lastfm_signout"),
                                systemImage: "rectangle.portrait.and.arrow.right",
                                destructive: true
                            ) {
                                showLastFmSignOutConfirm = true
                            }
                        }
                        .pmAppearFade(.control)
                    } else if let token = lastFmPendingToken {
                        MacSTRow(String(localized: "scrobble_mac_waiting_browser_auth")) {
                            MacSTButton(
                                title: String(localized: "scrobble_lastfm_cancel_pending"),
                                systemImage: "chevron.backward"
                            ) {
                                cancelPendingLastFmAuthorization()
                            }
                            .disabled(isLoggingInLastFm)
                            MacSTButton(
                                title: String(localized: "scrobble_lastfm_reopen_authorization"),
                                systemImage: "safari"
                            ) {
                                reopenLastFmAuthorization(token: token)
                            }
                            .disabled(isLoggingInLastFm)
                            MacSTButton(
                                title: isLoggingInLastFm ? String(localized: "scrobble_mac_confirming") : String(localized: "scrobble_mac_i_authorized"),
                                systemImage: "checkmark.shield",
                                prominent: true
                            ) {
                                Task { await confirmLastFmAuthorization(showError: true) }
                            }
                            .disabled(isLoggingInLastFm)
                        }
                        .pmAppearFade(.control)
                    } else {
                        MacSTRow("", block: true) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    MacSTButton(
                                        title: isLoggingInLastFm ? String(localized: "scrobble_mac_connecting") : String(localized: "scrobble_lastfm_connect"),
                                        systemImage: "person.badge.shield.checkmark",
                                        prominent: true
                                    ) {
                                        if LastFmCredentialsStore.effectiveAPIKey().isEmpty
                                            || LastFmCredentialsStore.effectiveAPISecret().isEmpty {
                                            pmWithAnimation(.panel) { showLastFmAdvanced = true }
                                            lastFmError = String(localized: "scrobble_lastfm_err_missing_creds")
                                        } else {
                                            Task { await beginLastFmAuthorization() }
                                        }
                                    }
                                    .disabled(isLoggingInLastFm)

                                    Spacer()

                                    Link(destination: URL(string: "https://www.last.fm/api/account/create")!) {
                                        Text("scrobble_mac_create_api_app")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(PMColor.textMuted)
                                    }
                                }

                                DisclosureGroup(isExpanded: $showLastFmAdvanced) {
                                    VStack(alignment: .leading, spacing: 8) {
                                        macSecretField("api_key", text: $lastFmAPIKey)
                                            .onChange(of: lastFmAPIKey) { _, newVal in
                                                saveLastFmAPIKey(newVal)
                                            }
                                        macSecretField("scrobble_api_secret", text: $lastFmAPISecret)
                                            .onChange(of: lastFmAPISecret) { _, newVal in
                                                saveLastFmAPISecret(newVal)
                                            }
                                    }
                                    .padding(.top, 8)
                                } label: {
                                    Label("scrobble_lastfm_advanced_title", systemImage: "key")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(PMColor.textMuted)
                                }
                                .settingsAnchor("scrobble.lastFMAdvanced")
                            }
                        }
                        .pmAppearFade(.control)
                    }
                }
            }
        }
        .settingsAnchor("scrobble.lastFM")
    }

    private var macQueueSection: some View {
        MacSTSection(String(localized: "scrobble_queue_section")) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "scrobble_queue_section"),
                    hint: String(localized: "scrobble_mac_queue_subtitle"),
                    divider: false
                ) {
                    Text("\(service.pendingCount)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PMColor.textMuted)
                    if service.pendingCount > 0 {
                        MacSTButton(title: String(localized: "scrobble_retry_now"), systemImage: "arrow.clockwise") {
                            service.retryPendingNow()
                        }
                        MacSTButton(title: String(localized: "scrobble_clear_queue"), systemImage: "trash", destructive: true) {
                            showClearQueueConfirm = true
                        }
                    }
                }
                .settingsAnchor("scrobble.retryQueue")

                MacSTRow(
                    String(localized: "scrobble_mac_recent_reports_title"),
                    hint: service.recentReports.isEmpty
                        ? String(localized: "scrobble_mac_no_recent_reports")
                        : String(localized: "scrobble_mac_recent_reports_subtitle")
                ) {
                    Text("\(service.recentReports.count)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PMColor.textMuted)
                }

                ForEach(Array(service.recentReports.prefix(5))) { report in
                    MacSTRow(
                        report.entry.title,
                        hint: "\(report.entry.artist) · \(relativeReportTime(report.submittedAt))"
                    ) {
                        Text(verbatim: report.provider.displayName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(PMColor.brand)
                            .padding(.horizontal, 7)
                            .frame(height: 21)
                            .background(PMColor.brand.opacity(0.12), in: .capsule)
                    }
                }
            }
        }
    }

    private var macDisabledState: some View {
        MacSTSection {
            MacSTGroup {
                VStack(spacing: 8) {
                    Image(systemName: "pause.circle")
                        .font(.system(size: 28))
                        .foregroundStyle(PMColor.textFaint)
                    Text("scrobble_mac_disabled_title")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Text("scrobble_mac_disabled_desc")
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
        }
    }

    private var lastFmSubtitle: String {
        if lastFmConnected {
            return lastFmUsername.isEmpty ? String(localized: "scrobble_mac_session_saved") : "@\(lastFmUsername)"
        }
        if lastFmPendingToken != nil { return String(localized: "scrobble_mac_waiting_authorization") }
        return String(localized: "scrobble_mac_browser_oauth")
    }

    private func macSecretField(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        SecureField(title, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(PMColor.bg.opacity(0.72), in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
    }
    #endif

    // MARK: - ListenBrainz

    private var listenBrainzSection: some View {
        Section {
            HStack {
                Image(systemName: "music.note.list")
                    .foregroundStyle(.purple)
                Text("ListenBrainz")
                    .fontWeight(.medium)
                Spacer()
                Toggle("", isOn: providerToggleBinding(.listenBrainz))
                    .labelsHidden()
            }
            .settingsAnchor("scrobble.listenBrainz")

            if settings.enabledProviders.contains(.listenBrainz) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("scrobble_lb_server_placeholder", text: $listenBrainzDraft.serverText)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .textContentType(.URL)
                        #endif
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                    if listenBrainzDraft.baseURL == nil {
                        Text("scrobble_lb_server_invalid")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                RevealableSecureField(title: "scrobble_lb_token_placeholder", text: $listenBrainzDraft.token)
                    .textContentType(.password)
                    .disabled(listenBrainzDraft.baseURL == nil)

                HStack {
                    Button("save") { saveListenBrainzCredentials() }
                        .buttonStyle(.borderless)
                        .disabled(!listenBrainzDraft.canSave)

                    Button {
                        Task { await validateListenBrainz() }
                    } label: {
                        if isValidatingLB {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("scrobble_validate")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(listenBrainzDraft.trimmedToken.isEmpty || isValidatingLB)

                    Spacer()

                    if let v = listenBrainzValid {
                        if v {
                            Label("scrobble_token_valid", systemImage: "checkmark.circle.fill")
                                .font(.caption).foregroundStyle(.green)
                        } else {
                            Label("scrobble_token_invalid", systemImage: "xmark.circle.fill")
                                .font(.caption).foregroundStyle(.red)
                        }
                    } else if listenBrainzUnconfirmed {
                        Label("scrobble_token_unconfirmed", systemImage: "exclamationmark.circle.fill")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if listenBrainzDraft.baseURL == ListenBrainzServerAddress.officialURL {
                    Link(destination: URL(string: "https://listenbrainz.org/profile/")!) {
                        Label("scrobble_lb_get_token", systemImage: "arrow.up.right.square")
                            .font(.caption)
                    }
                }
            }
        } header: {
            SettingsInfoHeader("scrobble_provider_section") {
                if listenBrainzDraft.baseURL == ListenBrainzServerAddress.officialURL {
                    Text("scrobble_lb_footer")
                }
                Text("scrobble_lb_server_footer")
            }
        }
    }

    // MARK: - Last.fm

    private var lastFmSection: some View {
        Section {
            HStack {
                Image(systemName: "waveform")
                    .foregroundStyle(.red)
                Text("Last.fm")
                    .fontWeight(.medium)
                Spacer()
                Toggle("", isOn: providerToggleBinding(.lastFm))
                    .labelsHidden()
            }
            .settingsAnchor("scrobble.lastFM")

            if settings.enabledProviders.contains(.lastFm) {
                // 三态：旧的一态直接消失、新的一态淡入。交叉淡入会让两态同时
                // 留在容器布局里, 把后面的内容顶开再弹回。
                if lastFmConnected {
                    // 已登录: 显示用户名 + 登出; 服务端拒绝了这次登录时提示重新登录
                    HStack {
                        Image(systemName: lastFmRejected ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(lastFmRejected ? Color.red : Color.green)
                        Text(lastFmConnectionStatus)
                            .font(.subheadline)
                        Spacer()
                    }
                    .pmAppearFade(.control)
                    Button(role: .destructive) {
                        showLastFmSignOutConfirm = true
                    } label: {
                        Label("scrobble_lastfm_signout", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .pmAppearFade(.control)
                } else if let token = lastFmPendingToken {
                    // Step 2: 已经打开过授权页, 等用户回来后检查授权状态。
                    HStack {
                        Image(systemName: "safari").foregroundStyle(.blue)
                        Text("scrobble_lastfm_pending_hint").font(.subheadline)
                        Spacer()
                    }
                    .pmAppearFade(.control)
                    Button {
                        reopenLastFmAuthorization(token: token)
                    } label: {
                        Label("scrobble_lastfm_reopen_authorization", systemImage: "safari")
                    }
                    .disabled(isLoggingInLastFm)
                    .pmAppearFade(.control)
                    Button {
                        Task { await confirmLastFmAuthorization(showError: true) }
                    } label: {
                        HStack {
                            if isLoggingInLastFm {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "checkmark.shield")
                            }
                            Text("scrobble_lastfm_confirm_authorized")
                        }
                    }
                    .disabled(isLoggingInLastFm)
                    .pmAppearFade(.control)
                    Button("scrobble_lastfm_cancel_pending", role: .destructive) {
                        cancelPendingLastFmAuthorization()
                    }
                    .disabled(isLoggingInLastFm)
                    .pmAppearFade(.control)
                } else {
                    // Step 1: 拿 token + 在 App 内打开 Last.fm 授权页。Last.fm
                    // 会在同一网页内处理登录, 授权后用户点 Done 回到 App。
                    Button {
                        Task { await beginLastFmAuthorization() }
                    } label: {
                        HStack {
                            if isLoggingInLastFm {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "person.badge.shield.checkmark")
                            }
                            Text("scrobble_lastfm_connect")
                        }
                    }
                    .disabled(isLoggingInLastFm
                              || (LastFmCredentialsStore.effectiveAPIKey().isEmpty)
                              || (LastFmCredentialsStore.effectiveAPISecret().isEmpty))
                    .pmAppearFade(.control)

                    DisclosureGroup(isExpanded: $showLastFmAdvanced) {
                        VStack(alignment: .leading, spacing: 8) {
                            RevealableSecureField(title: "scrobble_lastfm_api_key_placeholder", text: $lastFmAPIKey)
                                .textContentType(.password)
                                .onChange(of: lastFmAPIKey) { _, newVal in
                                    saveLastFmAPIKey(newVal)
                                }
                            RevealableSecureField(title: "scrobble_lastfm_api_secret_placeholder", text: $lastFmAPISecret)
                                .textContentType(.password)
                                .onChange(of: lastFmAPISecret) { _, newVal in
                                    saveLastFmAPISecret(newVal)
                                }
                            Link(destination: URL(string: "https://www.last.fm/api/account/create")!) {
                                Label("scrobble_lastfm_register_app", systemImage: "arrow.up.right.square")
                                    .font(.caption)
                            }
                        }
                        .padding(.top, 4)
                    } label: {
                        Label("scrobble_lastfm_advanced_title", systemImage: "key")
                            .font(.subheadline)
                    }
                    .pmAppearFade(.control)
                }
            }
        } header: {
            SettingsInfoHeader("Last.fm") {
                Text("scrobble_lastfm_default_footer")
                Text("scrobble_lastfm_advanced_hint")
            }
        }
    }

    /// Step 1: 拿 token + 打开 Last.fm 授权页。完成后 token 暂存到
    /// `lastFmPendingToken`, UI 切到 Step 2 (等用户返回后检查授权状态)。
    private func beginLastFmAuthorization() async {
        isLoggingInLastFm = true
        defer { isLoggingInLastFm = false }
        do {
            let request = try await LastFmAuthService.startLogin()
            LastFmCredentialsStore.savePendingAuthToken(request.token)
            lastFmPendingToken = request.token
            #if os(macOS)
            NSWorkspace.shared.open(request.url)
            #elseif os(iOS)
            lastFmAuthSession = LastFmAuthSession(token: request.token, url: request.url)
            #endif
        } catch {
            lastFmError = error.localizedDescription
        }
    }

    private func reopenLastFmAuthorization(token: String) {
        do {
            let url = try LastFmAuthService.authorizationURL(token: token)
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #elseif os(iOS)
            lastFmAuthSession = LastFmAuthSession(token: token, url: url)
            #endif
        } catch {
            lastFmError = error.localizedDescription
        }
    }

    /// Step 2: 用户在 Last.fm 点完 Allow 后关闭网页/回到 app, 用暂存
    /// 的 token 换 sessionKey。`showError=false` 用于 foreground 自动探测,
    /// 未授权时保持 pending, 不打扰用户。
    private func confirmLastFmAuthorization(showError: Bool) async {
        guard let token = lastFmPendingToken else { return }
        isLoggingInLastFm = true
        defer { isLoggingInLastFm = false }
        do {
            let username = try await LastFmAuthService.completeLogin(token: token)
            lastFmUsername = username
            lastFmConnected = true
            lastFmPendingToken = nil
            NotificationCenter.default.post(name: .scrobbleSettingsChanged, object: nil)
            // 重新登录换了 session: 被拒期间存着的记录马上补报。
            refreshCredentialRejections()
            service.retryPendingNow()
        } catch {
            if showError {
                lastFmError = error.localizedDescription
            }
        }
    }

    // MARK: - 计入规则

    /// 一首歌听够多少算听过：服务器回传、Last.fm / ListenBrainz 都按它，本机记录可选跟随。
    private var listenRuleSection: some View {
        Section {
            Picker(selection: listenPercentBinding) {
                ForEach(ListenCountRule.percentChoices, id: \.self) { percent in
                    Text(verbatim: Self.percentText(percent)).tag(percent)
                }
            } label: {
                SettingsInfoLabel("listen_rule_percent") {
                    Text("listen_rule_percent_info")
                }
            }
            .settingsAnchor("scrobble.listenPercent")
            Toggle(isOn: $settings.listenCountRule.countsAfterFourMinutes) {
                SettingsInfoLabel("listen_rule_long_track") {
                    Text("listen_rule_long_track_info")
                }
            }
            .settingsAnchor("scrobble.listenLongTrack")
            Toggle(isOn: $settings.countsListeningHistoryByRule) {
                SettingsInfoLabel("listen_rule_local_history") {
                    Text("listen_rule_local_history_info")
                }
            }
            .settingsAnchor("scrobble.listenLocalHistory")
        } header: {
            Text("listen_rule_section")
        }
    }

    // MARK: - Failed queue

    private var queueSection: some View {
        Section {
            HStack {
                Label("scrobble_pending_count", systemImage: "tray.full")
                Spacer()
                Text("\(service.pendingCount)").foregroundStyle(.secondary).monospacedDigit()
            }
            if service.pendingCount > 0 {
                Button("scrobble_retry_now") {
                    service.retryPendingNow()
                }
                .settingsAnchor("scrobble.retryQueue")
                Button("scrobble_clear_queue", role: .destructive) {
                    showClearQueueConfirm = true
                }
                // 挂在触发按钮上，弹框从按钮长出来而不是贴在整页边缘。
                .confirmationDialog("scrobble_clear_queue_confirm", isPresented: $showClearQueueConfirm, titleVisibility: .visible) {
                    Button("clear_all", role: .destructive) {
                        service.clearQueue()
                    }
                    Button("cancel", role: .cancel) {}
                }
                .settingsAnchor("scrobble.clearQueue")
            }

            if !service.recentReports.isEmpty {
                ForEach(Array(service.recentReports.prefix(5))) { report in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.entry.title)
                            .lineLimit(1)
                        Text("\(report.provider.displayName) · \(report.entry.artist) · \(relativeReportTime(report.submittedAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        } header: {
            Text("scrobble_queue_section")
        }
    }

    // MARK: - Helpers

    /// 按生效值显示：存下来的比例超出可选范围时，选单上落在拉回后的那一档。
    private var listenPercentBinding: Binding<Int> {
        Binding(
            snapshot: settings.listenCountRule.effectivePercent,
            set: { settings.listenCountRule.percent = $0 }
        )
    }

    static func percentText(_ percent: Int) -> String {
        percent.formatted(.percent)
    }

    private func providerToggleBinding(_ pid: ScrobbleProviderID) -> Binding<Bool> {
        Binding(
            snapshot: settings.enabledProviders.contains(pid),
            set: { newVal in
                if newVal { settings.enabledProviders.insert(pid) }
                else { settings.enabledProviders.remove(pid) }
            }
        )
    }

    private func loadStoredTokens() {
        switch ListenBrainzCredentialsStore.resolve() {
        case .ready(let credentials):
            listenBrainzDraft = ListenBrainzConnectionDraft(baseURL: credentials.baseURL, token: credentials.token)
        case .notConfigured:
            listenBrainzDraft = ListenBrainzConnectionDraft(
                baseURL: ListenBrainzCredentialsStore.savedBaseURL() ?? ListenBrainzServerAddress.officialURL
            )
        case .unavailable:
            listenBrainzDraft = ListenBrainzConnectionDraft()
        }
        refreshListenBrainzStatus()

        lastFmAPIKey = LastFmCredentialsStore.loadAPIKey()
        lastFmAPISecret = LastFmCredentialsStore.loadAPISecret()
        lastFmConnected = LastFmCredentialsStore.isConnected()
        lastFmPendingToken = lastFmConnected ? nil : LastFmCredentialsStore.loadPendingAuthToken()
        // 用户已经粘过自己的 key, 默认展开高级让他们看见; 否则收起
        showLastFmAdvanced = LastFmCredentialsStore.usingCustomKeys
        refreshCredentialRejections()
    }

    /// 上报时服务端拒绝过当前保存的凭据: ListenBrainz 显示无效, Last.fm 提示重新登录。
    private func refreshCredentialRejections() {
        if listenBrainzDraft.matchesSavedCredentials, service.hasRejectedCredential(for: .listenBrainz) {
            listenBrainzValid = false
            listenBrainzUnconfirmed = false
        }
        lastFmRejected = lastFmConnected && service.hasRejectedCredential(for: .lastFm)
    }

    private var lastFmConnectionStatus: String {
        if lastFmRejected { return String(localized: "error_scrobble_invalid_credentials") }
        return lastFmUsername.isEmpty
            ? String(localized: "scrobble_lastfm_connected")
            : String(format: String(localized: "scrobble_lastfm_connected_as_format"), lastFmUsername)
    }

    private func relativeReportTime(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return String(localized: "Just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func refreshListenBrainzStatus() {
        listenBrainzValid = listenBrainzDraft.matchesSavedCredentials ? !service.hasRejectedCredential(for: .listenBrainz) : nil
        listenBrainzUnconfirmed = false
    }

    @discardableResult
    private func saveListenBrainzCredentials() -> Bool {
        guard let baseURL = listenBrainzDraft.baseURL, listenBrainzDraft.canSave else { return false }
        let token = listenBrainzDraft.trimmedToken
        if case .ready(let saved) = ListenBrainzCredentialsStore.resolve(),
           saved.baseURL == baseURL, saved.token == token {
            if !listenBrainzDraft.matchesSavedCredentials {
                listenBrainzDraft = ListenBrainzConnectionDraft(baseURL: baseURL, token: token)
            }
            return true
        }
        guard ListenBrainzCredentialsStore.save(baseURL: baseURL, token: token) else {
            credentialSaveError = String(localized: "credential_save_failed_message")
            return false
        }
        listenBrainzDraft = ListenBrainzConnectionDraft(baseURL: baseURL, token: token)
        refreshListenBrainzStatus()
        if !token.isEmpty { service.retryPendingNow() }
        return true
    }

    private func cancelPendingLastFmAuthorization() {
        lastFmPendingToken = nil
        lastFmError = nil
        Self.clearPendingLastFmAuthToken()
    }

    static func clearPendingLastFmAuthToken() {
        LastFmCredentialsStore.savePendingAuthToken(nil)
    }

    private func saveLastFmAPIKey(_ value: String) {
        if !LastFmCredentialsStore.saveAPIKey(value) { credentialSaveError = String(localized: "credential_save_failed_message") }
    }

    private func saveLastFmAPISecret(_ value: String) {
        if !LastFmCredentialsStore.saveAPISecret(value) { credentialSaveError = String(localized: "credential_save_failed_message") }
    }

    private func validateListenBrainz() async {
        guard let baseURL = listenBrainzDraft.baseURL, !isValidatingLB else { return }
        let token = listenBrainzDraft.trimmedToken
        guard !token.isEmpty, saveListenBrainzCredentials() else { return }
        isValidatingLB = true
        defer { isValidatingLB = false }
        let provider = ListenBrainzProvider(userToken: token, baseURL: baseURL)
        let result = await provider.validateCredentials()
        if let result {
            service.noteCredentialValidation(for: .listenBrainz, isValid: result, fingerprint: provider.credentialFingerprint)
        }
        guard listenBrainzDraft.baseURL == baseURL, listenBrainzDraft.trimmedToken == token else { return }
        listenBrainzValid = result
        listenBrainzUnconfirmed = result == nil
    }
}

#if os(iOS)
private struct LastFmAuthSession: Identifiable {
    let token: String
    let url: URL
    var id: String { token }
}

private struct LastFmAuthSafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .done
        return controller
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#endif
