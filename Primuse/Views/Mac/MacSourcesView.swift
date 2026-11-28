#if os(macOS)
import SwiftUI
import PrimuseKit

/// macOS-native sources management aligned with design SRC-23..28: an eyebrow
/// + "Connected" title, a status-breakdown summary line, an attention banner
/// for sources that need re-auth, and adaptive waterfall columns. Each card
/// carries a status dot, a mono host line, a stats / scan-progress body, and a
/// row of text pills (rescan / browse / settings) plus an enable switch.
struct MacSourcesView: View {
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourceStore
    @Environment(MusicLibrary.self) private var library
    @Environment(ScanService.self) private var scanService
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(MetadataBackfillService.self) private var backfill
    @Environment(ThemeService.self) private var theme
    @Environment(AppleMusicService.self) private var appleMusic
    @Environment(AppleMusicLibraryService.self) private var appleMusicLibrary
    @Environment(\.scenePhase) private var scenePhase

    @State private var showAddSource = false
    @State private var editingSource: MusicSource?
    @State private var connectingSource: MusicSource?
    /// 连接失败页点了「修改地址」之后要编辑的那个源。等连接 sheet 完全关掉
    /// (onDismiss) 再呈现编辑表单, 两个 sheet 不重叠。
    @State private var pendingAddressEditSource: MusicSource?
    @State private var diagnosingSource: MusicSource?
    @State private var inspectingMetadataSource: MusicSource?
    @State private var inspectingLocalRemovalsSource: MusicSource?
    @State private var inspectingHiddenPlaylistsSource: MusicSource?
    @State private var directorySelectionSession: SourceDirectorySelectionSession?
    @State private var sourceToDelete: MusicSource?
    @State private var cloudDirectoryNameRefreshID = UUID()
    @State private var detailSource: MusicSource?

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    private let statusBlue = Color(red: 0.24, green: 0.48, blue: 0.72)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            actionBar
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $showAddSource) {
            SourceTypeSelectionView(
                submitIntent: .continueToConnection,
                onAdd: { source in
                    if MediaServerSourceCreationPolicy.requiresPreflight(
                        for: source.type,
                        isEditing: false
                    ) {
                        try sourceStore.addDurably(source)
                    } else {
                        sourceStore.add(source)
                    }
                    // Local 已通过 basePath 限定扫描范围，不需要再次选择目录；
                    // 保存后立即扫描，和 iOS 的新增来源流程保持一致。
                    if MediaServerSourceCreationPolicy.requiresPreflight(
                        for: source.type,
                        isEditing: false
                    ) {
                        runScan(source)
                    } else if source.type == .local {
                        runScan(source)
                    }
                },
                onConnectionStart: { source in
                    beginDirectorySelectionSession(for: currentSource(for: source))
                },
                onConnectionFinish: { _ in
                    finishDirectorySelectionSession()
                },
                onConnectionCancel: { source in
                    cancelDirectorySelectionSession()
                    Task { await sourceManager.removeConnector(for: source.id) }
                }
            ) { source, stagedDirectories, onConfirm in
                connectionSheet(
                    for: currentSource(for: source),
                    stagedDirectories: stagedDirectories,
                    onConfirm: onConfirm
                )
            }
        }
        .sheet(item: $editingSource) { source in
            // 不要再套外层 .frame —— AddSourceView 自己已经定了 560/620/660 的尺寸,
            // 外面再压一个更小的 520×460 会把内容挤变形 (编辑态错位的根因)。新增
            // 走 SourceTypeSelectionView 也是不套 frame, 这样两条路径表现一致。
            editSheet(for: source)
        }
        .sheet(item: $connectingSource, onDismiss: finishConnectionSheet) { source in
            // 这个 sheet 里既有 (云盘/Synology 的) 授权小步骤, 也有 940 宽的树形
            // 目录浏览器。macOS 的 sheet 会按"首屏内容"定窗宽, 之后切到更宽的浏览
            // 步骤时不会自己变大 → 浏览器被挤到溢出、左右两侧裁切。把固定 ideal
            // 尺寸放在最外层 (不随步骤变), 让窗口一开始就按浏览器的尺寸来。
            connectionSheet(
                for: source,
                onEditAddress: { requestAddressEdit(for: source) }
            )
            .environment(\.directoryRescanAction, directoryRescanAction(for: source))
            .frame(minWidth: 880, idealWidth: 940, minHeight: 600, idealHeight: 680)
            .onAppear { beginDirectorySelectionSession(for: source) }
        }
        .sheet(item: $diagnosingSource) { source in
            SourceDiagnosticsView(source: source)
        }
        .sheet(item: $detailSource) { source in
            NavigationStack {
                SourceDetailPage(source: source, actions: detailActions)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("done") { detailSource = nil }
                        }
                    }
            }
            .frame(minWidth: 720, idealWidth: 820, minHeight: 560, idealHeight: 680)
        }
        .sheet(item: $inspectingHiddenPlaylistsSource) { source in
            SourceHiddenPlaylistsView(source: source)
        }
        .sheet(item: $inspectingMetadataSource) { source in
            NavigationStack {
                SourceMetadataStatusView(source: source).sourceMetadataStatusPage(sourceID: source.id) // 待补列表从目录算,答不了时那一次占用(U12)
            }
            .frame(minWidth: 720, idealWidth: 820, minHeight: 560, idealHeight: 680)
        }
        .sheet(item: $inspectingLocalRemovalsSource) { source in
            NavigationStack {
                SourceLocalRemovalsView(source: source)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("done") { inspectingLocalRemovalsSource = nil }
                        }
                    }
            }
            .frame(minWidth: 560, idealWidth: 640, minHeight: 420, idealHeight: 520)
        }
        .onReceive(NotificationCenter.default.publisher(for: CloudDirectoryNameStore.didChangeNotification)) { _ in
            cloudDirectoryNameRefreshID = UUID()
        }
        .task(id: "metadata-status-\(sources.map(\.id).joined(separator: ","))") {
            await backfill.refreshStatusSnapshotOffMain()
        }
        .confirmationDialog(
            Text("source_remove_confirm_title"),
            isPresented: Binding(
                snapshot: sourceToDelete != nil,
                set: { if !$0 { sourceToDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: sourceToDelete
        ) { source in
            Button(role: .destructive) {
                deleteSource(source)
                sourceToDelete = nil
            } label: {
                Text(verbatim: String(
                    format: String(localized: "source_remove_named_format"),
                    source.name
                ))
            }
            Button("cancel", role: .cancel) { sourceToDelete = nil }
        } message: { source in
            // 移除 Apple Music 还会带走同步进来的歌与镜像歌单, 单独讲清楚。
            Text(source.type == .appleMusic
                 ? "source_remove_apple_music_confirm_message"
                 : "source_remove_confirm_message")
        }
    }

    // MARK: - Action bar

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(Lz("Music Sources"))
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(0.8)
                        .textCase(.uppercase)
                        .foregroundStyle(PMColor.textMuted)
                    Text(Lz("Connected"))
                        .font(.system(size: 32, weight: .bold))
                        .tracking(-0.5)
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if sources.contains(where: { OfflineModeState.supportsOfflineMode(for: $0.type) }) {
                    Button {
                        sourceManager.setGlobalOfflineMode(!sourceManager.isGlobalOfflineMode)
                    } label: {
                        Label("offline_mode_title", systemImage: "wifi.slash")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(sourceManager.isGlobalOfflineMode ? .orange : PMColor.text)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(
                                sourceManager.isGlobalOfflineMode
                                    ? Color.orange.opacity(0.18)
                                    : PMColor.matBtn,
                                in: .rect(cornerRadius: 7)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sources.offlineMode.global")
                }
                // 页面主操作: 和歌单、电台页的「新建 / 添加」同一种品牌色键(`MacControlStyle.prominent`)。
                Button {
                    showAddSource = true
                } label: {
                    Label("add_source", systemImage: "plus")
                        .macControlChrome(.prominent)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sources.add")
            }

            ScanStateScope {
                Text(summaryText)
                    .font(.system(size: 13))
                    .foregroundStyle(PMColor.textMuted)
            }
        }
        .padding(.horizontal, 36)
        .padding(.top, 28)
        .padding(.bottom, 20)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if sources.isEmpty {
            ContentUnavailableView(
                "no_sources",
                systemImage: "externaldrive.badge.plus",
                description: Text("no_sources_desc").font(.callout)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: PMSpace.m14) {
                    ScanStateScope {
                        if !attentionSources.isEmpty {
                            attentionBanner
                        }
                    }

                    MacSourceWaterfallLayout(
                        minimumColumnWidth: 440,
                        spacing: PMSpace.m14
                    ) {
                        ForEach(sources, id: \.id) { source in
                            sourceCard(source)
                                .pmCard(cornerRadius: PMRadius.l)
                                .pmHoverLift()
                                .accessibilityElement(children: .contain)
                        }
                    }
                }
                .padding(.horizontal, PMSpace.xxxl)
                .padding(.vertical, PMSpace.l)
                .padding(.bottom, 80)
            }
            .background(PMColor.bg.ignoresSafeArea())
            .onAppear { appleMusic.refreshAuthorizationStatus() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { appleMusic.refreshAuthorizationStatus() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                appleMusic.refreshAuthorizationStatus()
            }
        }
    }

    // MARK: - Attention banner (SRC-24)

    private var attentionBanner: some View {
        let first = attentionSources.first
        return HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.bad)
                .frame(width: 30, height: 30)
                .background(PMColor.bad.opacity(0.16), in: .rect(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: String(localized: "sources_attention_banner_title"), attentionSources.count))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                // 写第一个源真实的失败原因：连不上、限流也会进这里，一律说「登录失败」是误导。
                Text(verbatim: first.flatMap(attentionMessage(for:)) ?? "")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if let first {
                Button(attentionActionTitle(for: first)) { performAttentionAction(for: first) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(PMColor.matBtn, in: .rect(cornerRadius: 6))
            }
        }
        .padding(12)
        .pmCard(cornerRadius: PMRadius.l)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(PMColor.bad)
                .frame(width: 3)
                .padding(.vertical, 8)
        }
    }

    private func attentionMessage(for source: MusicSource) -> String? {
        if source.type == .appleMusic {
            if appleMusic.authState != .authorized {
                return appleMusic.authState == .denied || appleMusic.authState == .restricted
                    ? String(localized: "apple_music_notice_denied")
                    : String(localized: "apple_music_library_not_authorized")
            }
            if case .failed(let message) = appleMusicLibrary.state { return message }
            return nil
        }
        return scanService.scanStates[source.id]?.failureMessage
    }

    private func performAttentionAction(for source: MusicSource) {
        if source.type == .appleMusic {
            if appleMusic.authState == .notDetermined {
                connectAppleMusic()
            } else if appleMusic.authState != .authorized {
                openAppleMusicPrivacySettings()
            } else {
                appleMusicLibrary.sync()
            }
            return
        }
        connectingSource = source
    }

    /// 需要重新登录的 Audio Station 没有目录可选,按钮说它真正做的事。
    private func attentionActionTitle(for source: MusicSource) -> LocalizedStringKey {
        if source.type == .appleMusic {
            if appleMusic.authState == .notDetermined { return "settings_apple_music_connect" }
            if appleMusic.authState != .authorized { return "open_system_settings" }
            return appleMusicSyncTitle
        }
        return source.type == .synologyAudioStation ? "audio_station_sign_in" : "connect_select_dirs"
    }

    private func openAppleMusicPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 授权成功后接着同步一次, 和音乐源详情页的「连接 Apple Music」一样; 不同步的话这个源还是空的。
    private func connectAppleMusic() {
        Task {
            await appleMusic.requestAuthorization()
            if appleMusic.authState == .authorized { appleMusicLibrary.sync() }
        }
    }

    // MARK: - Card

    private func sourceCard(_ source: MusicSource) -> some View {
        // CloudDirectoryNameStore 不是可观察对象, 目录名变化只能靠这个令牌把 body 拉回来重算。
        // 卡片是本视图的私有方法, 令牌在这里读到即可; 拼进 .id 会让任意一个源改名都销毁
        // 重建全部卡片, 卡片上的任何过渡也就无从谈起。
        _ = cloudDirectoryNameRefreshID
        // 卡片主体刻意不读 `scanStates`: 扫描期间进度一秒发布好几次, 读一下就
        // 意味着整张卡片连同长按菜单一起重建, 跟滚动抢主线程。跟着进度动的那
        // 几块各自向下订阅。
        let dirs = source.scannedDirectories

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: source.type.iconName)
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(source.isEnabled ? source.type.brandTint.gradient : Color.gray.gradient,
                                in: .rect(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        MacSourceICloudSyncMark(source: source)
                    }
                    Text(hostLine(source))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if source.type.isAwaitingPublicAPI {
                        Label(source.type.subtitle, systemImage: "clock.badge.exclamationmark")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Spacer(minLength: 8)
                SourceScanStateReader(sourceID: source.id) { _ in
                    statusBadge(runtimeState(source))
                }
                if OfflineModeState.supportsOfflineMode(for: source.type) {
                    let isGlobal = sourceManager.isGlobalOfflineMode
                    let isOffline = sourceManager.isSourceManuallyOffline(source)
                    Button {
                        if !isGlobal {
                            sourceManager.setSourceManuallyOffline(!isOffline, sourceID: source.id)
                        }
                    } label: {
                        Label(
                            LocalizedStringKey(isOffline ? "offline_mode_short" : "offline_mode_enable_source"),
                            systemImage: "wifi.slash"
                        )
                        .labelStyle(.iconOnly)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isOffline ? .orange : PMColor.textMuted)
                        .frame(width: 26, height: 24)
                        .background(
                            isOffline ? Color.orange.opacity(0.18) : PMColor.matBtn,
                            in: .rect(cornerRadius: 6)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isGlobal)
                    .help(Text(LocalizedStringKey(isOffline ? "offline_mode_disable_source" : "offline_mode_enable_source")))
                }
                if SourceFileBrowserPolicy.browsesFiles(source.type) {
                    pill("source_card_mac_files", systemImage: "folder") { detailSource = source }
                } else if source.type.isServerLibrary {
                    pill("source_card_open_manage", systemImage: "server.rack") { detailSource = source }
                } else if source.type == .appleMusic {
                    pill("source_card_open_library", systemImage: "music.note.list") { detailSource = source }
                }
            }

            if source.connectionConfiguration != nil,
               source.connectionCandidates.isEmpty == false {
                SourceConnectionRouteStrip(
                    source: source,
                    activeKind: sourceManager.activeConnectionRoutes[source.id],
                    lastSuccessfulKind: sourceManager.lastSuccessfulConnectionRoutes[source.id]
                )
            }

            if sourceManager.isSourceManuallyOffline(source) {
                SourceOfflineModeNotice(source: source)
            } else if sourceManager.unreachablePlaybackSourceIDs.contains(source.id) {
                SourceUnreachableNotice(source: source)
            }

            if source.type == .googleDrive,
               GoogleDrivePickerPolicy.showsLegacyAccessReminder(
                   storedMode: source.googleDriveAccessMode,
                   configuredRoots: dirs
               ) {
                GoogleDriveAccessChangeNotice()
            }

            SourceScanStateReader(sourceID: source.id) { scanning in
                cardBody(
                    source,
                    scanning: scanning,
                    displayedSongCount: displayedSongCount(source, scanning: scanning)
                )
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            if !source.type.isServerLibrary {
                macLocalRemovalsButton(source)
                hiddenPlaylistsButton(source)
                if AppServices.shared.serverCatalogAutoRefresh.supportsAutomaticRefresh(source) {
                    fileAutoRefreshControl(for: source)
                }
            }

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            SourceScanStateReader(sourceID: source.id) { scanning in
                actionsRow(source, scanning: scanning, dirs: dirs)
            }
        }
        .padding(14)
        .id(source.id)
        .opacity(source.isEnabled ? 1.0 : 0.6)
        .contextMenu {
            if OfflineModeState.supportsOfflineMode(for: source.type) {
                let isGlobal = sourceManager.isGlobalOfflineMode
                let isOffline = sourceManager.isSourceManuallyOffline(source)
                Button {
                    if isGlobal {
                        sourceManager.setGlobalOfflineMode(false)
                    } else {
                        sourceManager.setSourceManuallyOffline(!isOffline, sourceID: source.id)
                    }
                } label: {
                    Label(
                        LocalizedStringKey(
                            isGlobal
                                ? "offline_mode_turn_off_global"
                                : (isOffline ? "offline_mode_disable_source" : "offline_mode_enable_source")
                        ),
                        systemImage: isOffline ? "wifi" : "wifi.slash"
                    )
                }
            }
            Button {
                toggleSourceEnabled(source)
            } label: {
                Label(source.isEnabled ? "source_disable_on_this_device" : "source_enable_on_this_device",
                      systemImage: source.isEnabled ? "eye.slash" : "eye")
            }
            if source.type != .appleMusic {
                Button { editingSource = source } label: {
                    Label("edit", systemImage: "pencil")
                }
            }
            // 卡片上的「浏览」换成了文件页,选目录挪到这里和文件页的「更多」里。
            if source.type.continuesToDirectorySelectionAfterCreation {
                Button { connectingSource = source } label: {
                    Label(
                        source.type.usesExternalFilePicker ? "gdrive_choose_files" : "manage_dirs",
                        systemImage: source.type.usesExternalFilePicker ? "doc.badge.plus" : "folder.badge.gear"
                    )
                }
            }
            if source.type == .synologyAudioStation {
                Button { connectingSource = source } label: {
                    Label("audio_station_sign_in", systemImage: "person.badge.key")
                }
            }
            if source.type != .appleMusic {
                Button { diagnosingSource = source } label: {
                    Label("source_diagnostics", systemImage: "stethoscope")
                }
            }
            if source.type != .appleMusic, source.type.scansEntireLibrary || !dirs.isEmpty {
                Button { runDeepScan(source) } label: {
                    Label("source_full_scan", systemImage: "arrow.triangle.2.circlepath.circle")
                }
                .disabled(
                    !source.isEnabled
                        || sourceManager.isSourceManuallyOffline(source)
                        || scanService.scanningSourceIDs.contains(source.id)
                )
            }
            Divider()
            Button(role: .destructive) {
                // 与卡片操作行的删除 pill 统一走二次确认对话框,
                // 右键误点不会直接触发软删除。
                sourceToDelete = source
            } label: {
                Label("delete", systemImage: "trash")
            }
        }
    }

    private func fileAutoRefreshControl(for source: MusicSource) -> some View {
        let refresh = AppServices.shared.serverCatalogAutoRefresh
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 12) {
                Text("server_auto_refresh")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Spacer(minLength: 10)
                Toggle("server_auto_refresh", isOn: refresh.enabledBinding(for: source.id))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel(Text("server_auto_refresh"))
                    .accessibilityHint(Text("source_auto_refresh_description"))
            }
            if refresh.isEnabled(for: source.id) {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
                HStack(spacing: 12) {
                    Text("source_auto_refresh_interval")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Spacer(minLength: 10)
                    Picker("source_auto_refresh_interval", selection: refresh.intervalBinding(for: source.id)) {
                        ForEach(SourceAutomaticRefreshInterval.allCases, id: \.self) { interval in
                            Text(Duration.seconds(interval.timeInterval), format: .units(allowed: [.hours], width: .wide))
                                .tag(interval)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
        .padding(10)
        .background(PMColor.bgDeep.opacity(0.5), in: .rect(cornerRadius: 9))
    }

    // MARK: - Card body

    private func displayedSongCount(_ source: MusicSource, scanning: ScanService.ScanState?) -> Int {
        if let scanning, scanning.isScanning || scanning.canResume {
            return scanning.scannedCount
        }
        return source.songCount
    }

    @ViewBuilder
    private func cardBody(_ source: MusicSource, scanning: ScanService.ScanState?, displayedSongCount: Int) -> some View {
        if let failureMessage = scanning?.failureMessage, !failureMessage.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Label("notify_scan_failed_title", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PMColor.bad)
                    Spacer(minLength: 8)
                    Button {
                        diagnosingSource = source
                    } label: {
                        Label("source_diagnostics_short", systemImage: "stethoscope")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.uiAccentColor)
                }
                Text(failureMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PMColor.bad.opacity(0.05), in: .rect(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(PMColor.bad.opacity(0.16), lineWidth: 0.8)
            }
            .pmAppearFade(.contentAppear)
        } else if let reconciliationMessage = scanning?.reconciliationMessage,
                  !reconciliationMessage.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(reconciliationMessage)
                        .font(.system(size: 10.5))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "checkmark.shield.fill")
                }
                if scanning?.pickedFilesRemovalCount != nil {
                    PickedFilesRemovalActions(sourceID: source.id)
                        .controlSize(.small)
                }
            }
            .foregroundStyle(.orange)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.06), in: .rect(cornerRadius: 9))
            .pmAppearFade(.contentAppear)
        } else if let scan = scanning, scan.isScanning {
            // 和 iOS 一样只在扫描时显示进度；没扫完的由「继续扫描」按钮和自动续扫接着做。
            scanBox(scan)
                .pmAppearFade(.contentAppear)
        } else if source.type == .appleMusic {
            // Apple Music 没有连接器扫描, 卡片正文直接显示订阅资料库的同步状态。
            appleMusicSyncStatus(songCount: displayedSongCount)
                .pmAppearFade(.contentAppear)
        } else {
            SourceMetadataStatusCard(sourceID: source.id, openDetails: {
                inspectingMetadataSource = source
            }) {
                HStack(spacing: 6) {
                    if displayedSongCount > 0 {
                        Text("source_card_song_count \(displayedSongCount)")
                            .foregroundStyle(PMColor.text)
                            .monospacedDigit()
                        Text(verbatim: "·")
                    }
                    Text(syncedText(source))
                    Spacer()
                }
                .font(.system(size: 12))
                .foregroundStyle(PMColor.textMuted)
                .pmAppearFade(.contentAppear)
            }
        }
    }

    @ViewBuilder
    private func hiddenPlaylistsButton(_ source: MusicSource) -> some View {
        let hidden = library.hiddenMirrorPlaylists(forSourceID: source.id)
        if !hidden.isEmpty {
            Button {
                inspectingHiddenPlaylistsSource = source
            } label: {
                HStack(spacing: 10) {
                    Label("hidden_source_playlists", systemImage: "eye.slash")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Text(hidden.count.formatted()).monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }
                .font(.system(size: 13))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sources.hiddenPlaylists")
        }
    }

    /// 按账本内容出现, 不按源类型: WebDAV 类型上支持删除, 具体挂载却可能
    /// 没权限, 按类型判断会漏掉最典型的那一种。
    @ViewBuilder
    private func macLocalRemovalsButton(_ source: MusicSource) -> some View {
        let count = library.locallyRemovedCount(forSourceID: source.id)
        if count > 0 {
            Button {
                inspectingLocalRemovalsSource = source
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 11))
                    Text(verbatim: String(
                        format: String(localized: "local_removals_source_row_format"),
                        count
                    ))
                    .font(.system(size: 11, weight: .semibold))
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(PMColor.textMuted)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("local_removals_title"))
        }
    }

    private func scanBox(_ scan: ScanService.ScanState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !scan.currentFile.isEmpty {
                Text(scan.currentFile)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if scan.totalCount > 0 {
                ProgressView(value: min(scan.progress, 1.0)).tint(theme.uiAccentColor)
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("scanning")
                Spacer()
                if scan.totalCount > 0 {
                    Text(verbatim: "\(scan.scannedCount)/\(scan.totalCount)").monospacedDigit()
                } else {
                    Text(String(format: String(localized: "new_songs_added"), scan.addedCount))
                        .monospacedDigit()
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(PMColor.textMuted)
        }
        .padding(10)
        .background(PMColor.bgDeep.opacity(0.5), in: .rect(cornerRadius: 9))
    }

    // MARK: - Status badge

    private func statusBadge(_ state: SourceRuntimeState) -> some View {
        HStack(spacing: 5) {
            Circle().fill(stateColor(state)).frame(width: 7, height: 7)
            Text(stateLabel(state))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(stateColor(state))
        }
        .fixedSize()
    }

    // MARK: - Actions row

    @ViewBuilder
    private func actionsRow(_ source: MusicSource, scanning: ScanService.ScanState?, dirs: [String]) -> some View {
        HStack(spacing: 6) {
            // Apple Music 没有连接器, 也就没有目录 / 扫描 / 体检 —— 它的"扫描"
            // 就是同步一次订阅资料库。
            if source.type == .appleMusic {
                if source.isEnabled && appleMusic.authState != .authorized {
                    if appleMusic.authState == .notDetermined {
                        pill("settings_apple_music_connect", systemImage: "person.badge.key", tint: theme.uiAccentColor) {
                            connectAppleMusic()
                        }
                    } else {
                        pill("open_system_settings", systemImage: "gear", tint: theme.uiAccentColor) {
                            openAppleMusicPrivacySettings()
                        }
                    }
                }
                pill(
                    appleMusicSyncTitle,
                    systemImage: "arrow.triangle.2.circlepath",
                    tint: PMColor.ok
                ) {
                    appleMusicLibrary.sync()
                }
                .disabled(isAppleMusicSyncing || !source.isEnabled || appleMusic.authState != .authorized)
            } else if source.type.scansEntireLibrary {
                scanPill(source, scanning: scanning)
                if source.type == .synologyAudioStation {
                    // 设备令牌失效后后台登录会卡在两步验证上,从这里再输一次验证码。
                    pill("audio_station_sign_in", systemImage: "person.badge.key") { connectingSource = source }
                }
                pill("settings_title", systemImage: "slider.horizontal.3") { editingSource = source }
            } else if dirs.isEmpty {
                pill(
                    source.type.usesExternalFilePicker ? "gdrive_choose_files" : "connect_select_dirs",
                    systemImage: source.type.usesExternalFilePicker ? "doc.badge.plus" : "link",
                    tint: theme.uiAccentColor
                ) { connectingSource = source }
                pill("settings_title", systemImage: "slider.horizontal.3") { editingSource = source }
            } else {
                scanPill(source, scanning: scanning)
                if source.type.usesExternalFilePicker {
                    pill("gdrive_choose_files", systemImage: "doc.badge.plus") { connectingSource = source }
                }
                pill("settings_title", systemImage: "slider.horizontal.3") { editingSource = source }
            }

            // 移除音乐源 —— 之前只藏在右键菜单里, 用户找不到; 这里给个显式入口。
            pill("delete", systemImage: "trash", tint: PMColor.bad) { sourceToDelete = source }

            Spacer(minLength: 4)

            macSwitch(sourceName: source.name, isOn: source.isEnabled) { setEnabled(source, $0) }
        }
    }

    @ViewBuilder
    private func scanPill(_ source: MusicSource, scanning: ScanService.ScanState?) -> some View {
        if scanning?.isScanning == true {
            pill("pause", systemImage: "pause.fill") {
                scanService.cancelScan(for: source.id, automaticallyResumes: false)
            }
        } else {
            let resuming = scanning?.canResume == true
            pill(resuming ? "resume_scan" : "source_incremental_scan",
                 systemImage: resuming ? "arrow.clockwise" : "arrow.triangle.2.circlepath",
                 tint: PMColor.ok) {
                runScan(source)
            }
            .disabled(!source.isEnabled || sourceManager.isSourceManuallyOffline(source))
        }
    }

    private func pill(
        _ title: LocalizedStringKey,
        systemImage: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        MacPillButton(title: title, systemImage: systemImage, tint: tint, action: action)
    }

    private func macSwitch(
        sourceName: String,
        isOn: Bool,
        set: @escaping @MainActor @Sendable (Bool) -> Void
    ) -> some View {
        // 名称不跟着状态变: 开还是关由开关自己的值读出来。
        let label = "\(sourceName) · \(String(localized: "source_enable_on_this_device"))"
        return Button {
            withAnimation(.spring(response: 0.18, dampingFraction: 0.9)) { set(!isOn) }
        } label: {
            Capsule()
                .fill(isOn ? PMColor.ok : PMColor.dividerStrong)
                .frame(width: 32, height: 18)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(.white)
                        .frame(width: 14, height: 14)
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                        .padding(2)
                }
        }
        .buttonStyle(.plain)
        .help(Text(isOn ? "source_disable_on_this_device" : "source_enable_on_this_device"))
        .accessibilityRepresentation {
            // 辅助功能会在后台读开关的值: 读这次渲染的快照, 修改回主线程(见 `Binding(snapshot:set:)`)。
            Toggle(isOn: Binding(snapshot: isOn, set: set)) {
                Text(verbatim: label)
            }
        }
    }

    // MARK: - Runtime state

    private enum SourceRuntimeState { case online, offline, scanning, attention, unauthorized, disabled }

    private func runtimeState(_ source: MusicSource) -> SourceRuntimeState {
        if !source.isEnabled { return .disabled }
        if source.type == .appleMusic {
            if appleMusic.authState != .authorized { return .unauthorized }
            if case .syncing = appleMusicLibrary.state { return .scanning }
            if case .failed = appleMusicLibrary.state {
                return appleMusicSyncNeedsSubscription ? .online : .attention
            }
            return .online
        }
        if scanService.scanStates[source.id]?.isScanning == true { return .scanning }
        if isAttention(source) { return .attention }
        if sourceManager.isSourceOfflineOrUnreachable(source.id) { return .offline }
        return .online
    }

    /// A source "needs attention" when its last scan attempt this session failed
    /// before making progress — a preflight / credential error leaves a
    /// non-resumable state with a message but zero scanned files.
    private func isAttention(_ source: MusicSource) -> Bool {
        guard source.isEnabled else { return false }
        if source.type == .appleMusic {
            if appleMusic.authState != .authorized { return true }
            if case .failed = appleMusicLibrary.state { return !appleMusicSyncNeedsSubscription }
            return false
        }
        guard let s = scanService.scanStates[source.id] else { return false }
        return !s.isScanning && s.failureMessage?.isEmpty == false
    }

    private func stateColor(_ state: SourceRuntimeState) -> Color {
        switch state {
        case .online: PMColor.ok
        case .offline: .orange
        case .scanning: statusBlue
        case .attention: PMColor.bad
        case .unauthorized: .orange
        case .disabled: PMColor.textFaint
        }
    }

    private func stateLabel(_ state: SourceRuntimeState) -> LocalizedStringKey {
        switch state {
        case .online: "source_state_online"
        case .offline: "source_state_offline"
        case .scanning: "scanning"
        case .attention: "source_state_attention"
        case .unauthorized: "source_state_unauthorized"
        case .disabled: "source_disabled_on_this_device"
        }
    }

    private var attentionSources: [MusicSource] {
        sources.filter {
            let state = runtimeState($0)
            return state == .attention || state == .unauthorized
        }
    }

    private var summaryText: String {
        let total = sources.count
        let online = sources.filter { runtimeState($0) == .online }.count
        let offline = sources.filter { runtimeState($0) == .offline }.count
        let scanning = sources.filter { runtimeState($0) == .scanning }.count
        let unauthorized = sources.filter { runtimeState($0) == .unauthorized }.count
        let attention = sources.filter { runtimeState($0) == .attention }.count
        let disabled = sources.filter { !$0.isEnabled }.count

        var parts = [String(format: String(localized: "sources_count_format"), total)]
        if online > 0 { parts.append("\(online) \(String(localized: "source_state_online"))") }
        if offline > 0 { parts.append("\(offline) \(String(localized: "source_state_offline"))") }
        if scanning > 0 { parts.append("\(scanning) \(String(localized: "scanning"))") }
        if unauthorized > 0 { parts.append("\(unauthorized) \(String(localized: "source_state_unauthorized"))") }
        if attention > 0 { parts.append("\(attention) \(String(localized: "source_state_attention"))") }
        if disabled > 0 { parts.append("\(disabled) \(String(localized: "disabled"))") }
        return parts.joined(separator: " · ")
    }

    private func hostLine(_ source: MusicSource) -> String {
        let route = source.connectionConfiguration.flatMap { config in
            SourceCardPresentationPolicy.displayedRoute(
                candidates: source.connectionCandidates,
                active: sourceManager.activeConnectionRoutes[source.id],
                lastSuccessful: sourceManager.lastSuccessfulConnectionRoutes[source.id],
                selected: config.effectiveSelectedRoute
            )
        }
        if let address = SourceCardPresentationPolicy.compactAddress(for: source, displayedRoute: route) {
            return "\(source.type.displayName) · \(address)"
        }
        if let summary = source.connectionSummary {
            return "\(source.type.displayName) · \(summary)"
        }
        return source.type.displayName
    }

    // MARK: - Apple Music

    private var isAppleMusicSyncing: Bool {
        if case .syncing = appleMusicLibrary.state { return true }
        return false
    }

    private var appleMusicSyncTitle: LocalizedStringKey {
        if case .done = appleMusicLibrary.state { return "apple_music_library_resync" }
        return "apple_music_library_sync"
    }

    /// 没订阅(或地区不支持)时同步只留下本机能放的歌, 状态里记的就是那句订阅说明。
    /// 这不是再点一次同步能解决的, 不算「需要处理」; 卡片正文照常显示这句说明。
    private var appleMusicSyncNeedsSubscription: Bool {
        guard case .failed(let message) = appleMusicLibrary.state else { return false }
        return message == appleMusic.libraryAccessMessage
    }

    @ViewBuilder
    private func appleMusicSyncStatus(songCount: Int) -> some View {
        HStack(spacing: 6) {
            if songCount > 0 {
                Text("source_card_song_count \(songCount)")
                    .foregroundStyle(PMColor.text)
                    .monospacedDigit()
                Text(verbatim: "·")
            }
            if appleMusic.authState != .authorized {
                Text(appleMusic.authState == .denied || appleMusic.authState == .restricted
                    ? "apple_music_notice_denied"
                    : "apple_music_library_not_authorized")
                    .foregroundStyle(.orange)
            } else {
                switch appleMusicLibrary.state {
                case .idle:
                    Text("apple_music_library_idle")
                case .syncing:
                    ProgressView().controlSize(.small)
                    Text("apple_music_library_syncing")
                case .done(_, let at):
                    Text(verbatim: String(
                        format: String(localized: "source_synced_ago_format"),
                        Self.relativeFormatter.localizedString(for: at, relativeTo: Date())
                    ))
                case .failed(let message):
                    Text(verbatim: message)
                        .foregroundStyle(appleMusicSyncNeedsSubscription ? Color.orange : PMColor.bad)
                }
            }
            Spacer()
        }
        .font(.system(size: 12))
        .foregroundStyle(PMColor.textMuted)
    }

    private func syncedText(_ source: MusicSource) -> String {
        guard let date = source.lastScannedAt else {
            return String(localized: "source_never_synced")
        }
        let relative = Self.relativeFormatter.localizedString(for: date, relativeTo: Date())
        return String(format: String(localized: "source_synced_ago_format"), relative)
    }

    // MARK: - Connection sheet (delegates to existing browsers)

    @ViewBuilder
    private func connectionSheet(
        for source: MusicSource,
        stagedDirectories: Binding<[String]>? = nil,
        onConfirm: ((Bool) -> Void)? = nil,
        onEditAddress: (() -> Void)? = nil
    ) -> some View {
        MacSourceCredentialAccess(source: source) {
            directoryConnectionSheet(for: source, stagedDirectories: stagedDirectories, onConfirm: onConfirm, onEditAddress: onEditAddress)
        }
    }

    @ViewBuilder
    private func directoryConnectionSheet(
        for source: MusicSource, stagedDirectories: Binding<[String]>?,
        onConfirm: ((Bool) -> Void)?, onEditAddress: (() -> Void)?
    ) -> some View {
        let persistedDirectories = Binding(
            get: { currentSource(for: source).scannedDirectories },
            set: { newDirs in
                updateSource(source.id) {
                    $0.extraConfig = MusicSource.encodeScannedDirectories(newDirs, into: $0.extraConfig, type: $0.type)
                }
            }
        )
        let selectedDirectories = stagedDirectories ?? persistedDirectories

        switch source.type {
        case .synology, .synologyAudioStation:
            ConnectionFlowView(
                source: source,
                selectedDirectories: selectedDirectories,
                onDeviceTrustSaved: { remember, did in
                    guard let current = sourceStore.source(id: source.id),
                          current.rememberDevice != remember
                            || (!remember && current.deviceId != nil)
                            || (remember && did != nil && current.deviceId != did) else { return }
                    sourceStore.update(source.id) {
                        $0.rememberDevice = remember
                        if remember {
                            if let did { $0.deviceId = did }
                        } else {
                            $0.deviceId = nil
                        }
                    }
                    Task { await sourceManager.refreshConnector(for: source.id) }
                },
                onSessionReady: { api in scanService.synologyAPIs[source.id] = api },
                onPasswordWillChange: {
                    do {
                        try sourceManager.credentialsWillChange(for: source.id)
                        return true
                    } catch {
                        plog("⚠️ Synology credential revision could not be persisted source=\(source.id.prefix(8))… error=\(error.localizedDescription)")
                        return false
                    }
                },
                onPasswordSaveUncertain: {
                    sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
                },
                onPasswordSaved: {
                    do {
                        try sourceManager.credentialsDidChange(for: source.id)
                        await sourceManager.refreshConnector(for: source.id, force: true)
                        return true
                    } catch {
                        sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
                        plog("⚠️ Synology credential transition could not commit source=\(source.id.prefix(8))… error=\(error.localizedDescription)")
                        return false
                    }
                },
                onEditAddress: onEditAddress,
                onAudioStationReady: {
                    // 先让连接器按刚存下的设备令牌重建,再扫描整库。
                    Task { @MainActor in
                        await sourceManager.refreshConnector(for: source.id)
                        runScan(currentSource(for: source))
                    }
                }
            )
        case .smb:
            SMBBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onConfirm: onConfirm,
                onEditAddress: onEditAddress
            )
        case .webdav, .infiniCloud:
            WebDAVBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onConfirm: onConfirm,
                onEditAddress: onEditAddress
            )
        case .ftp:
            FTPBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .sftp:
            SFTPBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .nfs:
            NFSBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        // UPnP 的源是发现出来的设备, 没有一条可以改的地址, 所以不给
        // 「修改地址」的出口。
        case .upnp: UPnPBrowserView(source: source, selectedDirectories: selectedDirectories)
        case .qnap, .ugreen, .fnos, .s3:
            // S3 stores region + dir list together in extraConfig; the S3-aware
            // binding above keeps the region intact while the connector browser
            // drives directory selection. Other connector-backed NAS sources
            // use the same browser as the iOS sources screen.
            ConnectorDirectoryBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime, .pan115, .pan123,
             .guangya, .pcloud:
            CloudDriveConnectionView(
                source: source,
                selectedDirectories: selectedDirectories,
                onFilesPicked: source.type.usesExternalFilePicker ? {
                    // 选完文件按改了扫描目录的路子扫:停掉正在跑的、丢掉旧断点、完整扫一遍。
                    cancelDirectorySelectionSession()
                    Task {
                        await scanService.scanAfterPickedFilesChange(
                            sourceID: source.id,
                            sourceManager: sourceManager,
                            library: library,
                            sourceStore: sourceStore,
                            scraperService: scraperService
                        )
                    }
                } : nil
            )
        default:
            ContentUnavailableView(
                "connection_failed",
                systemImage: "externaldrive.badge.exclamationmark",
                description: Text("save_then_connect_hint")
            )
        }
    }

    // MARK: - Helpers (reused logic)

    /// Apple Music 现在是用户自己添加的音乐源, 跟其它源一起列出来 ——
    /// 之前它是 AppServices 兜底补出来的虚拟源, 只能隐藏以免用户误点连接按钮。
    private var sources: [MusicSource] {
        sourceStore.sources
    }

    /// 「已包含」目录行上的「立即扫描此目录」(见 `DirectoryRescanAction`)。
    private func directoryRescanAction(for source: MusicSource) -> DirectoryRescanAction? {
        DirectoryRescanAction.forSavedSource(
            source,
            directoriesWhenOpened: {
                directorySelectionSession?.sourceID == source.id
                    ? directorySelectionSession?.previousDirectories
                    : nil
            },
            scanService: scanService,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func beginDirectorySelectionSession(for source: MusicSource) {
        guard directorySelectionSession?.sourceID != source.id else { return }
        directorySelectionSession = SourceDirectorySelectionSession(
            sourceID: source.id,
            previousDirectories: currentSource(for: source).scannedDirectories
        )
    }

    private func finishDirectorySelectionSession() {
        guard let session = directorySelectionSession else { return }
        directorySelectionSession = nil
        scanService.scanAfterDirectorySelectionChange(
            sourceID: session.sourceID,
            previousDirectories: session.previousDirectories,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func cancelDirectorySelectionSession() {
        directorySelectionSession = nil
    }

    /// 连接失败页的「修改地址」: 先记下目标再关掉连接 sheet, 编辑表单在
    /// finishConnectionSheet 里等它关完再呈现 —— 同一个视图上两个 sheet
    /// 不能前一个还没关完就开后一个。
    private func requestAddressEdit(for source: MusicSource) {
        pendingAddressEditSource = currentSource(for: source)
        connectingSource = nil
    }

    private func finishConnectionSheet() {
        finishDirectorySelectionSession()
        guard let pending = pendingAddressEditSource else { return }
        pendingAddressEditSource = nil
        editingSource = currentSource(for: pending)
    }

    private func setEnabled(_ source: MusicSource, _ enabled: Bool) {
        if !enabled {
            pauseBackgroundWork(for: source.id)
        }
        // Disable only removes the source from active views/scans. Deleting
        // source library rows and caches belongs to deleteSource(_:).
        // 改源会同步发出源变更通知,曲库的可见内容由 AppServices 在后台重算,
        // 回填等落地之后再由它通知;这里再同步重建一遍会让后台那次作废、在主线程卡几百毫秒。
        // 启用 / 停用只作用于这台设备,不经 iCloud 带到别的设备上。
        sourceStore.setEnabledOnThisDevice(source.id, enabled)
    }

    private func toggleSourceEnabled(_ source: MusicSource) {
        let current = currentSource(for: source)
        setEnabled(current, !current.isEnabled)
    }

    /// 软删除:把源移入「最近删除」,同时立即从资料库移除该源歌曲。
    /// 凭据、云盘 token、书签仍保留到彻底删除,便于从回收站还原后重新扫描。
    private func deleteSource(_ source: MusicSource) {
        stopBackgroundWork(for: source.id)
        scanService.removeSynologyAPI(for: source.id)
        sourceStore.remove(id: source.id)
    }

    private func stopBackgroundWork(for sourceID: String) {
        scanService.cancelScan(for: sourceID)
        scanService.removeCheckpoint(for: sourceID)
    }

    /// 停用源时暂停它名下的后台工作: 扫描, 以及 SourceManager 里的整源
    /// 离线批量 / 单曲离线下载 / 后台缓存 / MV 下载。
    private func pauseBackgroundWork(for sourceID: String) {
        scanService.cancelScan(for: sourceID)
        sourceManager.sourceAvailabilityDidChange(sourceID: sourceID, isEnabled: false)
    }

    /// 文件页借用的几件事:扫描、连接与选目录、编辑。表单由这里搭、文件页的弹框自己弹。
    private var detailActions: SourceDetailActions {
        SourceDetailActions(
            scan: { source, mode in
                if mode == .deep { runDeepScan(currentSource(for: source)) } else { runScan(currentSource(for: source)) }
            },
            connectionSheet: { source, onEditAddress in
                let current = currentSource(for: source)
                return AnyView(
                    connectionSheet(for: current, onEditAddress: onEditAddress)
                        .environment(\.directoryRescanAction, directoryRescanAction(for: current))
                        .frame(minWidth: 880, idealWidth: 940, minHeight: 600, idealHeight: 680)
                        .onAppear { beginDirectorySelectionSession(for: current) }
                )
            },
            connectionSheetDidClose: { finishDirectorySelectionSession() },
            editSheet: { source in
                AnyView(editSheet(for: currentSource(for: source)))
            }
        )
    }

    private func editSheet(for source: MusicSource) -> some View {
        MacSourceCredentialAccess(source: source) {
            AddSourceView(sourceType: source.type, editingSource: source) { updated in
                updateSource(updated.id) { $0 = updated }
                scanService.removeSynologyAPI(for: updated.id)
                Task { await sourceManager.refreshConnector(for: updated.id) }
            }
        }
    }

    private func runScan(_ source: MusicSource) {
        scanService.scanSource(
            source,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func runDeepScan(_ source: MusicSource) {
        scanService.scanSource(
            source,
            mode: .deep,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func currentSource(for source: MusicSource) -> MusicSource {
        sourceStore.source(id: source.id) ?? source
    }

    private func updateSource(_ sourceID: String, mutate: (inout MusicSource) -> Void) {
        sourceStore.update(sourceID, mutate: mutate)
    }

}

/// Delay connector construction until the user's selected account has been checked.
private struct MacSourceCredentialAccess<Content: View>: View {
    let source: MusicSource
    @ViewBuilder var content: () -> Content
    @Environment(SourceManager.self) private var manager
    @State private var readyID: String?

    var body: some View {
        Group {
            if readyID == source.id { content() }
            else { ProgressView() }
        }
        .task(id: source.id) {
            guard readyID != source.id, !Task.isCancelled else { return }
            let recovered = await MacCredentialKeychain.prepareUserConnection(source)
            guard !Task.isCancelled else { return }
            if recovered { await manager.refreshConnector(for: source.id, force: true) }
            readyID = source.id
        }
    }
}

private struct MacSourceWaterfallLayout: Layout {
    let minimumColumnWidth: CGFloat
    let spacing: CGFloat

    /// 上一次按哪个宽度排的。一次布局里外面的栈会按同一宽度问好几次尺寸、再摆一次,
    /// 每次都把每张卡量一遍的话,进音乐源页那一帧光量卡片就要几十毫秒。卡片内容一变
    /// (扫描进度、开关)SwiftUI 会先调 `updateCache`,这里随之清空重排。
    struct Cache {
        var width: CGFloat?
        var frames: [CGRect] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let proposedWidth = proposal.width ?? minimumColumnWidth
        let width = proposedWidth.isFinite ? max(proposedWidth, 1) : minimumColumnWidth
        let frames = cardFrames(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let frames = cardFrames(width: bounds.width, subviews: subviews, cache: &cache)
        for (index, subview) in subviews.enumerated() {
            let frame = frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    private func cardFrames(width: CGFloat, subviews: Subviews, cache: inout Cache) -> [CGRect] {
        if cache.width == width, cache.frames.count == subviews.count { return cache.frames }
        let frames = cardFrames(width: width, subviews: subviews)
        cache = Cache(width: width, frames: frames)
        return frames
    }

    private func cardFrames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let columns = max(1, Int((width + spacing) / (minimumColumnWidth + spacing)))
        let columnWidth = max(1, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        var nextY = [CGFloat](repeating: 0, count: columns)

        return subviews.enumerated().map { index, subview in
            // 保持列归属，扫描状态改变高度时只推动同列卡片，避免操作按钮跨列跳动。
            let column = index % columns
            let height = subview.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height
            let frame = CGRect(x: CGFloat(column) * (columnWidth + spacing),
                               y: nextY[column], width: columnWidth, height: height)
            nextY[column] = frame.maxY + spacing
            return frame
        }
    }
}

// MARK: - Pill button

/// Small hover-aware text pill matching the design's `pm-mat-btn`. A standalone
/// view so each pill owns its own hover state.
private struct MacPillButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var tint: Color?
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(tint ?? PMColor.textMuted)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background((tint ?? PMColor.text).opacity(isEnabled && hover ? 0.16 : 0.10), in: .rect(cornerRadius: 7))
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// 卡片标题旁:这台设备关了这个源的 iCloud 同步。
private struct MacSourceICloudSyncMark: View {
    let source: MusicSource

    var body: some View {
        if MusicSourceCloudSyncPolicy.isEligible(source),
           !AppServices.shared.sourcesStore.syncsViaICloud(source.id) {
            Image(systemName: "icloud.slash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(PMColor.textFaint)
                .help(Text("source_not_syncing_via_icloud"))
                .accessibilityLabel(Text("source_not_syncing_via_icloud"))
        }
    }
}
#endif
