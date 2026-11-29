#if os(tvOS)
import SwiftUI
import PrimuseKit

/// tvOS 音乐源 — 列出经 iCloud 同步过来的音乐源,并标出能否在 TV 播放;
/// 可在长按菜单里直接为某个源输入登录凭据、或测试连接。
struct TVSourcesView: View {
    private enum PrimaryAction: Hashable {
        case addSource
        case recycleBin
        case receive
        case metadata
    }

    @Environment(TVStore.self) private var store
    @State private var pendingDelete: TVSource?
    @State private var credentialEditor: TVSource?
    @State private var hiddenPlaylistSource: TVSource?
    /// 「从本机移除」的恢复页:只在这个源确实有记录时才能从长按菜单打开。
    @State private var localRemovalsSource: TVSource?
    /// 长按菜单里点了「服务端删掉的歌」:弹框说明两种做法再选。
    @State private var catalogRemovalModeSource: TVSource?
    @State private var testingSourceIDs: Set<String> = []
    @State private var testResult: TVTestResult?
    @State private var queuedTestResults: [TVTestResult] = []
    @State private var typePicker = false           // 新增源:先选类型
    @State private var sourceForm: TVSourceForm?    // 新增 / 编辑源表单
    @State private var pendingSourceForm: TVSourceForm?
    @State private var pendingScanAfterSave: MusicSource?
    @State private var rereadSource: MusicSource?
    @State private var recycleBin = false           // 回收站
    @State private var showTransfer = false
    @State private var showsMetadata = false
    @State private var otpSource: TVSource?         // 两步验证(OTP)输入
    @State private var scanSource: MusicSource?     // 选目录 + 扫描流程
    @State private var incrementalScanSource: MusicSource?
    @State private var showsGoogleDriveAccessChange = false
    #if DEBUG
    /// 截图钩子 `TV_SCREEN=cloudCompanionAuth`:不建源,直接看手机代为登录页。
    @State private var debugCompanionAuthSource: MusicSource?
    #endif
    @FocusState private var focusedPrimaryAction: PrimaryAction?

    var focusRequest = 0
    var onModalActivityChanged: (Bool) -> Void = { _ in }

    private var activePresentationCount: Int {
        [
            pendingDelete != nil,
            credentialEditor != nil,
            hiddenPlaylistSource != nil,
            localRemovalsSource != nil,
            testResult != nil,
            typePicker,
            sourceForm != nil,
            pendingSourceForm != nil,
            pendingScanAfterSave != nil,
            recycleBin,
            showTransfer,
            showsMetadata,
            otpSource != nil,
            scanSource != nil,
            incrementalScanSource != nil,
            rereadSource != nil,
            showsGoogleDriveAccessChange,
        ].filter { $0 }.count
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            HStack(alignment: .top, spacing: 60) {
                ScrollView(.vertical, showsIndicators: false) {
                    // 一次重绘只映射一遍源列表(每个源要判定凭据、取歌曲数)。
                    let sources = store.sources
                    // 本机移除的个数也一次取齐,不在每一行里各扫一遍排除表。
                    let localRemovalCounts = store.songsRemovedFromThisDeviceCounts()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(PMString("ext.tv.sources.eyebrow"))
                            .tvFont(.caption, weight: .medium).foregroundStyle(TVColor.textMuted)
                        Text(PMString("ext.tv.sources.title", sources.count))
                            .tvFont(.pageTitle).foregroundStyle(TVColor.text)
                            .padding(.bottom, 22)
                        if sources.contains(where: { item in
                            guard let src = store.source(id: item.id), src.type == .googleDrive else { return false }
                            return GoogleDrivePickerPolicy.showsLegacyAccessReminder(
                                storedMode: src.googleDriveAccessMode,
                                configuredRoots: src.scannedDirectories
                            )
                        }) {
                            TVGoogleDriveAccessChangeCard { showsGoogleDriveAccessChange = true }
                                .padding(.bottom, 12)
                        }
                        if sources.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Image(systemName: "server.rack").font(.system(size: 54))
                                    .foregroundStyle(TVColor.textGhost)
                                Text(PMString("ext.tv.sources.emptyTitle")).tvFont(.rowTitle, weight: .bold).foregroundStyle(TVColor.text)
                                Text(PMString("ext.tv.sources.emptyBody"))
                                    .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                                    .frame(maxWidth: 560, alignment: .leading).lineSpacing(4)
                            }
                            .padding(.top, 24)
                        } else {
                            VStack(spacing: 12) {
                                ForEach(sources) { s in
                                    TVSourceRow(source: s,
                                                testing: testingSourceIDs.contains(s.id),
                                                canEdit: store.source(id: s.id).map(
                                                    TVSourceEditPolicy.canEdit
                                                ) ?? false,
                                                canIncrementalScan: store.source(id: s.id).map {
                                                    // 已选文件源在电视上只有固定的「扫描 /」;整盘旧源照旧按文件夹增量扫描。
                                                    !TVSourceScanner.serverCatalogTypes.contains($0.type)
                                                        && !$0.usesGoogleDrivePickedFiles
                                                } ?? false,
                                                hiddenPlaylistCount: store.library.hiddenMirrorPlaylists(forSourceID: s.id).count,
                                                localRemovalCount: localRemovalCounts[s.id] ?? 0,
                                                catalogRemovalMode: store.supportsCatalogRemovalModeChoice(sourceID: s.id)
                                                    ? store.catalogRemovalMode(for: s.id) : nil,
                                                catalogDeletionHold: store.catalogDeletionHolds[s.id],
                                                onSelect: {
                                                    if s.status == .disabled {
                                                        store.setSourceEnabled(s.id, true)
                                                    } else if s.status == .scanning || s.needsInitialScan,
                                                       let source = store.source(id: s.id) {
                                                        scanSource = source
                                                    } else {
                                                        store.setSourceEnabled(s.id, false)
                                                    }
                                                },
                                                onToggle: {
                                                    if s.status == .scanning {
                                                        store.cancelScan(sourceID: s.id)
                                                    }
                                                    store.setSourceEnabled(
                                                        s.id,
                                                        s.status == .disabled
                                                    )
                                                },
                                                onDelete: { pendingDelete = s },
                                                onEnterCredential: { credentialEditor = s },
                                                onTestConnection: { runTest(s) },
                                                onEdit: {
                                                    if let src = store.source(id: s.id) {
                                                        sourceForm = TVSourceForm(editing: src, type: src.type)
                                                    }
                                                },
                                                onScan: { if let src = store.source(id: s.id) { scanSource = src } },
                                                onIncrementalScan: {
                                                    if let src = store.source(id: s.id) { incrementalScanSource = src }
                                                },
                                                onRereadTags: {
                                                    if let src = store.source(id: s.id) { rereadSource = src }
                                                },
                                                onShowHiddenPlaylists: { hiddenPlaylistSource = s },
                                                onShowLocalRemovals: { localRemovalsSource = s },
                                                onChooseCatalogRemovalMode: { catalogRemovalModeSource = s })
                                    if let source = store.source(id: s.id), source.type == .tingReader {
                                        let sync = store.tingReaderProgressSync
                                        Toggle(PMString("ting_reader_progress_auto_sync"), isOn: Binding(
                                            get: { sync.isEnabled(for: source.id) },
                                            set: { enabled in
                                                sync.setEnabled(enabled, for: source.id)
                                                if enabled { Task { await sync.refresh(sourceID: source.id) } }
                                            }
                                        ))
                                        .disabled(!source.isEnabled)
                                        Button(PMString("ting_reader_progress_sync_now")) {
                                            Task { await sync.refresh(sourceID: source.id, manual: true) }
                                        }
                                        .disabled(!source.isEnabled || sync.refreshingSourceIDs.contains(source.id))
                                        if sync.failedSourceIDs.contains(source.id) {
                                            Text(PMString("ting_reader_progress_sync_failed"))
                                                .foregroundStyle(TVColor.textMuted)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .focusSection()

                // 右侧操作栏撑满高度,从左列任意一行往右都能到达(焦点区 frame 满高)。
                // 扫码说明按语言可能比一屏高,整栏可以滚动,说明文字不再被截成省略号;
                // 内边距留给按钮聚焦时放大的那一圈。
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(PMString("ext.tv.sources.addSource"))
                            .tvFont(.caption, weight: .medium).foregroundStyle(TVColor.textMuted)
                        TVSourcesInfoCard()
                        // 直接对全部可扫描的源重读,不再先让用户挑源;单个源重读在该源的长按菜单里。
                        // 重读进度每首都在变,放进独立子视图,不让它带着整页(连同源列表)重绘。
                        TVSourcesRereadAllButton(action: toggleRereadAllTags)
                        .focused($focusedPrimaryAction, equals: .metadata)
                        .accessibilityIdentifier("tv.sources.metadata")
                        Button { showTransfer = true } label: {
                            Label(TVTransferText.string("receive"), systemImage: "arrow.down.circle")
                                .tvFont(.meta, weight: .semibold)
                                .foregroundStyle(focusedPrimaryAction == .receive ? TVColor.onBrand : TVColor.text)
                                .padding(.horizontal, 24).padding(.vertical, 16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(focusedPrimaryAction == .receive ? TVColor.brand : TVColor.surface,
                                            in: RoundedRectangle(cornerRadius: 16))
                                .tvFocusRing(focusedPrimaryAction == .receive, radius: 16, accent: TVColor.brand, scale: 1.02, lift: 0)
                        }
                        .buttonStyle(TVBareButtonStyle()).focused($focusedPrimaryAction, equals: .receive)
                        .focusEffectDisabled().accessibilityIdentifier("tv.sources.receive")
                        Button { typePicker = true } label: {
                            Label(PMString("ext.tv.sources.addOnTV"), systemImage: "plus.circle.fill")
                                .tvFont(.meta, weight: .semibold)
                                .foregroundStyle(focusedPrimaryAction == .addSource ? TVColor.onBrand : TVColor.text)
                                .padding(.horizontal, 24).padding(.vertical, 16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(focusedPrimaryAction == .addSource ? TVColor.brand : TVColor.surface,
                                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .tvFocusRing(
                                    focusedPrimaryAction == .addSource,
                                    radius: 16,
                                    accent: TVColor.brand,
                                    scale: 1.02,
                                    lift: 0
                                )
                        }
                        .buttonStyle(TVBareButtonStyle())
                        .focused($focusedPrimaryAction, equals: .addSource)
                        .focusEffectDisabled()
                        .accessibilityLabel(PMString("ext.tv.sources.addOnTV"))
                        .accessibilityHint(PMString("ext.tv.sources.chooseTypeBody"))
                        .accessibilityIdentifier("tv.sources.addOnTV")

                        Button { recycleBin = true } label: {
                            Label(PMString("ext.tv.sources.recycleBin"), systemImage: "trash.circle")
                                .tvFont(.meta, weight: .semibold).foregroundStyle(TVColor.text)
                                .padding(.horizontal, 24).padding(.vertical, 16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(focusedPrimaryAction == .recycleBin ? TVColor.surfaceStrong : TVColor.surfaceSubtle,
                                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .tvFocusRing(
                                    focusedPrimaryAction == .recycleBin,
                                    radius: 16,
                                    scale: 1.02,
                                    lift: 0
                                )
                        }
                        .buttonStyle(TVBareButtonStyle())
                        .focused($focusedPrimaryAction, equals: .recycleBin)
                        .focusEffectDisabled()
                        .accessibilityIdentifier("tv.sources.recycleBin")
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    .padding(.bottom, TVScrollEdgeFade.bottom)
                }
                .tvScrollEdgeFade(top: 6)
                .frame(width: 620)
                .frame(maxHeight: .infinity, alignment: .top)
                .focusSection()
            }
            .tvPage()
        }
        .onChange(of: focusRequest) { _, request in
            guard request > 0 else { return }
            focusedPrimaryAction = .addSource
        }
        .onChange(of: activePresentationCount) { _, count in
            onModalActivityChanged(count > 0)
        }
        .alert(PMString("ext.tv.sources.removeTitle"), isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { source in
            Button(PMString("ext.tv.sources.remove"), role: .destructive) {
                store.deleteSource(source.id)
                pendingDelete = nil
                restorePrimaryFocus()
            }
            Button(PMString("ext.tv.sources.cancel"), role: .cancel) {
                pendingDelete = nil
                restorePrimaryFocus()
            }
        } message: { source in
            Text(PMString("ext.tv.sources.removeBody", source.name))
        }
        .alert(String(localized: "catalog_prune_mode_title"), isPresented: Binding(
            get: { catalogRemovalModeSource != nil },
            set: { if !$0 { catalogRemovalModeSource = nil } }
        ), presenting: catalogRemovalModeSource) { source in
            Button(String(localized: "catalog_prune_mode_confirm")) {
                store.setCatalogRemovalMode(.confirmFirst, for: source.id)
            }
            Button(String(localized: "catalog_prune_mode_immediate")) {
                store.setCatalogRemovalMode(.immediate, for: source.id)
            }
            Button(PMString("ext.tv.sources.cancel"), role: .cancel) {}
        } message: { _ in
            Text(String(localized: "catalog_prune_mode_description"))
        }
        .alert(PMString("ext.tv.sources.testConnection"), isPresented: Binding(
            get: { testResult != nil },
            set: { if !$0 { advanceTestResultQueue() } }
        ), presenting: testResult) { _ in
            Button(PMString("ext.tv.sources.ok"), role: .cancel) {}
        } message: { r in
            Text(PMString("ext.tv.test.resultBody", r.sourceName, r.message))
        }
        .tvFullScreenCover(isPresented: $showTransfer, onDismiss: restorePrimaryFocus) {
            TVTransferReceiveView().environment(store)
        }
        .tvFullScreenCover(isPresented: $showsMetadata, onDismiss: restorePrimaryFocus) {
            TVMetadataMaintenanceView().environment(store)
        }
        // 不用 .sheet:tvOS 的 sheet 自带一层系统卡片底,和弹框自己的面板叠成双层背景。
        .tvFullScreenCover(item: $credentialEditor, onDismiss: restorePrimaryFocus) { src in
            TVCredentialEditorView(source: src).environment(store)
        }
        .tvFullScreenCover(item: $hiddenPlaylistSource, onDismiss: restorePrimaryFocus) { source in
            TVHiddenSourcePlaylistsView(source: source).environment(store)
        }
        .tvFullScreenCover(item: $localRemovalsSource, onDismiss: restorePrimaryFocus) { source in
            TVLocalRemovalsView(source: source).environment(store)
        }
        .tvFullScreenCover(isPresented: $typePicker, onDismiss: finishTypePickerDismissal) {
            TVSourceTypePicker { type, prefill in
                pendingSourceForm = TVSourceForm(
                    editing: nil,
                    type: type,
                    prefillHost: prefill?.host,
                    prefillPort: prefill?.port,
                    prefillName: prefill?.name,
                    prefillUseSsl: prefill?.useSsl
                )
                typePicker = false
            }
            .environment(store)
        }
        .tvFullScreenCover(item: $sourceForm, onDismiss: finishSourceFormDismissal) { form in
            TVSourceFormView(editing: form.editing, type: form.type,
                             prefillHost: form.prefillHost, prefillPort: form.prefillPort,
                             prefillName: form.prefillName,
                             prefillUseSsl: form.prefillUseSsl) { savedSource, isNew in
                if TVSourceSaveContinuationPolicy.destination(
                    isNewSource: isNew,
                    type: savedSource.type
                ) == .scan {
                    pendingScanAfterSave = savedSource
                }
            }
            .environment(store)
        }
        .tvFullScreenCover(isPresented: $recycleBin, onDismiss: restorePrimaryFocus) {
            TVRecycleBinView().environment(store)
        }
        .tvFullScreenCover(item: $otpSource, onDismiss: restorePrimaryFocus) { src in
            TVOTPEntryView(source: src, onVerified: { runTest(src) }).environment(store)
        }
        .tvFullScreenCover(item: $rereadSource, onDismiss: restorePrimaryFocus) { src in
            TVScanFlowView(source: src, rereadMetadata: true).environment(store)
        }
        .tvFullScreenCover(item: $scanSource, onDismiss: restorePrimaryFocus) { src in
            TVScanFlowView(source: src).environment(store)
        }
        .tvFullScreenCover(item: $incrementalScanSource, onDismiss: restorePrimaryFocus) { src in
            TVScanFlowView(source: src, mode: .incremental).environment(store)
        }
        .tvFullScreenCover(isPresented: $showsGoogleDriveAccessChange, onDismiss: restorePrimaryFocus) {
            TVGoogleDriveAccessChangeView()
        }
        #if DEBUG
        .tvFullScreenCover(item: $debugCompanionAuthSource) { source in
            TVCloudCompanionAuthView(source: source, onAuthorized: { _ in debugCompanionAuthSource = nil })
        }
        .task {
            await openDebugScreenIfNeeded()
        }
        #endif
    }

    private func runTest(_ s: TVSource) {
        guard testingSourceIDs.insert(s.id).inserted else { return }
        Task {
            let msg = await store.testConnection(forSourceID: s.id)
            testingSourceIDs.remove(s.id)
            if s.supports2FA, msg == PMString("ext.tv.test.needs2FA")
                || msg == PMString("ext.tv.source.error.needs2FA") {
                otpSource = s
                return
            }
            let completed = TVTestResult(sourceName: s.name, message: msg)
            if testResult == nil {
                testResult = completed
            } else {
                queuedTestResults.append(completed)
            }
        }
    }

    private func advanceTestResultQueue() {
        testResult = nil
        guard !queuedTestResults.isEmpty else {
            restorePrimaryFocus()
            return
        }
        let next = queuedTestResults.removeFirst()
        Task { @MainActor in
            await Task.yield()
            testResult = next
        }
    }

    private func finishTypePickerDismissal() {
        guard let nextForm = pendingSourceForm else {
            restorePrimaryFocus()
            return
        }
        pendingSourceForm = nil
        sourceForm = nextForm
    }

    private func finishSourceFormDismissal() {
        guard let source = pendingScanAfterSave else {
            restorePrimaryFocus()
            return
        }
        pendingScanAfterSave = nil
        scanSource = source
    }

    private func toggleRereadAllTags() {
        if store.rereadAllTagsProgress == nil {
            store.rereadAllTags()
        } else {
            store.cancelRereadAllTags()
        }
    }

    private func restorePrimaryFocus() {
        Task { @MainActor in
            await Task.yield()
            focusedPrimaryAction = .addSource
        }
    }

    #if DEBUG
    private func openDebugScreenIfNeeded() async {
        switch TVDebugLaunch.screen {
        case "sourcePicker":
            typePicker = true
        case "sourceForm":
            // TV_SOURCE_TYPE=<类型原始值>（如 plex）换成别的类型的表单，默认 SMB。
            let type = ProcessInfo.processInfo.environment["TV_SOURCE_TYPE"]
                .flatMap(MusicSourceType.init(rawValue:)) ?? .smb
            sourceForm = TVSourceForm(editing: nil, type: type)
        case "recycleBin":
            recycleBin = true
        case "googleDriveAccessChange":
            showsGoogleDriveAccessChange = true
        case "cloudCompanionAuth":
            debugCompanionAuthSource = MusicSource(name: "Google Drive", type: .googleDrive)
        case "credentials", "otp", "scan", "localRemovals":
            // 本机移除的排除表随曲库一起载入,要等它到了才知道哪个源有记录。
            let needsRemovals = TVDebugLaunch.screen == "localRemovals"
            var tries = 0
            while (store.sources.isEmpty
                   || (needsRemovals && store.songsRemovedFromThisDeviceCounts().isEmpty))
                    && tries < 25 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                tries += 1
            }
            let sources = store.sources
            switch TVDebugLaunch.screen {
            case "credentials": credentialEditor = sources.first(where: \.canEnterCredential)
            case "otp": otpSource = sources.first(where: \.supports2FA)
            case "scan":
                if let source = sources.first(where: \.canScan) {
                    scanSource = store.source(id: source.id)
                }
            case "localRemovals":
                let counts = store.songsRemovedFromThisDeviceCounts()
                localRemovalsSource = sources.first { (counts[$0.id] ?? 0) > 0 }
            default: break
            }
        default:
            break
        }
    }
    #endif
}

/// 源页右栏的「全部重读标签」按钮。只有它读重读进度,进度变化时只重绘它自己。
private struct TVSourcesRereadAllButton: View {
    @Environment(TVStore.self) private var store
    let action: () -> Void

    var body: some View {
        TVFocusButton(radius: 16, scale: 1.02, lift: 0, action: action) { focused in
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    PMString(store.rereadAllTagsProgress == nil
                        ? "tv_metadata_reread"
                        : "ext.tv.scan.cancelScan"),
                    systemImage: store.rereadAllTagsProgress == nil
                        ? "arrow.clockwise"
                        : "stop.circle"
                )
                .tvFont(.meta, weight: .semibold).foregroundStyle(TVColor.text)
                if let progress = store.rereadAllTagsProgress {
                    Text(verbatim: "\(progress.sourceName) · \(progress.index)/\(progress.total)")
                        .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(focused ? TVColor.surfaceStrong : TVColor.surface,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

/// Google Drive 源的接入调整提醒。源的行按下是启用 / 停用,说明只能单独占一张能聚焦的卡片。
private struct TVGoogleDriveAccessChangeCard: View {
    let action: () -> Void

    var body: some View {
        let phase = GoogleDriveAccessChangePolicy.phase()
        TVFocusButton(radius: TVRadius.card, scale: 1.0, lift: 0, action: action) { focused in
            HStack(alignment: .top, spacing: 18) {
                Image(systemName: "calendar.badge.exclamationmark")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(TVColor.warn)
                    .frame(width: 46)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: GoogleDriveAccessChangeText.title(phase))
                        .tvFont(.rowTitle).foregroundStyle(TVColor.text)
                    Text(verbatim: GoogleDriveAccessChangeText.summary(phase))
                        .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("gdrive_scope_change_learn_more")
                        .tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.warn)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(focused ? TVColor.surfaceStrong : TVColor.card)
        }
        .accessibilityIdentifier("tv.sources.googleDriveAccessChange")
    }
}

/// 「了解详情」:左栏是变化清单,右栏是原因与大曲库的替代做法。文字可能超出一屏,
/// 滚动区自己能聚焦,遥控器才滚得动。
private struct TVGoogleDriveAccessChangeView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let phase = GoogleDriveAccessChangePolicy.phase()
        ZStack {
            TVAmbientBackdrop(tint: TVColor.warn, tint2: TVColor.brandSecondary, strength: 0.35)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("gdrive_scope_change_sheet_title")
                        .tvFont(size: 36, weight: .bold, relativeTo: .title2)
                        .foregroundStyle(TVColor.text)
                    Text(verbatim: GoogleDriveAccessChangeText.title(phase))
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.warn)
                }
                ScrollView {
                    HStack(alignment: .top, spacing: 56) {
                        section(String(format: String(localized: "gdrive_scope_change_changes_header"),
                                       GoogleDriveAccessChangeText.effectiveDateText)) {
                            item("checklist", "gdrive_scope_change_item_pick")
                            item("arrow.up.doc", "gdrive_scope_change_item_new_uploads")
                            item("photo.on.rectangle", "gdrive_scope_change_item_sidecars")
                            item("square.and.pencil", "gdrive_scope_change_item_writeback")
                            item("arrow.triangle.2.circlepath", "gdrive_scope_change_item_existing")
                            item("appletv", "gdrive_scope_change_item_tv")
                        }
                        VStack(alignment: .leading, spacing: 36) {
                            section(String(localized: "gdrive_scope_change_reason_header")) {
                                Text("gdrive_scope_change_reason_policy")
                                Text("gdrive_scope_change_reason_decision")
                            }
                            section(String(localized: "gdrive_scope_change_alternatives_header")) {
                                item("laptopcomputer", "gdrive_scope_change_alt_mac")
                                item("externaldrive.connected.to.line.below", "gdrive_scope_change_alt_webdav")
                                item("shippingbox", "gdrive_scope_change_alt_move")
                            }
                        }
                    }
                    .padding(8)
                }
                .tvReadOnlyScrollFocus()
                TVFocusButton(action: { dismiss() }) { _ in
                    Text("done").tvFont(.caption, weight: .semibold)
                        .padding(.horizontal, 32).padding(.vertical, 16)
                }
            }
            .padding(44)
            .frame(width: 1640, height: 900)
            .tvPanel(radius: 26)
        }
        .onExitCommand { dismiss() }
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: title)
                .tvFont(.cardTitle)
                .foregroundStyle(TVColor.text)
            VStack(alignment: .leading, spacing: 16, content: content)
                .tvFont(.caption)
                .foregroundStyle(TVColor.textMuted)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func item(_ symbol: String, _ key: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: symbol)
                .foregroundStyle(TVColor.warn)
                .frame(width: 34)
                .accessibilityHidden(true)
            Text(key)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

enum TVSourcePostSaveDestination: Equatable, Sendable {
    case sources
    case scan
}

enum TVSourceSaveContinuationPolicy {
    static func destination(
        isNewSource: Bool,
        type: MusicSourceType
    ) -> TVSourcePostSaveDestination {
        isNewSource && TVStore.canBuildLibraryOnTV(type)
            ? .scan
            : .sources
    }
}

private struct TVTestResult: Identifiable {
    let id = UUID()
    let sourceName: String
    let message: String
}

/// 扫码添加:Apple TV 起一个局域网接收服务并展示二维码(内含 host:port + 一次性密钥),
/// iPhone 相机扫码后把已有曲库 / 源 / 凭据 AES-GCM 加密直传过来(同一 Wi-Fi 即可,绕开 iCloud)。
private struct TVSourcesInfoCard: View {
    @Environment(TVStore.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: "qrcode").font(.system(size: 28)).foregroundStyle(TVColor.brand)
                Text(PMString("ext.tv.sources.scanTitle")).tvFont(.rowTitle, weight: .bold).foregroundStyle(TVColor.text)
            }
            // 二维码旁边只放确认码 / 传输进度,两段说明在下面占满整张卡片的宽度:
            // 挤在二维码旁边的窄列里时,长一点的语言放不下就被截掉了。
            HStack(alignment: .top, spacing: 22) {
                TVQRCode(content: store.pairingQRContent, size: 190)
                VStack(alignment: .leading, spacing: 12) {
                    if let transfer = store.pairingTransfer {
                        TVPairingTransferStatusView(status: transfer, settings: store.pairingSettingsCategories)
                    } else if !store.pairingCode.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(PMString("ext.tv.sources.confirmCode"))
                                .tvFont(.meta, weight: .semibold)
                                .foregroundStyle(TVColor.textGhost)
                            Text(verbatim: store.pairingCode)
                                .tvFont(size: 34, weight: .bold, design: .monospaced, relativeTo: .title2)
                                .foregroundStyle(TVColor.text)
                            Text(PMString("ext.tv.sources.confirmCodeHint"))
                                .tvFont(.meta)
                                .foregroundStyle(TVColor.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Text(PMString("ext.tv.sources.scanBody1"))
                .tvFont(.caption).foregroundStyle(TVColor.textMuted).lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
            Text(PMString("ext.tv.sources.scanBody2"))
                .tvFont(.meta).foregroundStyle(TVColor.textGhost).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28).frame(maxWidth: .infinity, alignment: .leading)
        .background(TVColor.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onAppear { store.startPairingServer() }
        .onDisappear { store.stopPairingServer() }
    }
}

/// 扫码直传在 TV 上的进度:收请求体时有百分比,导入曲库时转圈,完成后显示歌曲数;
/// 曲库太大只传来音乐源时,完成后说明正在扫描音乐源。手机一起发来的设置装好后,下面多一行「已同步设置」。
private struct TVPairingTransferStatusView: View {
    let status: LANReceiveStatus
    var settings: [LANSettingsCategory] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if showsSpinner {
                    ProgressView().tint(TVColor.brand)
                } else {
                    Image(systemName: iconName)
                        .foregroundStyle(iconColor)
                }
                Text(title)
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(TVColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let fraction = barFraction {
                ProgressView(value: fraction).tint(TVColor.brand)
            }
            if !settings.isEmpty {
                Label(
                    PMString("ext.lanSettings.received",
                             settings.map(\.displayName).formatted(.list(type: .and))),
                    systemImage: "gearshape"
                )
                .tvFont(.meta)
                .foregroundStyle(TVColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch (status.phase, status.stage) {
        case (.finished, _):
            if let scanning = status.scanningSourceCount {
                return scanning > 0
                    ? PMString("ext.tv.transfer.finishedScanning", scanning.formatted())
                    : PMString("ext.tv.transfer.finishedNothingToScan")
            }
            return PMString("ext.tv.transfer.finished", (status.songCount ?? 0).formatted())
        case (.failed, _):
            return PMString("ext.tv.transfer.failed")
        case (.saved, .sources):
            return PMString("ext.tv.transfer.sourcesSaved")
        case (_, .sources):
            return PMString("ext.tv.transfer.sources")
        case (.saving, .library):
            return PMString("ext.tv.transfer.libraryImporting")
        case (.saved, .library), (_, .finish):
            return PMString("ext.tv.transfer.librarySaved")
        case (_, .library):
            return PMString("ext.tv.transfer.library")
        case (_, .artwork):
            return PMString("ext.tv.transfer.artwork",
                            (status.batchIndex ?? 1).formatted(), (status.batchCount ?? 1).formatted())
        }
    }

    /// 导入曲库没有自然的百分比,转圈而不是做一个忽快忽慢的进度条。
    private var showsSpinner: Bool {
        status.phase == .saving && status.stage != .artwork
    }

    private var barFraction: Double? {
        switch status.phase {
        case .receiving, .saving, .saved:
            return status.stage == .library && status.phase != .receiving ? nil : status.fraction
        case .finished, .failed:
            return nil
        }
    }

    private var iconName: String {
        switch status.phase {
        case .finished, .saved: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .receiving, .saving: return "arrow.down.circle"
        }
    }

    private var iconColor: Color {
        switch status.phase {
        case .finished, .saved: return .green
        case .failed: return .orange
        case .receiving, .saving: return TVColor.brand
        }
    }
}

private extension LANSettingsCategory {
    var displayName: String {
        switch self {
        case .scraping: return PMString("ext.lanSettings.category.scraping")
        case .lyricsServers: return PMString("ext.lanSettings.category.lyricsServers")
        case .commentServers: return PMString("ext.lanSettings.category.commentServers")
        case .intelligence: return PMString("ext.tv.settings.intelligence")
        case .artistNames: return PMString("artist_name_settings_title")
        case .playerEffect: return PMString("ext.tv.settings.immersive")
        case .playerBackdrop: return String(localized: "player_backdrop_title")
        case .scrobble: return String(localized: "scrobble_title")
        }
    }
}

private struct TVSourceRow: View {
    let source: TVSource
    var testing: Bool = false
    var canEdit = false
    var canIncrementalScan = false
    var hiddenPlaylistCount = 0
    var localRemovalCount = 0                // 这台 Apple TV 上「从本机移除」的歌数
    var catalogRemovalMode: ServerCatalogRemovalMode?   // 「服务端删掉的歌」;nil 表示这个源不给选
    var catalogDeletionHold: TVCatalogDeletionHold?     // 服务端少了一大批、先留着等确认的歌
    var onSelect: () -> Void = {}            // 点击:启用 / 停用切换
    var onToggle: () -> Void = {}            // 长按菜单:启用 / 停用切换
    var onDelete: () -> Void = {}            // 长按菜单:从 Apple TV 移除
    var onEnterCredential: () -> Void = {}   // 长按菜单:输入登录凭据
    var onTestConnection: () -> Void = {}    // 长按菜单:测试连接
    var onEdit: () -> Void = {}              // 长按菜单:编辑连接参数
    var onScan: () -> Void = {}              // 长按菜单:选目录 + 扫描(SMB)
    var onIncrementalScan: () -> Void = {}
    var onRereadTags: () -> Void = {}        // 长按菜单:只重读这一个源的标签
    var onShowHiddenPlaylists: () -> Void = {}
    var onShowLocalRemovals: () -> Void = {}  // 长按菜单:查看并恢复本机移除的歌
    var onChooseCatalogRemovalMode: () -> Void = {}  // 长按菜单:服务端删掉的歌怎么处理

    var body: some View {
        // 不缩放:全宽行缩放会溢出 ScrollView 横向裁切,导致描边左右被裁(只剩上下)。
        TVFocusButton(radius: TVRadius.card, scale: 1.0, lift: 0, action: onSelect) { focused in
            HStack(spacing: 18) {
                // 与手机端一致:用音乐源类型对应的 SF Symbol(非渐变 + 首字母)。
                Image(systemName: source.iconName)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(source.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.name).tvFont(.rowTitle)
                        .foregroundStyle(TVColor.text).lineLimit(1)
                    Text(PMString(
                        "ext.tv.sources.typeSongs",
                        MusicSourceType(rawValue: source.type)?.displayName ?? source.type.uppercased(),
                        TVFmt.count(source.songs)
                    ))
                        .tvFont(.caption, design: .monospaced)
                        .foregroundStyle(TVColor.textFaint)
                    if let availabilityNote = source.availabilityNote {
                        Label(availabilityNote, systemImage: "clock.badge.exclamationmark")
                            .tvFont(.meta, weight: .semibold)
                            .foregroundStyle(TVColor.warn)
                    }
                    if source.needsInitialScan {
                        Label(
                            PMString("ext.tv.sources.continueInitialScan"),
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        .tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.warn)
                    }
                    // 服务端少了的歌为什么还在、还要扫几次;能改成立即移除的写明在长按菜单里。
                    if let hold = catalogDeletionHold {
                        Label(
                            String(
                                format: catalogRemovalMode == nil
                                    ? String(localized: "tv_catalog_prune_held_format")
                                    : String(localized: "tv_catalog_prune_held_immediate_format"),
                                hold.songCount,
                                hold.remainingScans
                            ),
                            systemImage: "clock.arrow.circlepath"
                        )
                        .tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.warn)
                    }
                    // 恢复入口在长按菜单里;行上写出个数,误删的歌才不会悄无声息地一直不见。
                    if localRemovalCount > 0 {
                        Label(
                            String(format: String(localized: "tv_local_removals_row_hint_format"), localRemovalCount),
                            systemImage: "arrow.uturn.backward.circle"
                        )
                        .tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.textMuted)
                    }
                }
                Spacer(minLength: 0)
                if testing {
                    ProgressView().padding(.trailing, 6)
                }
                playabilityBadge
                HStack(spacing: 8) {
                    Image(systemName: statusIcon).font(.system(size: 20))
                    Text(statusLabel).tvFont(.meta, weight: .semibold)
                }
                .foregroundStyle(statusColor)
                // 焦点提示:点击会「启用 / 停用」这个源(不再是直接删除)。
                // 常驻占位、只切换透明度 —— 之前是聚焦才插入这个图标,导致右侧
                // 状态标签和徽标每次聚焦都被挤着左移。
                Image(systemName: source.status == .disabled ? "play.circle.fill" : "pause.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(source.status == .disabled ? TVColor.ok : TVColor.textFaint)
                    .padding(.leading, 10)
                    .opacity(focused ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : TVColor.card)
        }
        .accessibilityHint(
            source.needsInitialScan
                ? PMString("ext.tv.sources.continueInitialScan")
                : PMString("ext.tv.sources.toggleHint")
        )
        // 长按(Siri Remote)弹菜单:启用/停用 + 输入凭证 + 测试连接 + 从 Apple TV 移除。
        .contextMenu {
            Button { onToggle() } label: {
                Label(source.status == .disabled ? PMString("ext.tv.sources.enable") : PMString("ext.tv.sources.disable"),
                      systemImage: source.status == .disabled ? "power" : "pause.circle")
            }
            if canEdit {
                // 「编辑连接」本身就含账号密码,再并排给一个「输入登录凭据」只是同一件事
                // 的两个入口。只有这台电视改不了连接参数的源(云盘 / S3 / 尚无公开 API)
                // 才需要那个轻量入口,用来补一条本机凭据。
                Button { onEdit() } label: {
                    Label(PMString("ext.tv.sources.editConnection"), systemImage: "slider.horizontal.3")
                }
            } else if source.canEnterCredential {
                Button { onEnterCredential() } label: {
                    Label(PMString("ext.tv.sources.enterCredentials"), systemImage: "key")
                }
            }
            if source.canScan {
                if canIncrementalScan {
                    Button { onIncrementalScan() } label: {
                        Label(String(localized: "source_incremental_scan"), systemImage: "folder.badge.plus")
                    }
                }
                Button { onScan() } label: {
                    Label(String(localized: "source_full_scan"), systemImage: "folder.badge.gearshape")
                }
                Button { onRereadTags() } label: {
                    Label(PMString("ext.tv.sources.rereadTags"), systemImage: "arrow.clockwise")
                }
            }
            if let catalogRemovalMode {
                Button(action: onChooseCatalogRemovalMode) {
                    Label(
                        String(
                            format: String(localized: "tv_catalog_prune_mode_menu_format"),
                            catalogRemovalMode == .immediate
                                ? String(localized: "catalog_prune_mode_immediate")
                                : String(localized: "catalog_prune_mode_confirm")
                        ),
                        systemImage: "trash.slash"
                    )
                }
            }
            if hiddenPlaylistCount > 0 {
                Button(action: onShowHiddenPlaylists) {
                    Label("hidden_source_playlists", systemImage: "eye.slash")
                }
            }
            if localRemovalCount > 0 {
                Button(action: onShowLocalRemovals) {
                    Label(
                        String(format: String(localized: "local_removals_source_row_format"), localRemovalCount),
                        systemImage: "arrow.uturn.backward.circle"
                    )
                }
            }
            Button { onTestConnection() } label: {
                Label(PMString("ext.tv.sources.testConnection"), systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(testing)
            Button(role: .destructive) { onDelete() } label: {
                Label(PMString("ext.tv.sources.removeFromTV"), systemImage: "trash")
            }
        }
        .accessibilityValue(Text(statusLabel))
    }

    // MARK: 可播放性徽标

    @ViewBuilder private var playabilityBadge: some View {
        if let info = badgeInfo {
            HStack(spacing: 5) {
                Image(systemName: info.icon).font(.system(size: 20))
                Text(info.label).tvFont(.meta, weight: .semibold)
            }
            .foregroundStyle(info.color)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(info.color.opacity(0.16), in: Capsule())
            .padding(.trailing, 4)
        }
    }

    private var badgeInfo: (label: String, color: Color, icon: String)? {
        switch source.playability {
        case .ok: return nil
        case .missingCredential: return (PMString("ext.tv.sources.tag.noCredentials"), TVColor.warn, "key.slash")
        case .needsRelay: return (PMString("ext.tv.sources.tag.needsRelay"), TVColor.brand, "iphone.radiowaves.left.and.right")
        case .unsupported: return (PMString("ext.tv.sources.tag.notOnTV"), TVColor.textGhost, "xmark.circle")
        }
    }

    private var statusIcon: String {
        if source.needsInitialScan { return "arrow.triangle.2.circlepath" }
        switch source.status {
        case .connected: return "circle.fill"
        case .scanning: return "arrow.triangle.2.circlepath"
        case .authFailed: return "exclamationmark.triangle.fill"
        case .disabled: return "circle"
        }
    }
    private var statusLabel: String {
        if source.needsInitialScan { return PMString("ext.tv.sources.status.pendingScan") }
        switch source.status {
        case .connected: return PMString("ext.tv.sources.status.enabled")
        case .scanning: return PMString("ext.tv.sources.status.scanning")
        case .authFailed: return PMString("ext.tv.sources.status.authFailed")
        case .disabled: return PMString("ext.tv.sources.status.disabled")
        }
    }
    private var statusColor: Color {
        if source.needsInitialScan { return TVColor.warn }
        switch source.status {
        case .connected: return TVColor.ok
        case .scanning: return source.color
        case .authFailed: return TVColor.bad
        case .disabled: return TVColor.textGhost
        }
    }
}

// MARK: - 在 TV 上手动输入登录凭据

private struct TVHiddenSourcePlaylistsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var closeFocused: Bool
    let source: TVSource

    private var playlists: [MirrorPlaylistSuppression] {
        store.library.hiddenMirrorPlaylists(forSourceID: source.id)
    }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: source.color, tint2: TVColor.brandSecondary, strength: 0.4)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                Text("hidden_source_playlists")
                    .tvFont(size: 36, weight: .bold, relativeTo: .title2)
                Text(verbatim: source.name)
                    .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                if playlists.isEmpty {
                    Text("no_playlists")
                        .tvFont(.rowTitle)
                        .foregroundStyle(TVColor.textMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(playlists) { playlist in
                                TVFocusButton(radius: TVRadius.card, scale: 1, lift: 0, action: {
                                    store.library.restoreHiddenMirrorPlaylist(playlist)
                                }) { focused in
                                    HStack(spacing: 24) {
                                        Text(verbatim: playlist.displayName)
                                            .tvFont(.rowTitle)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Label("restore_hidden_playlist", systemImage: "eye")
                                            .tvFont(.caption).fixedSize()
                                    }
                                    .foregroundStyle(focused ? .white : TVColor.text)
                                    .padding(22)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .focusSection()
                }
                TVFocusButton(action: { dismiss() }) { _ in
                    Text("done").tvFont(.caption, weight: .semibold)
                        .padding(.horizontal, 32).padding(.vertical, 16)
                }
                .focused($closeFocused)
            }
            .padding(44)
            .frame(width: 1080, height: 780)
            .tvPanel(radius: 26)
        }
        .onChange(of: playlists.isEmpty, initial: true) { _, isEmpty in
            if isEmpty { closeFocused = true }
        }
        .onExitCommand { dismiss() }
    }
}

// MARK: - 本机移除的歌

/// 这台 Apple TV 上「从本机移除」的歌,按专辑分组。电视上唯一的删除就是长按「从本机移除」,
/// 之后的扫描都不会把它加回来;没有这一页,误删就既看不见也找不回。整条记录还留在排除表里,
/// 恢复是直接放回曲库,不用重新扫描,源连不上也能恢复。按下一行就恢复这一首,与隐藏歌单、
/// 回收站的恢复一样;只有「全部恢复」先确认。
private struct TVLocalRemovalsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: TVSource

    /// 分组只在排除表变化时算一次(上千条也只在这时排序、取艺人名),不在每次重绘里算。
    @State private var items: [TVLocalRemovalItem] = []
    /// 列表里能聚焦的项,按屏幕上从上到下的顺序;恢复掉一项后照它把焦点交给邻居。
    @State private var focusOrder: [String] = []
    @State private var loadedCount = 0
    @State private var hasLoaded = false
    @State private var confirmsRestoreAll = false
    @State private var restoreFailed = false
    @FocusState private var focusedID: String?

    private static let restoreAllFocusID = "restoreAll"
    private static let doneFocusID = "done"

    var body: some View {
        // 只数个数,排除表本身是被观察的:扫描发现同一路径换了新文件时会撤掉记录,据此重算分组。
        let ledgerCount = store.library.locallyRemovedCount(forSourceID: source.id)
        ZStack {
            TVAmbientBackdrop(tint: source.color, tint2: TVColor.brandSecondary, strength: 0.4)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                header
                Rectangle().fill(TVColor.divider).frame(height: 1)
                if items.isEmpty {
                    if hasLoaded {
                        Text("local_removals_empty")
                            .tvFont(.rowTitle)
                            .foregroundStyle(TVColor.textMuted)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Spacer(minLength: 0)
                    }
                } else {
                    list
                }
            }
            .padding(44)
            .frame(width: 1640, height: 900)
            .tvPanel(radius: 26)
        }
        .onChange(of: ledgerCount, initial: true) { _, count in
            guard !hasLoaded || count != loadedCount else { return }
            reload()
        }
        .confirmationDialog(
            "local_removals_restore_all",
            isPresented: $confirmsRestoreAll,
            titleVisibility: .visible
        ) {
            Button("restore") {
                restore(
                    store.library.locallyRemovedEntries(forSourceID: source.id).map(\.song.id),
                    from: nil
                )
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text(verbatim: String(
                format: String(localized: "local_removals_restore_all_message_format"),
                loadedCount
            ))
        }
        .alert("local_removals_restore_failed_title", isPresented: $restoreFailed) {
            Button("done", role: .cancel) {}
        } message: {
            Text(PMString("ext.tv.persistence.failed"))
        }
        .onExitCommand { dismiss() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 32) {
            VStack(alignment: .leading, spacing: 10) {
                Text("local_removals_title")
                    .tvFont(size: 36, weight: .bold, relativeTo: .title2)
                    .foregroundStyle(TVColor.text)
                Text(verbatim: "\(source.name) · \(String(format: String(localized: "local_removals_source_row_format"), loadedCount))")
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(1)
                Text("tv_local_removals_explanation")
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 16) {
                TVPillButton(
                    title: String(localized: "local_removals_restore_all"),
                    systemImage: "arrow.uturn.backward.circle.fill",
                    style: .solid,
                    focusBinding: $focusedID,
                    focusID: Self.restoreAllFocusID
                ) { confirmsRestoreAll = true }
                .disabled(loadedCount == 0)
                TVPillButton(
                    title: String(localized: "done"),
                    systemImage: "xmark",
                    focusBinding: $focusedID,
                    focusID: Self.doneFocusID
                ) { dismiss() }
            }
            .fixedSize()
            .focusSection()
        }
    }

    /// 专辑头和歌曲行拍平成一列交给 LazyVStack,一张几千首的「未知专辑」也只建看得见的行。
    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(items) { item in
                    switch item {
                    case .album(let album):
                        albumHeader(album, focusID: item.id)
                            .padding(.top, album.isFirst ? 0 : 22)
                    case .song(let row):
                        songRow(row, focusID: item.id)
                    }
                }
            }
            // 给焦点描边留出的边距,不让 ScrollView 把它裁掉。
            .padding(8)
        }
        .focusSection()
    }

    private func albumHeader(_ album: TVLocalRemovalAlbumHeader, focusID: String) -> some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: album.title)
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                Text(verbatim: album.subtitle)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 只有一首的专辑不给这颗按钮:和下面那一行是同一件事,少一个焦点停靠点。
            if album.songIDs.count > 1 {
                TVFocusButton(
                    radius: 14, scale: 1.02, lift: 0,
                    action: { restore(album.songIDs, from: focusID) },
                    focusBinding: $focusedID, focusID: focusID
                ) { focused in
                    Label("tv_local_removals_restore_album", systemImage: "arrow.uturn.backward.circle")
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                        .padding(.horizontal, 22).padding(.vertical, 12)
                        .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 6)
    }

    /// 整行是一颗按钮(不缩放,全宽行缩放会被 ScrollView 横向裁掉描边);右侧「恢复」常驻,只按焦点换色。
    private func songRow(_ row: TVLocalRemovalSongRow, focusID: String) -> some View {
        TVFocusButton(
            radius: TVRadius.card, scale: 1, lift: 0,
            action: { restore([row.songID], from: focusID) },
            focusBinding: $focusedID, focusID: focusID
        ) { focused in
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        TVSongOrdinal(number: row.ordinal, largestNumber: loadedCount)
                        Text(verbatim: row.title)
                            .tvFont(.rowTitle)
                            .foregroundStyle(TVColor.text)
                            .lineLimit(1)
                    }
                    Text(verbatim: row.detail)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Label("restore", systemImage: "arrow.uturn.backward")
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(focused ? TVColor.ok : TVColor.textFaint)
                    .fixedSize()
            }
            .padding(.horizontal, 22).padding(.vertical, 14)
            .background(focused ? TVColor.surfaceStrong : TVColor.surfaceSubtle)
        }
    }

    private func reload() {
        let entries = store.library.locallyRemovedEntries(forSourceID: source.id)
        let wasLoaded = hasLoaded
        items = TVLocalRemovalItem.make(entries, library: store.library)
        focusOrder = items.compactMap(\.focusID)
        loadedCount = entries.count
        hasLoaded = true
        if entries.isEmpty {
            // 全部恢复完了就关掉;一打开就是空的(刚被别处恢复)留在空态,按「完成」离开。
            if wasLoaded { dismiss() }
        } else if !wasLoaded, let first = focusOrder.first {
            Task { @MainActor in
                await Task.yield()
                focusedID = first
            }
        }
    }

    /// 恢复后列表原地更新;焦点交给原来那一项之后第一个还在的项(没有就往前找),
    /// 不让系统把它扔回列表顶上。
    private func restore(_ songIDs: [String], from focusID: String?) {
        let previousOrder = focusOrder
        guard store.restoreSongsRemovedFromThisDevice(songIDs) else {
            restoreFailed = true
            return
        }
        reload()
        guard !items.isEmpty, let focusID,
              let index = previousOrder.firstIndex(of: focusID) else { return }
        let remaining = Set(focusOrder)
        let next = previousOrder[index...].first(where: { remaining.contains($0) })
            ?? previousOrder[..<index].last(where: { remaining.contains($0) })
        guard let next else { return }
        Task { @MainActor in
            await Task.yield()
            focusedID = next
        }
    }
}

private struct TVLocalRemovalAlbumHeader {
    let key: String
    let title: String
    let subtitle: String
    // crash-pattern: allow song-id-collection-property 本机移除记录里单张专辑的歌曲 ID
    let songIDs: [String]
    let isFirst: Bool
}
private struct TVLocalRemovalSongRow {
    let songID: String
    let ordinal: Int
    let title: String
    let artist: String
    /// 排除表 v2 的旧记录没有移除时间(记成 0),那种不显示时间。
    let removedAt: Date?

    /// 艺人 · 移除时间。时间在这一行显示时才格式化,几千条不在分组时一起格式化。
    var detail: String {
        guard let removedAt else { return artist }
        let stamp = removedAt.formatted(date: .abbreviated, time: .shortened)
        return "\(artist) · \(String(format: String(localized: "tv_local_removals_removed_at_format"), stamp))"
    }
}

private enum TVLocalRemovalItem: Identifiable {
    case album(TVLocalRemovalAlbumHeader)
    case song(TVLocalRemovalSongRow)

    var id: String {
        switch self {
        case .album(let album): return "album:" + album.key
        case .song(let row): return "song:" + row.songID
        }
    }

    /// 能聚焦的项才进焦点顺序;只有一首的专辑头没有按钮。
    var focusID: String? {
        switch self {
        case .album(let album): return album.songIDs.count > 1 ? id : nil
        case .song: return id
        }
    }

    /// 排除表条目按移除时间从新到旧排好;专辑按其中最近一次移除排,刚误删的那张在最上面。
    /// 专辑内按碟号、曲目号排,与专辑页一致。
    @MainActor
    static func make(_ entries: [SongLocalRemovalEntry], library: MusicLibrary) -> [TVLocalRemovalItem] {
        var albumKeys: [String] = []
        var entriesByAlbum: [String: [SongLocalRemovalEntry]] = [:]
        for entry in entries {
            let key = albumKey(for: entry.song)
            if entriesByAlbum[key] == nil { albumKeys.append(key) }
            entriesByAlbum[key, default: []].append(entry)
        }
        let unknownArtist = String(localized: "unknown_artist")
        let unknownAlbum = PMString("ext.widget.unknownAlbum")
        var items: [TVLocalRemovalItem] = []
        var songOrdinal = 0
        items.reserveCapacity(entries.count + albumKeys.count)
        for key in albumKeys {
            guard let albumEntries = entriesByAlbum[key],
                  let first = albumEntries.first?.song else { continue }
            var removedAtBySongID: [String: Date] = [:]
            for entry in albumEntries where entry.removedAt.timeIntervalSince1970 > 0 {
                removedAtBySongID[entry.song.id] = entry.removedAt
            }
            let songs = AlbumTrackOrder.sorted(albumEntries.map(\.song))
            let rawTitle = first.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawAlbumArtist = first.albumArtistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let albumArtist = rawAlbumArtist.isEmpty
                ? (library.artistDisplayName(for: first) ?? unknownArtist)
                : rawAlbumArtist
            items.append(.album(TVLocalRemovalAlbumHeader(
                key: key,
                title: rawTitle.isEmpty ? unknownAlbum : rawTitle,
                subtitle: "\(albumArtist) · \(PMString("ext.tv.songsCount", songs.count))",
                songIDs: songs.map(\.id),
                isFirst: items.isEmpty
            )))
            for song in songs {
                songOrdinal += 1
                items.append(.song(TVLocalRemovalSongRow(
                    songID: song.id,
                    ordinal: songOrdinal,
                    title: song.title,
                    artist: library.artistDisplayName(for: song) ?? unknownArtist,
                    removedAt: removedAtBySongID[song.id]
                )))
            }
        }
        return items
    }

    /// 同一张专辑的歌放一组:有专辑 ID 按 ID,没有就按专辑名加专辑艺人。
    private static func albumKey(for song: Song) -> String {
        if let albumID = song.albumID, !albumID.isEmpty { return albumID }
        return (song.albumTitle ?? "") + "\u{1F}" + (song.albumArtistName ?? song.artistName ?? "")
    }
}

private struct TVCredentialEditorView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: TVSource

    @State private var username: String = ""
    @State private var password: String = ""
    @State private var saveFailed = false
    @FocusState private var focus: Field?
    private enum Field { case username, password }

    private var isFnMusic: Bool { source.type == MusicSourceType.fnMusic.rawValue }

    private var hasLocal: Bool { TVCredentialStore.hasLocalCredential(sourceID: source.id) }
    private var canSave: Bool { !password.trimmingCharacters(in: .whitespaces).isEmpty }

    /// 手输之前先说清楚密码本可以从手机同步过来 —— 遥控器打字很贵,别让人白打。
    private var syncHint: String? {
        switch store.syncedCredentialAvailability(sourceID: source.id) {
        case .available: nil
        case .bundleMissing: PMString("ext.tv.sources.cred.syncBundleMissing")
        case .entryMissing: PMString("ext.tv.sources.cred.syncEntryMissing")
        }
    }

    /// 弹框样式:氛围底 + 居中卡片。之前是一整屏纯色背景、内容全部贴左上角,
    /// 在 16:9 电视上下方留一大片空白,看起来不像弹框而像半页空白页。
    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: source.color, tint2: TVColor.brandSecondary, strength: 0.4)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            dialogCard
                .padding(.horizontal, 90)
                .padding(.vertical, 60)
        }
        .onAppear {
            username = store.manualCredentialUsername(sourceID: source.id)
            focus = .username
        }
        .onExitCommand { dismiss() }
        .alert(PMString("ext.tv.sources.cred.saveFailedTitle"), isPresented: $saveFailed) {
            Button(PMString("ext.tv.sources.ok"), role: .cancel) {}
        } message: {
            Text(PMString("ext.tv.sources.cred.saveFailedBody"))
        }
    }

    private var dialogCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(TVColor.divider)
                .frame(height: 1)
                .padding(.top, 26).padding(.bottom, 24)
            Text(PMString("ext.tv.sources.cred.intro"))
                .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                .lineSpacing(5)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let hint = syncHint {
                Label(hint, systemImage: "iphone.and.arrow.forward")
                    .tvFont(.caption).foregroundStyle(TVColor.textFaint)
                    .lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
            }
            VStack(alignment: .leading, spacing: 20) {
                credentialField(icon: "person", title: PMString("ext.tv.sources.cred.username"), field: .username) {
                    TextField("", text: $username)
                        .focused($focus, equals: .username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                credentialField(icon: "lock", title: PMString("ext.tv.sources.cred.password"), field: .password) {
                    SecureField("", text: $password)
                        .focused($focus, equals: .password)
                        .textContentType(.password)
                }
            }
            .padding(.top, 28)
            if isFnMusic {
                Text(PMString("fnmusic_account_hint"))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .padding(.top, 14)
            }
            actions.padding(.top, 32)
        }
        .padding(.horizontal, 64).padding(.vertical, 52)
        .frame(maxWidth: 1080, alignment: .leading)
        // 与外观选色、播放选项等覆层用同一块面板样式,弹框观感才一致。
        .tvPanel(radius: 26)
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(systemName: source.iconName)
                .font(.system(size: 26, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 60, height: 60)
                .background(source.color, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(PMString("ext.tv.sources.enterCredentials")).tvFont(size: 40, weight: .bold, relativeTo: .title2).foregroundStyle(TVColor.text)
                Text("\(source.name) · \(MusicSourceType(rawValue: source.type)?.displayName ?? source.type.uppercased())")
                    .tvFont(.caption, design: .monospaced).foregroundStyle(TVColor.textFaint)
            }
            Spacer(minLength: 0)
        }
    }

    private var actions: some View {
        HStack(spacing: 16) {
            TVFocusButton(radius: 14, accent: TVColor.brand, scale: 1.02, lift: 0, action: save) { focused in
                Text(PMString("ext.tv.sources.cred.saveEnable"))
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(canSave ? TVColor.onBrand : TVColor.textGhost)
                    .padding(.horizontal, 30).padding(.vertical, 16)
                    .frame(minWidth: 220)
                    .background(canSave ? TVColor.brand.opacity(focused ? 1 : 0.85) : TVColor.surface,
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .disabled(!canSave)

            if hasLocal {
                TVFocusButton(radius: 14, scale: 1.02, lift: 0, action: clearLocal) { focused in
                    Text(PMString("ext.tv.sources.cred.clearLocal"))
                        .tvFont(.caption, weight: .semibold).foregroundStyle(TVColor.bad)
                        .padding(.horizontal, 26).padding(.vertical, 16)
                        .background(focused ? TVColor.surfaceStrong : TVColor.surfaceSubtle,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }

            Spacer(minLength: 0)

            TVFocusButton(radius: 14, scale: 1.02, lift: 0, action: { dismiss() }) { focused in
                Text(PMString("ext.tv.sources.cancel"))
                    .tvFont(.caption, weight: .semibold).foregroundStyle(TVColor.text)
                    .padding(.horizontal, 26).padding(.vertical, 16)
                    .background(focused ? TVColor.surfaceStrong : TVColor.surfaceSubtle,
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    /// 账号和密码必须是同宽同高的两格。tvOS 的原生 `TextField` / `SecureField` 会按
    /// 占位串的宽度收缩,「用户名」和「密码」字数不同,就成了一个大一个小;把标题提到
    /// 框外、占位串留空,再让输入框撑满同一列宽,两格才对齐,框内文字也由系统垂直居中。
    private func credentialField<Content: View>(
        icon: String,
        title: String,
        field: Field,
        @ViewBuilder _ content: @escaping () -> Content
    ) -> some View {
        let isFocused = focus == field
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isFocused ? TVColor.brand : TVColor.textFaint)
                    .frame(width: 26)
                Text(title).tvFont(.caption)
                    .foregroundStyle(isFocused ? TVColor.text : TVColor.textFaint)
            }
            TVTextFieldBox {
                content().accessibilityLabel(title)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func save() {
        guard canSave else { return }
        guard store.saveManualCredential(
            sourceID: source.id,
            username: username.trimmingCharacters(in: .whitespaces),
            password: password
        ) else {
            saveFailed = true
            return
        }
        dismiss()
    }

    private func clearLocal() {
        store.clearManualCredential(sourceID: source.id)
        password = ""
        dismiss()
    }
}

struct TVMetadataMaintenanceView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var artistArtworkTask: Task<Void, Never>?
    @State private var artistArtworkProgress = ""

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    Text(String(localized: "metadata")).tvFont(.pageTitle)
                    Spacer()
                    TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
                }
                HStack(alignment: .top, spacing: 48) {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(PMString("tv_metadata_reread")).tvFont(.sectionTitle)
                        Text(PMString("tv_metadata_reread_body"))
                            .tvFont(.body).foregroundStyle(TVColor.textMuted)
                        // 直接对全部可扫描的源重读;只想重读某一个源,在音乐源页长按该源。
                        TVPillButton(
                            title: PMString(store.rereadAllTagsProgress == nil
                                ? "tv_metadata_reread"
                                : "ext.tv.scan.cancelScan"),
                            systemImage: store.rereadAllTagsProgress == nil
                                ? "arrow.clockwise"
                                : "stop.circle",
                            action: {
                                if store.rereadAllTagsProgress == nil {
                                    store.rereadAllTags()
                                } else {
                                    store.cancelRereadAllTags()
                                }
                            }
                        )
                        .accessibilityIdentifier("tv.metadata.rereadAll")
                        if let progress = store.rereadAllTagsProgress {
                            Text(verbatim: "\(progress.sourceName) · \(progress.index)/\(progress.total)")
                                .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                        }
                        Text(PMString("tv_metadata_reread_single_hint"))
                            .tvFont(.caption).foregroundStyle(TVColor.textFaint)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .focusSection()
                    VStack(alignment: .leading, spacing: 20) {
                        Text(PMString("tv_complete_artist_artwork")).tvFont(.sectionTitle)
                        Text(PMString("tv_artist_artwork_source_hint"))
                            .tvFont(.body).foregroundStyle(TVColor.textMuted)
                        TVPillButton(
                            title: PMString(artistArtworkTask == nil
                                ? "tv_complete_artist_artwork" : "ext.tv.sources.cancel"),
                            systemImage: artistArtworkTask == nil ? "person.crop.circle.badge.plus" : "xmark",
                            action: refreshArtistArtwork
                        )
                        .disabled(store.artists.isEmpty)
                        .accessibilityIdentifier("tv.metadata.completeArtistArtwork")
                        if !artistArtworkProgress.isEmpty {
                            Text(artistArtworkProgress).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                        }
                    }
                    .padding(28).frame(width: 440, alignment: .leading).tvPanel(radius: 20)
                    .focusSection()
                }
            }
            .padding(.horizontal, 80).padding(.vertical, 48)
        }
        .foregroundStyle(TVColor.text)
        .onExitCommand { dismiss() }
        .onDisappear { artistArtworkTask?.cancel(); artistArtworkTask = nil }
        .accessibilityIdentifier("tv.metadata.maintenance")
    }

    private func refreshArtistArtwork() {
        if let task = artistArtworkTask { task.cancel(); artistArtworkTask = nil; return }
        let candidates = store.artists.filter { artist in
            let presentation = store.library.artworkPresentation(for: .init(kind: .artist, id: artist.id))
            return presentation.resolution == .automatic
                && store.library.visibleArtist(id: artist.id)?.thumbnailPath?.isEmpty != false
        }
        artistArtworkTask = Task { @MainActor in
            var available = 0
            var missing = 0
            for (index, artist) in candidates.enumerated() {
                guard !Task.isCancelled else { return }
                artistArtworkProgress = PMString("batch_scrape_artwork_progress_format", index + 1, candidates.count)
                let data = await ArtworkFetchService.shared.fetchArtistImage(
                    artistName: artist.name, artistID: artist.id,
                    isAppleMusicArtist: store.library.artistHasAppleMusicSongs(artist.id)
                )
                guard !Task.isCancelled else { return }
                if data != nil {
                    available += 1
                    NotificationCenter.default.post(name: .primuseArtworkDidCache, object: nil,
                                                    userInfo: ["artistID": artist.id])
                } else { missing += 1 }
            }
            artistArtworkProgress = PMString("batch_scrape_artwork_counts_format", available, missing)
            artistArtworkTask = nil
        }
    }
}
#endif
