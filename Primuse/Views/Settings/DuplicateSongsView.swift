import SwiftUI
import PrimuseKit
#if os(macOS)
import AppKit

extension DuplicateSongLocation {
    static func localizedSourceNameForMac(_ name: String) -> String {
        guard Locale.preferredLanguages.first?.hasPrefix("zh") != true else { return name }
        switch name.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "百度网盘": return String(localized: "Baidu Netdisk")
        case "群晖", "群晖 NAS", "Synology NAS": return "Synology"
        case "阿里云盘": return "Aliyun Drive"
        case "本地", "本地文件": return "Local Files"
        default: return name
        }
    }
}
#endif

/// 「能清掉几首、腾出多少空间」按输入记住。每组都要建几个 Set、挑一次首选, 底栏、
/// 确认框、按钮禁用各要一遍, 清理时进度每走一首整页又重算一遍; 几千组就是几百毫秒。
private final class DuplicateCleanupTotalsCache {
    struct Key: Equatable {
        let groupsRevision: Int
        let deletionScope: DuplicateCleanupDeletionScope
        let fileDeletingSourceIDs: Set<String>
        let retentionStrategy: String
        let keptOverrides: [String: Set<String>]
    }

    struct Totals {
        var redundantCount = 0
        var recoverableBytes: Int64 = 0
    }

    private var key: Key?
    private var cached = Totals()

    func totals(for key: Key, make: () -> Totals) -> Totals {
        if key == self.key { return cached }
        cached = make()
        self.key = key
        return cached
    }
}

/// 重复歌曲管理 — 找 library 里 title+artist+duration 一致的多版本歌曲,
/// 让用户保留一个 (推荐: 最高音质), 其他从 library 移除。
///
/// 支持删除的源会同步删源端音频；同名歌词/封面 sidecar 只有在没有保留歌曲
/// 继续使用时才删除。本地库记录、tombstone 和缓存统一由 SourceManager/MusicLibrary 链路处理。
struct DuplicateSongsView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(DuplicateCleanupService.self) private var cleaner
    /// 只在按钮动作里读它（试听、删前停下），body 不读播放状态，免得整页跟着播放进度重算。
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss

    @State private var groups: [DuplicateGroup] = []
    /// `groups` 每换一次加一, 给上面的合计缓存当键; 比较整份分组太贵。
    @State private var groupsRevision = 0
    @State private var totalsCache = DuplicateCleanupTotalsCache()
    @State private var isScanning = false
    @State private var expandedGroupID: String?
    @State private var showCleanAllConfirm = false
    @State private var cleanedCount: Int = 0
    @State private var lastActionMessage: String?
    @State private var showAllGroups = false
    @State private var scanGeneration = 0
    @State private var showDeletionFailures = false
    @State private var pendingDeletion: [Song] = [] // crash-pattern: allow library-array-property bounded duplicate songs confirmed for deletion
    @State private var showSelectionConfirm = false
    /// 从音乐服务器删歌的第二次确认。
    @State private var serverDeletionRequest: ServerSongDeletionRequest?
    /// 点了「同一个文件」的那一份：说明为什么不删，给「仅从本设备移除这一份」。
    @State private var pendingSameFileCopy: SameFileCopy?
    @State private var pendingLocalRemoval: Song?
    /// 落在重复分组里的仅歌单的歌（`CollectionOnlySongStore`），随分组一起刷新。
    @State private var groupCollectionOnlySongIDs: Set<String> = [] // crash-pattern: allow song-id-collection-property bounded collection-only song IDs within detected duplicate groups
    /// 最近一次在这页开始试听的那一份。删掉或移除它之前先停下，不让播放器接着放队列里的下一首。
    @State private var auditionSongID: String?
    #if os(macOS)
    @State private var retentionStrategy: MacDuplicateRetentionStrategy = .highestBitrate
    @State private var macKeptSongIDsByGroup: [String: Set<String>] = [:] // crash-pattern: allow song-id-collection-property bounded kept song IDs per duplicate group
    #endif

    /// 一次性最多渲染多少个 Section, 超过后下面给个「显示全部」按钮。
    /// SwiftUI Form 大量 Section + DisclosureGroup 会让 macOS 渲染掉帧,
    /// 100 是经验值: 用户该清的早就用「一键清理」按钮处理了, 看完整列表
    /// 是相对边缘的需求, 显式展开避免默认 paint 卡。
    private static let initialGroupRenderCap = 100

    #if os(macOS)
    private static let macVisibleDuplicateColumns = 3
    private static let macDuplicateCardSpacing: CGFloat = 10
    private static let macDuplicateCardMinWidth: CGFloat = 224
    private static let macDuplicateCardPadding: CGFloat = 10
    #endif

    #if os(macOS)
    private enum MacDuplicateRetentionStrategy: String, CaseIterable, Hashable {
        case highestBitrate, largestFile, newest

        var title: String {
            switch self {
            case .highestBitrate: return String(localized: "dup_keep_highest_bitrate")
            case .largestFile: return String(localized: "dup_keep_largest_file")
            case .newest: return String(localized: "dup_keep_newest")
            }
        }
    }
    #endif

    @ViewBuilder
    var body: some View {
        Group {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
        }
        .sheet(isPresented: $showDeletionFailures) {
            DuplicateDeletionFailuresView()
        }
        .alert("dup_clean_all_confirm", isPresented: $showSelectionConfirm) {
            Button("delete", role: .destructive) {
                requestCleanup(pendingDeletion)
                pendingDeletion = []
            }
            Button("cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            Text(String(format: String(localized: "dup_delete_source_warning_format"), pendingDeletion.count))
        }
        .serverSongDeletionConfirmation($serverDeletionRequest)
        .alert(
            "song_remove_from_device",
            isPresented: Binding(
                get: { pendingLocalRemoval != nil },
                set: { if !$0 { pendingLocalRemoval = nil } }
            ),
            presenting: pendingLocalRemoval
        ) { song in
            Button("song_remove_from_device", role: .destructive) {
                removeCopyFromThisDevice(song)
            }
            Button("cancel", role: .cancel) {}
        } message: { _ in
            Text("song_remove_from_device_message")
        }
        .alert(
            Text("dup_same_file_title"),
            isPresented: Binding(
                get: { pendingSameFileCopy != nil },
                set: { if !$0 { pendingSameFileCopy = nil } }
            ),
            presenting: pendingSameFileCopy
        ) { copy in
            Button("dup_same_file_remove_action", role: .destructive) {
                removeSameFileCopyFromThisDevice(copy)
            }
            Button("cancel", role: .cancel) {}
        } message: { copy in
            Text(verbatim: String(
                format: String(localized: "dup_same_file_message_format"),
                duplicateSourceDisplayName(copy.song),
                ListFormatter.localizedString(byJoining: copy.otherSourceNames)
            ))
        }
    }

    /// 同一个文件经几个来源进了资料库时的其中一份，和另外几份所在的来源名。
    private struct SameFileCopy: Identifiable {
        let song: Song
        let otherSourceNames: [String]
        var id: String { song.id }
    }

    private var iosBody: some View {
        Form {
            if !cleaner.lastSourceFailures.isEmpty {
                Section {
                    Button("dup_delete_result_title") { showDeletionFailures = true }
                        .disabled(cleaner.progress != nil)
                }
            }
            // 内嵌进度条 (而不是 overlay), 这样切到其他菜单再回来仍能看到,
            // 因为状态在 DuplicateCleanupService 里, 不绑 view 生命周期。
            if let p = cleaner.progress {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(String(format: String(localized: "dup_cleaning_progress_format"),
                                        p.done, p.total))
                                .font(.subheadline.weight(.medium))
                                .monospacedDigit()
                            Spacer()
                        }
                        ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                            .progressViewStyle(.linear)
                    }
                    .padding(.vertical, 4)
                }
            }

            if !isScanning && groups.isEmpty {
                emptyStateSection
            } else {
                if isScanning {
                    Section {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("dup_scanning").foregroundStyle(.secondary)
                        }
                    }
                } else {
                    summarySection
                    cleanAllSection

                    ForEach(visibleGroups) { group in
                        groupSection(group)
                    }

                    if !showAllGroups, groups.count > Self.initialGroupRenderCap {
                        Section {
                            Button {
                                showAllGroups = true
                            } label: {
                                HStack {
                                    Image(systemName: "list.bullet.indent")
                                    Text(String(format: String(localized: "dup_show_all_format"),
                                                groups.count - Self.initialGroupRenderCap))
                                }
                                .settingsAnchor("duplicates.showAll")
                            }
                        } header: {
                            SettingsInfoHeader("dup_groups_count") { Text("dup_show_all_hint") }
                        }
                    }
                }
            }
        }
        .navigationTitle("dup_title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await rescan() }
        .refreshable { await rescan() }
        // 用 alert 而非 confirmationDialog: iOS 26 在 Form 内的
        // confirmationDialog 会按 popover 锚到触发按钮, 看起来像悬浮
        // 气泡且位置不固定; alert 居中显示更明显, destructive button
        // 也清楚。
        .alert(
            "dup_clean_all_confirm",
            isPresented: $showCleanAllConfirm
        ) {
            Button("dup_keep_best_action_short", role: .destructive) {
                cleanAll()
            }
            .settingsAnchor("duplicates.keepBest")
            Button("cancel", role: .cancel) {}
        } message: {
            Text(String(format: String(localized: "dup_clean_all_message_format"), totalRedundantCount))
            Text(String(format: String(localized: "dup_delete_source_warning_format"), totalRedundantCount))
        }
        .overlay(alignment: .bottom) {
            if let msg = lastActionMessage {
                Text(msg)
                    .font(.subheadline)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: cleaner.completionRevision) { _, _ in
            // 后台完成后顺便 rescan + 给个总结提示, 即便用户切走又回来也成。
            showCleanupResult()
            Task { await rescan() }
        }
        .onChange(of: cleaner.deviceLocalRemovalRevision) { _, _ in
            // 仅本机隐藏: 不弹结果提示, 只重扫让分组去掉被隐藏的行。
            Task { await rescan() }
        }
    }

    #if os(macOS)
    private var macBody: some View {
        duplicateCleanupArtboard
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PMColor.bg.ignoresSafeArea())
            .navigationTitle("dup_title")
            .task { await rescan() }
            .alert(
                "dup_clean_all_confirm",
                isPresented: $showCleanAllConfirm
            ) {
                Button("dup_mac_delete", role: .destructive) {
                    cleanAll()
                }
                Button("cancel", role: .cancel) {}
            } message: {
                Text(String(
                    format: String(localized: "dup_mac_delete_footer_format"),
                    totalRedundantCount,
                    recoverableSizeText
                ))
                Text(String(format: String(localized: "dup_delete_source_warning_format"), totalRedundantCount))
            }
            .overlay(alignment: .bottom) {
                if let msg = lastActionMessage {
                    Text(msg)
                        .font(.subheadline)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.thinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onChange(of: cleaner.completionRevision) { _, _ in
                showCleanupResult()
                Task { await rescan() }
            }
            .onChange(of: cleaner.deviceLocalRemovalRevision) { _, _ in
                Task { await rescan() }
            }
            .onChange(of: retentionStrategy) { _, _ in
                macKeptSongIDsByGroup.removeAll(keepingCapacity: true)
            }
    }

    private var duplicateCleanupArtboard: some View {
        VStack(spacing: 0) {
            duplicateMacHeader

            if !cleaner.lastSourceFailures.isEmpty {
                Button("dup_delete_result_title") { showDeletionFailures = true }
                    .disabled(cleaner.progress != nil)
                    .padding(.top, 8)
            }

            duplicateSummaryCard
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 8)

            duplicateGroupsScroll

            cleanAllCard
        }
        .frame(width: 820, height: 680)
        .background(PMColor.bg)
        .clipped()
    }

    /// 和「工具」里其他几块面板(设备传输、缓存同步、歌词格式转换)同一种标题行。
    private var duplicateMacHeader: some View {
        MacSheetHeader(
            Text(verbatim: String(localized: "Duplicate Song Cleanup")),
            systemImage: "arrow.triangle.2.circlepath",
            onClose: { dismiss() }
        )
    }

    private var duplicateGroupsScroll: some View {
        ScrollView(.vertical, showsIndicators: true) {
            duplicateGroupsContent
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await rescan() }
    }

    @ViewBuilder
    private var duplicateGroupsContent: some View {
        if let p = cleaner.progress {
            cleanupProgressCard(p)
                .padding(.bottom, 14)
        }

        if isScanning {
            scanningCard
        } else if groups.isEmpty {
            emptyMacCard
        } else {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(visibleGroups) { group in
                    macGroupRow(group)
                }

                if !showAllGroups, groups.count > Self.initialGroupRenderCap {
                    showAllDuplicateGroupsButton
                }
            }
        }
    }

    private var showAllDuplicateGroupsButton: some View {
        Button {
            showAllGroups = true
        } label: {
            Label(String(format: String(localized: "dup_show_all_format"),
                         groups.count - Self.initialGroupRenderCap),
                  systemImage: "list.bullet.indent")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(PMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(PMColor.bgElev, in: .rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private var duplicateSummaryCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(PMColor.brand)
                .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: String(format: String(localized: "dup_mac_summary_format"), groups.count, totalDuplicateFileCount))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)

                Text(verbatim: duplicateMatchCriteriaText)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
            }

            Spacer()

            Picker("", selection: $retentionStrategy) {
                ForEach(MacDuplicateRetentionStrategy.allCases, id: \.self) { strategy in
                    Text(strategy.title).tag(strategy)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 170)
        }
        .padding(14)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
    }

    @ViewBuilder
    private var cleanAllCard: some View {
        Group {
            // 清理在 DuplicateCleanupService 里跑, 不绑这个窗口的生命周期 —— 清理
            // 过程中底栏换成"在后台继续", 用户可以直接关掉窗口去用 app, 清理照常
            // 进行; 重新打开本工具还能看到进度。
            if let progress = cleaner.progress {
                cleaningFooter(progress)
            } else {
                idleFooter
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 64)
        .background(PMColor.bg)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }

    private var idleFooter: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                Text(verbatim: String(format: String(localized: "dup_mac_delete_footer_format"), totalRedundantCount, recoverableSizeText))
                    .foregroundStyle(PMColor.textMuted)
            }
            .font(.system(size: 12))

            Spacer()

            Button("cancel") { dismiss() }
                .font(.system(size: 12, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))

            Button(role: .destructive) {
                showCleanAllConfirm = true
            } label: {
                Text(verbatim: String(localized: "dup_clean_all_action"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .background(PMColor.bad, in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(totalRedundantCount == 0 || cleaner.progress != nil)
        }
    }

    private func cleaningFooter(_ progress: DuplicateCleanupService.Progress) -> some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            HStack(spacing: 0) {
                Text(verbatim: String(format: String(localized: "dup_mac_cleaning_footer_format"), progress.done, progress.total))
                    .foregroundStyle(PMColor.textMuted)
            }
            .font(.system(size: 12))

            Spacer()

            Button("dup_mac_continue_background") { dismiss() }
                .font(.system(size: 12, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(PMColor.brand, in: .rect(cornerRadius: 6))
        }
    }

    private func cleanupProgressCard(_ progress: DuplicateCleanupService.Progress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ProgressView().controlSize(.small)
                Text(String(format: String(localized: "dup_cleaning_progress_format"),
                            progress.done, progress.total))
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.text)
                Spacer()
            }
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                .progressViewStyle(.linear)
                .tint(PMColor.brand)
        }
        .padding(14)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
    }

    private var scanningCard: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("dup_scanning")
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.textMuted)
            Spacer()
        }
        .padding(14)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 10))
    }

    private var emptyMacCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 42))
                .foregroundStyle(PMColor.ok)
            Text("dup_none_title")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PMColor.text)
            Text("dup_none_desc")
                .font(.system(size: 12))
                .foregroundStyle(PMColor.textMuted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
    }

    private func macGroupRow(_ group: DuplicateGroup) -> some View {
        let scope = deletionScopeSnapshot
        let keptSongIDs = macKeptSongIDs(
            in: group,
            scope: scope
        )
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                CachedArtworkView(
                    coverRef: group.bestSong.coverArtFileName,
                    songID: group.bestSong.id,
                    size: 34,
                    cornerRadius: 6,
                    sourceID: group.bestSong.sourceID,
                    filePath: group.bestSong.filePath,
                    fileFormat: group.bestSong.fileFormat
                )

                Text(group.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)

                Text(verbatim: "· \(group.artist.isEmpty ? "—" : group.artist)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)

                Text(verbatim: String(format: String(localized: "dup_mac_copies_format"), group.count))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PMColor.brand)
                    .padding(.horizontal, 7)
                    .frame(height: 18)
                    .background(PMColor.brand.opacity(0.14), in: .capsule)

                Spacer()
            }

            GeometryReader { proxy in
                let cardWidth = macDuplicateCardWidth(
                    availableWidth: proxy.size.width,
                    songCount: group.songs.count
                )

                if group.songs.count <= Self.macVisibleDuplicateColumns {
                    HStack(alignment: .top, spacing: Self.macDuplicateCardSpacing) {
                        macSongCards(
                            in: group,
                            scope: scope,
                            keptSongIDs: keptSongIDs,
                            cardWidth: cardWidth
                        )
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        LazyHStack(alignment: .top, spacing: Self.macDuplicateCardSpacing) {
                            macSongCards(
                                in: group,
                                scope: scope,
                                keptSongIDs: keptSongIDs,
                                cardWidth: cardWidth
                            )
                        }
                    }
                    .pmStopsAtVerticalBar()
                }
            }
            .frame(height: 104)
        }
        .padding(12)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
    }

    private func macDuplicateCardWidth(availableWidth: CGFloat, songCount: Int) -> CGFloat {
        let visibleColumns = min(max(songCount, 1), Self.macVisibleDuplicateColumns)
        let spacing = CGFloat(max(visibleColumns - 1, 0)) * Self.macDuplicateCardSpacing
        let fittedWidth = (availableWidth - spacing) / CGFloat(visibleColumns)
        return max(Self.macDuplicateCardMinWidth, fittedWidth)
    }

    @ViewBuilder
    private func macSongCards(
        in group: DuplicateGroup,
        scope: DuplicateCleanupDeletionScope,
        keptSongIDs: Set<String>,
        cardWidth: CGFloat
    ) -> some View {
        let writableSongIDs = Set(scope.writableSongs(in: group.songs).map(\.id))
        let sameFileCopies = scope.sameFileCopies(in: group.songs)
        ForEach(group.songs, id: \.id) { @Sendable song in LazyItemCell {
            let location = DuplicateSongLocation(song: song, source: sourcesStore.source(id: song.sourceID))
            macSongCard(
                song: song,
                location: location,
                group: group,
                isKept: keptSongIDs.contains(song.id),
                isReadOnly: !writableSongIDs.contains(song.id),
                individualAction: scope.individualAction(for: song, in: group.songs),
                sameFileCopy: sameFileCopy(song, in: group, copies: sameFileCopies)
            )
            .frame(width: cardWidth, height: 104)
            .help(Text(verbatim: location.label))
            .contextMenu { location.copyPathButton }
            // 叠在卡片按钮外面，点它不会切换保留/删除；位置正好盖住卡片第一行右端留的空位。
            .overlay(alignment: .topTrailing) {
                auditionButton(for: song, style: .card)
                    .padding(Self.macDuplicateCardPadding)
            }
        } }
    }

    @ViewBuilder
    private func macSongCard(
        song: Song,
        location: DuplicateSongLocation,
        group: DuplicateGroup,
        isKept: Bool,
        isReadOnly: Bool,
        individualAction: DuplicateCleanupDeletionScope.IndividualAction,
        sameFileCopy: SameFileCopy?
    ) -> some View {
        let action = sameFileCopy != nil
            ? String(localized: "dup_same_file_badge")
            : individualAction == .removeFromDevice
            ? String(localized: "song_remove_from_device")
            : isReadOnly
            ? String(localized: "dup_mac_keep_read_only")
            : String(localized: isKept ? "dup_mac_keep" : "dup_mac_delete")
        let accessibilityLabel = Text(verbatim: "\(action) · \(location.label)")

        if let sameFileCopy {
            // 同一个文件经几个来源出现：不删，点开说明并给「仅从本设备移除这一份」。
            Button {
                pendingSameFileCopy = sameFileCopy
            } label: {
                macSongCardContent(
                    song: song,
                    location: location,
                    action: action,
                    isKept: true,
                    isReadOnly: true,
                    isSameFile: true
                )
            }
            .buttonStyle(.plain)
            .disabled(individualAction == .keep || cleaner.progress != nil)
            .accessibilityLabel(accessibilityLabel)
        } else if isReadOnly {
            Button {
                pendingLocalRemoval = song
            } label: {
                macSongCardContent(
                    song: song,
                    location: location,
                    action: action,
                    isKept: true,
                    isReadOnly: true,
                    isSameFile: false
                )
            }
            .buttonStyle(.plain)
            .disabled(individualAction == .keep || cleaner.progress != nil)
            .accessibilityLabel(accessibilityLabel)
        } else {
            Button {
                toggleMacSongKept(song, in: group)
            } label: {
                macSongCardContent(
                    song: song,
                    location: location,
                    action: action,
                    isKept: isKept,
                    isReadOnly: false,
                    isSameFile: false
                )
            }
            .buttonStyle(.plain)
            .disabled(cleaner.progress != nil)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(Text(verbatim: action))
            .accessibilityAddTraits(isKept ? [] : .isSelected)
        }
    }

    private func macSongCardContent(
        song: Song,
        location: DuplicateSongLocation,
        action: String,
        isKept: Bool,
        isReadOnly: Bool,
        isSameFile: Bool
    ) -> some View {
        let statusColor = isReadOnly ? PMColor.textMuted : (isKept ? PMColor.brand : PMColor.bad)
        let statusIcon = isSameFile
            ? "link"
            : isReadOnly
            ? "lock.fill"
            : (isKept ? "circle" : "checkmark.circle.fill")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: statusIcon)
                    .font(.system(size: 11, weight: .semibold))

                Text(verbatim: action)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                macFormatLabel(song)

                // 试听按钮叠在这里（见 `macSongCards`），这一格只占位。
                Color.clear
                    .frame(
                        width: DuplicateAuditionButton.cardGlyphSide,
                        height: DuplicateAuditionButton.cardGlyphSide
                    )
            }
            .foregroundStyle(statusColor)

            HStack(spacing: 6) {
                Image(systemName: isReadOnly ? "music.note" : "externaldrive.fill")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(PMColor.textFaint)

                Text(verbatim: location.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1).truncationMode(.middle)

                Spacer(minLength: 0)
            }

            HStack(alignment: .top, spacing: 8) {
                macQualityMetric("smart_field_bitRate", value: bitrateText(song))
                macQualityMetric("sample_rate_label", value: sampleRateText(song))
                macQualityMetric("file_size_label", value: fileSizeText(song))
            }
        }
        .padding(Self.macDuplicateCardPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PMColor.bg, in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        .overlay(alignment: .top) {
            if !isKept && !isReadOnly {
                Capsule()
                    .fill(PMColor.bad)
                    .frame(width: 34, height: 2)
                    .padding(.top, 1)
            }
        }
        .contentShape(Rectangle())
    }

    private func macQualityMetric(_ title: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(PMColor.textFaint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func macFormatLabel(_ song: Song) -> some View {
        let format = song.codecFormat.displayName.uppercased()
        let text = format.isEmpty ? "—" : format
        let isLossless = ["FLAC", "ALAC", "APE", "WAV", "AIFF"].contains(format)
        let foreground = isLossless ? PMColor.flac : PMColor.textMuted
        return Text(verbatim: text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(foreground.opacity(0.10), in: .capsule)
    }
    #endif

    // MARK: - Sections

    private var emptyStateSection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.green)
                Text("dup_none_title").font(.headline)
                Text("dup_none_desc")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
        }
    }

    private var summarySection: some View {
        Section {
            HStack(spacing: 6) {
                Label("dup_groups_count", systemImage: "square.stack.3d.up")
                SettingsInfoButton {
                    Text("dup_summary_footer")
                }
                Spacer()
                Text("\(groups.count)").foregroundStyle(.secondary).monospacedDigit()
            }
            HStack {
                Label("dup_redundant_count", systemImage: "trash")
                Spacer()
                Text("\(totalRedundantCount)").foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private var cleanAllSection: some View {
        Section {
            Button(role: .destructive) {
                showCleanAllConfirm = true
            } label: {
                HStack {
                    Image(systemName: "wand.and.stars")
                    Text("dup_clean_all_action")
                }
            }
            .settingsAnchor("duplicates.cleanAll")
            .disabled(totalRedundantCount == 0 || cleaner.progress != nil)
        }
    }

    @ViewBuilder
    private func groupSection(_ group: DuplicateGroup) -> some View {
        let scope = deletionScopeSnapshot
        let groupRemovableSongs = removableSongs(
            in: group,
            scope: scope
        )
        let sameFileCopies = scope.sameFileCopies(in: group.songs)
        Section {
            DisclosureGroup(
                isExpanded: Binding(
                    snapshot: expandedGroupID == group.id,
                    set: { isExpanded in expandedGroupID = isExpanded ? group.id : nil }
                )
            ) {
                ForEach(group.songs, id: \.id) { song in
                    songRow(
                        song: song,
                        isBest: song.id == group.bestSong.id,
                        group: group,
                        action: scope.individualAction(for: song, in: group.songs),
                        sameFileCopy: sameFileCopy(song, in: group, copies: sameFileCopies)
                    )
                }

                Button {
                    keepBest(of: group)
                } label: {
                    HStack {
                        Image(systemName: "sparkles")
                        Text(String(format: String(localized: "dup_keep_best_action_format"), groupRemovableSongs.count))
                    }
                    .font(.subheadline.weight(.medium))
                }
                .padding(.vertical, 4)
                .disabled(groupRemovableSongs.isEmpty || cleaner.progress != nil)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(group.artist.isEmpty ? "—" : group.artist)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text("\(group.count)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder
    private func songRow(
        song: Song,
        isBest: Bool,
        group: DuplicateGroup,
        action: DuplicateCleanupDeletionScope.IndividualAction,
        sameFileCopy: SameFileCopy?
    ) -> some View {
        HStack(spacing: 12) {
            auditionButton(for: song, style: .list)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(song.codecFormat.displayName)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(formatBadgeColor(song).opacity(0.18)))
                        .foregroundStyle(formatBadgeColor(song))
                    if isBest {
                        Text("dup_best_badge")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                            .foregroundStyle(.green)
                    }
                }
                Text(qualityDescription(song))
                    .font(.caption2).foregroundStyle(.secondary)
                let location = DuplicateSongLocation(song: song, source: sourcesStore.source(id: song.sourceID))
                Text(verbatim: location.label)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(2).truncationMode(.middle)
                    .contextMenu { location.copyPathButton }
                if let sameFileCopy {
                    Label {
                        Text(verbatim: String(
                            format: String(localized: "dup_same_file_caption_format"),
                            ListFormatter.localizedString(byJoining: sameFileCopy.otherSourceNames)
                        ))
                    } icon: {
                        Image(systemName: "link")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                }
            }

            Spacer()

            if let sameFileCopy {
                // 同一个文件经几个来源出现：不删，点开说明并给「仅从本设备移除这一份」。
                Button {
                    pendingSameFileCopy = sameFileCopy
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .disabled(action == .keep || cleaner.progress != nil)
                .accessibilityLabel(Text("dup_same_file_remove_action"))
            } else if action == .removeFromDevice {
                Button {
                    pendingLocalRemoval = song
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .disabled(cleaner.progress != nil)
                .accessibilityLabel(Text("song_remove_from_device"))
            } else {
                Button(role: .destructive) {
                    deleteSingle(song: song, in: group)
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .disabled(action == .keep || cleaner.progress != nil)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func auditionButton(for song: Song, style: DuplicateAuditionButton.Style) -> some View {
        DuplicateAuditionButton(
            song: song,
            sourceName: duplicateSourceDisplayName(song),
            style: style,
            canStart: cleaner.progress == nil,
            onStart: { auditionSongID = song.id }
        )
    }

    /// 要删 / 移除的里面有这页正在试听的那一份：先停下。播放器随后把它从队列里拿掉时
    /// 就只是换上下一首停着，不会接着放一首不相干的歌。不是从这页开始放的照常处理。
    private func stopAudition(ifRemoving songIDs: Set<String>) {
        guard let auditionSongID,
              songIDs.contains(auditionSongID),
              player.currentSong?.id == auditionSongID else { return }
        self.auditionSongID = nil
        if player.isPlaying || player.isLoading {
            player.pause()
        }
    }

    private func rescan() async {
        scanGeneration &+= 1
        let generation = scanGeneration
        isScanning = true
        defer {
            if generation == scanGeneration {
                isScanning = false
            }
        }
        // 主线程只负责拍 snapshot, 分组、折叠、排序都到后台跑(10k+ 库在主线程要 1-3s)。
        var catalogDetected: [DuplicateGroup]?
        if let reader = LibraryCatalogAccess.reader(for: library) {
            do {
                catalogDetected = try await DuplicateCatalogScan.detect(reader: reader)
            } catch is CancellationError {
                return
            } catch {
                plog("Duplicate scan: catalog scan failed: \(error.localizedDescription)")
            }
        }
        guard let detected = catalogDetected else {
            scanGeneration &+= 1
            return
        }
        // A pull-to-refresh may have captured the pre-cleanup library while
        // the completion-triggered scan starts later with committed data.
        // Only the newest scan may publish, so an older detached result can
        // never restore the stale duplicate count.
        guard generation == scanGeneration else { return }
        groups = detected
        groupCollectionOnlySongIDs = Self.collectionOnlySongIDs(in: detected)
        groupsRevision &+= 1
        expandedGroupID = nil
        showAllGroups = false
        #if os(macOS)
        macKeptSongIDsByGroup.removeAll(keepingCapacity: true)
        #endif
    }

    /// 只留落在重复分组里的那些，免得合计缓存的键每次都哈希整份登记表。
    private static func collectionOnlySongIDs(in groups: [DuplicateGroup]) -> Set<String> {
        let registered = CollectionOnlySongStore.shared.songIDs
        guard !registered.isEmpty else { return [] }
        var result = Set<String>()
        for group in groups {
            for song in group.songs where registered.contains(song.id) {
                result.insert(song.id)
            }
        }
        return result
    }

    private func keepBest(of group: DuplicateGroup) {
        let toRemove = removableSongs(
            in: group,
            scope: deletionScopeSnapshot
        )
        guard !toRemove.isEmpty else { return }
        pendingDeletion = toRemove
        showSelectionConfirm = true
    }

    private func deleteSingle(song: Song, in group: DuplicateGroup) {
        guard deletionScopeSnapshot.individualAction(for: song, in: group.songs) == .deleteSourceFile else { return }
        pendingDeletion = [song]
        showSelectionConfirm = true
    }

    private func cleanAll() {
        let scope = deletionScopeSnapshot
        let toRemove = groups.flatMap {
            removableSongs(in: $0, scope: scope)
        }
        requestCleanup(toRemove)
    }

    /// 要删的里面有音乐服务器上的歌就再确认一次（服务器上的所有用户和客户端都会失去它们），
    /// 只有文件来源的照原来的一次确认。
    private func requestCleanup(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        guard let request = ServerSongDeletionRequest.make(
            deleting: songs,
            sources: sourcesStore.allSources,
            perform: { startCleanup(songs) }
        ) else {
            startCleanup(songs)
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: ServerSongDeletionRequest.presentationDelay)
            serverDeletionRequest = request
        }
    }

    private func removeSameFileCopyFromThisDevice(_ copy: SameFileCopy) {
        let detail = String(
            format: String(localized: "dup_same_file_ledger_detail_format"),
            ListFormatter.localizedString(byJoining: copy.otherSourceNames)
        )
        removeCopyFromThisDevice(copy.song, detail: detail)
    }

    private func removeCopyFromThisDevice(_ song: Song, detail: String? = nil) {
        stopAudition(ifRemoving: [song.id])
        Task {
            do {
                try await cleaner.removeCopyFromThisDevice(song, detail: detail)
                await rescan()
            } catch {
                flashAction(error.localizedDescription)
            }
        }
    }

    private func duplicateSourceDisplayName(_ song: Song) -> String {
        sourcesStore.allSources.first(where: { $0.id == song.sourceID })?.name
            ?? String(localized: "Unknown Source")
    }

    /// 这一份和别的来源里的某一份是同一个文件时，带上那几个来源的名字。
    private func sameFileCopy(
        _ song: Song,
        in group: DuplicateGroup,
        copies: [String: Set<String>]
    ) -> SameFileCopy? {
        guard let others = copies[song.id], !others.isEmpty else { return nil }
        var names: [String] = []
        for other in group.songs where others.contains(other.id) {
            let name = duplicateSourceDisplayName(other)
            if !names.contains(name) { names.append(name) }
        }
        return SameFileCopy(song: song, otherSourceNames: names)
    }

    /// Keep the completion-revision observer for cleanups that outlive this
    /// view, but also await a cleanup started by the visible view and rescan
    /// directly. In practice SwiftUI can coalesce the observable revision with
    /// the large library mutation, leaving the already-rendered duplicate
    /// groups on screen until the user navigates away and back even though the
    /// files and library rows were deleted successfully.
    private func startCleanup(_ songs: [Song]) {
        stopAudition(ifRemoving: Set(songs.map(\.id)))
        Task {
            if let cleanupTask = await cleaner.cleanupCopies(songs) {
                await cleanupTask.value
            }
            await rescan()
        }
    }

    private func showCleanupResult() {
        let failedCount = cleaner.lastFailedTitles.count
        if failedCount > 0 {
            showDeletionFailures = true
        } else if cleaner.lastCompletedCount > 0 {
            flashAction(String(
                format: String(localized: "dup_clean_all_done_format"),
                cleaner.lastCompletedCount
            ))
        }
    }

    private func flashAction(_ msg: String) {
        pmWithAnimation(.list) { lastActionMessage = msg }
        Task {
            try? await Task.sleep(for: .seconds(2))
            pmWithAnimation(.list) { lastActionMessage = nil }
        }
    }

    // MARK: - Display helpers

    /// 读到的输入(分组、源、保留方式、手动勾选)都在键里, 任何一样变了 body 都会重算到这里。
    private var cleanupTotals: DuplicateCleanupTotalsCache.Totals {
        let scope = deletionScopeSnapshot
        #if os(macOS)
        let fileDeletingSourceIDs = scope.fileDeletingSourceIDs
        let key = DuplicateCleanupTotalsCache.Key(
            groupsRevision: groupsRevision,
            deletionScope: scope,
            fileDeletingSourceIDs: fileDeletingSourceIDs,
            retentionStrategy: retentionStrategy.rawValue,
            keptOverrides: macKeptSongIDsByGroup
        )
        #else
        let fileDeletingSourceIDs: Set<String> = []
        let key = DuplicateCleanupTotalsCache.Key(
            groupsRevision: groupsRevision,
            deletionScope: scope,
            fileDeletingSourceIDs: fileDeletingSourceIDs,
            retentionStrategy: "",
            keptOverrides: [:]
        )
        #endif
        return totalsCache.totals(for: key) {
            var totals = DuplicateCleanupTotalsCache.Totals()
            for group in groups {
                let removable = removableSongs(in: group, scope: scope)
                totals.redundantCount += removable.count
                for song in removable where fileDeletingSourceIDs.contains(song.sourceID) {
                    totals.recoverableBytes += max(Int64(0), song.fileSize)
                }
            }
            return totals
        }
    }

    private var totalRedundantCount: Int {
        cleanupTotals.redundantCount
    }

    #if os(macOS)
    private var totalDuplicateFileCount: Int {
        groups.reduce(0) { $0 + $1.songs.count }
    }

    private var duplicateMatchCriteriaText: String {
        [
            String(localized: "title"),
            String(localized: "artist_label"),
            String(localized: "duration_label"),
        ].joined(separator: " + ")
    }

    private var recoverableBytes: Int64 {
        cleanupTotals.recoverableBytes
    }

    private var recoverableSizeText: String {
        ByteCountFormatter.string(fromByteCount: recoverableBytes, countStyle: .file)
    }

    private func preferredSong(in songs: [Song]) -> Song? {
        guard !songs.isEmpty else { return nil }
        switch retentionStrategy {
        case .highestBitrate:
            return songs.max { lhs, rhs in
                let leftQuality = (
                    lhs.bitRate ?? 0,
                    lhs.sampleRate ?? 0,
                    lhs.bitDepth ?? 0,
                    lhs.fileSize
                )
                let rightQuality = (
                    rhs.bitRate ?? 0,
                    rhs.sampleRate ?? 0,
                    rhs.bitDepth ?? 0,
                    rhs.fileSize
                )
                return leftQuality < rightQuality
            }
        case .largestFile:
            return songs.max { $0.fileSize < $1.fileSize }
        case .newest:
            return songs.max { newestDate($0) < newestDate($1) }
        }
    }

    private func macKeptSongIDs(
        in group: DuplicateGroup,
        scope: DuplicateCleanupDeletionScope
    ) -> Set<String> {
        let writableSongs = scope.writableSongs(in: group.songs)
        let writableSongIDs = writableSongs.map(\.id)
        let writableSongIDSet = Set(writableSongIDs)
        let readOnlySongIDs = Set(group.songs.lazy
            .filter { !writableSongIDSet.contains($0.id) }
            .map(\.id))

        if let overriddenSongIDs = macKeptSongIDsByGroup[group.id] {
            let validSongIDs = readOnlySongIDs.union(writableSongIDSet)
            var normalizedSongIDs = overriddenSongIDs.intersection(validSongIDs)
            normalizedSongIDs.formUnion(readOnlySongIDs)
            if !writableSongIDs.isEmpty,
               writableSongIDSet.isDisjoint(with: normalizedSongIDs),
               let fallbackSongID = preferredSong(in: writableSongs)?.id {
                normalizedSongIDs.insert(fallbackSongID)
            }
            return normalizedSongIDs
        }

        return DuplicateCleanupSelectionPolicy.defaultKeptSongIDs(
            readOnlySongIDs: readOnlySongIDs,
            writableSongIDs: writableSongIDs,
            preferredWritableSongID: preferredSong(in: writableSongs)?.id
        )
    }

    private func toggleMacSongKept(_ song: Song, in group: DuplicateGroup) {
        let scope = deletionScopeSnapshot
        let writableSongIDs = scope.writableSongs(in: group.songs).map(\.id)
        let writableSongIDSet = Set(writableSongIDs)
        guard writableSongIDSet.contains(song.id) else { return }

        let readOnlySongIDs = Set(group.songs.lazy
            .filter { !writableSongIDSet.contains($0.id) }
            .map(\.id))
        let currentKeptSongIDs = macKeptSongIDs(
            in: group,
            scope: scope
        )
        macKeptSongIDsByGroup[group.id] = DuplicateCleanupSelectionPolicy.toggledKeptSongIDs(
            currentKeptSongIDs: currentKeptSongIDs,
            toggledSongID: song.id,
            readOnlySongIDs: readOnlySongIDs,
            writableSongIDs: writableSongIDs
        )
    }

    private func macRemovableSongs(
        in group: DuplicateGroup,
        scope: DuplicateCleanupDeletionScope
    ) -> [Song] {
        let writableSongIDs = scope.writableSongs(in: group.songs).map(\.id)
        let removableSongIDs = DuplicateCleanupSelectionPolicy.removableSongIDs(
            writableSongIDs: writableSongIDs,
            keptSongIDs: macKeptSongIDs(
                in: group,
                scope: scope
            )
        )
        return group.songs.filter { removableSongIDs.contains($0.id) }
    }

    private func newestDate(_ song: Song) -> Date {
        song.lastModified ?? song.dateAdded
    }

    private func bitrateText(_ song: Song) -> String {
        song.formattedBitRate ?? "—"
    }

    private func sampleRateText(_ song: Song) -> String {
        guard let sampleRate = song.sampleRate, sampleRate > 0 else { return "—" }
        let value = Double(sampleRate) / 1000
        return value.rounded() == value ? "\(Int(value))k" : String(format: "%.1fk", value)
    }

    private func fileSizeText(_ song: Song) -> String {
        guard song.fileSize > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: song.fileSize, countStyle: .file)
    }
    #endif

    /// Read-only catalogues are never candidates for source deletion. Every
    /// group also preserves at least one writable copy so a streaming catalogue
    /// entry can never cause the user's only local/NAS copy to be removed.
    /// 和别的来源里的某一份是同一个文件的副本也不算可删（`DuplicateCleanupDeletionScope`）。
    private var deletionScopeSnapshot: DuplicateCleanupDeletionScope {
        DuplicateCleanupDeletionScope(
            sources: sourcesStore.sources,
            collectionOnlySongIDs: groupCollectionOnlySongIDs
        )
    }

    private func removableSongs(
        in group: DuplicateGroup,
        scope: DuplicateCleanupDeletionScope
    ) -> [Song] {
        #if os(macOS)
        return macRemovableSongs(in: group, scope: scope)
        #else
        // 按组内质量顺序保留第一份可删的，其余可删的才删。
        let writable = scope.writableSongs(in: group.songs)
        guard writable.count > 1 else { return [] }
        return Array(writable.dropFirst())
        #endif
    }

    private var visibleGroups: [DuplicateGroup] {
        if showAllGroups || groups.count <= Self.initialGroupRenderCap {
            return groups
        }
        return Array(groups.prefix(Self.initialGroupRenderCap))
    }

    private func qualityDescription(_ song: Song) -> String {
        var parts = [song.formattedBitRate, song.formattedSampleRate, song.formattedBitDepthDetail]
            .compactMap { $0 }
        if song.fileSize > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: song.fileSize, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    private func formatBadgeColor(_ song: Song) -> Color {
        switch song.fileFormat {
        case .flac, .alac, .wav, .aiff, .aif, .ape, .wv: return .purple
        case .dsf, .dff: return .pink
        default: return .blue
        }
    }
}

/// 试听重复分组里的某一份（不是组里推荐的那份）。按一下插到正在放的这首后面立刻播，
/// 和搜索结果里点歌一样，队列其余部分原样留着；再按一下暂停。正在放的就是这一份时显示暂停。
/// 播放状态只在这个小视图里读，换歌、暂停只重算这颗按钮。
private struct DuplicateAuditionButton: View {
    enum Style { case list, card }

    /// Mac 卡片第一行给按钮留的那一格边长。
    static let cardGlyphSide: CGFloat = 18

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library

    let song: Song
    /// 读屏时跟在按钮名后面，分清是哪个来源的那一份。
    let sourceName: String
    let style: Style
    /// 清理进行中不再开始新的试听；已经在放的仍然可以停。
    let canStart: Bool
    let onStart: () -> Void

    var body: some View {
        let isCurrent = !player.isLiveRadio && player.currentSong?.id == song.id
        let isAuditioning = isCurrent && (player.isPlaying || player.isLoading)
        let title: LocalizedStringKey = isAuditioning ? "dup_audition_stop" : "dup_audition_play"
        Button {
            toggle(isCurrent: isCurrent, isAuditioning: isAuditioning)
        } label: {
            glyph(isAuditioning: isAuditioning)
        }
        .buttonStyle(.borderless)
        .disabled(!isAuditioning && !canStart)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: sourceName))
        #if os(macOS)
        .help(Text(title))
        #endif
    }

    @ViewBuilder
    private func glyph(isAuditioning: Bool) -> some View {
        let symbol = isAuditioning ? "pause.circle.fill" : "play.circle"
        switch style {
        case .list:
            Image(systemName: symbol)
                .font(.title2)
                .contentTransition(.symbolEffect(.replace))
        case .card:
            #if os(macOS)
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isAuditioning ? PMColor.brand : PMColor.textMuted)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Self.cardGlyphSide, height: Self.cardGlyphSide)
                .contentShape(Rectangle())
            #else
            Image(systemName: symbol)
            #endif
        }
    }

    private func toggle(isCurrent: Bool, isAuditioning: Bool) {
        if isAuditioning {
            player.pause()
            return
        }
        if isCurrent {
            // 停在这一份上：原地接着放，不重新从头加载。
            player.resume()
            return
        }
        guard canStart,
              let current = library.song(id: song.id), current.isPlayable,
              let index = player.insertNextInQueue([current]) else { return }
        onStart()
        Task { await player.playFromQueue(at: index) }
    }
}

private struct DuplicateDeletionFailuresView: View {
    @Environment(DuplicateCleanupService.self) private var cleaner
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(\.dismiss) private var dismiss
    @State private var recoveringSource: MusicSource?
    @State private var localSource: MusicSource?
    @State private var recoveryError: String?
    @State private var pendingDeviceLocalRemoval: PendingDeviceLocalRemoval?

    /// Pending "remove from this device only" confirmation. Carries the count
    /// so the dialog message stays correct while the sheet is open.
    private struct PendingDeviceLocalRemoval: Identifiable, Equatable {
        let sourceID: String
        let count: Int
        var id: String { sourceID }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(String(format: String(localized: "dup_clean_failed_format"), cleaner.lastFailedTitles.count))
                    if cleaner.lastCompletedCount > 0 {
                        Text(String(format: String(localized: "dup_clean_all_done_format"), cleaner.lastCompletedCount))
                    }
                }
                ForEach(cleaner.lastSourceFailures) { failure in
                    Section(failure.source.name) {
                        Text(String(format: String(localized: "dup_clean_failed_format"), failure.songs.count))
                        ForEach(failure.reasons.sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { reason in
                            Text(helpText(reason, source: failure.source))
                                .foregroundStyle(.secondary)
                        }
                        if failure.source.type == .local {
                            #if os(iOS) || os(macOS)
                            if !LocalImportService.isManagedSource(failure.source), !failure.reasons.contains(.readOnly) {
                                Button("dup_delete_reauthorize") { localSource = latest(failure.source) }
                            }
                            #endif
                        } else {
                            Button(failure.source.type.requiresOAuth ? LocalizedStringKey("cloud_retry_auth") : LocalizedStringKey("edit_source")) {
                                recoveringSource = latest(failure.source)
                            }
                        }
                        Button("dup_delete_retry_source", role: .destructive) {
                            cleaner.retryFailedSource(failure.id)
                            dismiss()
                        }
                        .disabled(cleaner.progress != nil)
                        // WebDAV shares that answer 403/405 will keep refusing
                        // DELETE until the server admin changes the share, so
                        // offer the only outcome the app can still deliver:
                        // drop the copies from this device's library and leave
                        // the server files alone.
                        if failure.supportsDeviceLocalRemoval {
                            Button("dup_remove_local_only_action") {
                                pendingDeviceLocalRemoval = PendingDeviceLocalRemoval(
                                    sourceID: failure.id,
                                    count: failure.deviceLocalRemovableSongs.count
                                )
                            }
                            .disabled(cleaner.progress != nil)
                            // 挂在这个源自己的按钮上，弹框从按钮长出来。
                            .confirmationDialog(
                                "dup_remove_local_only_title",
                                isPresented: Binding(
                                    get: { pendingDeviceLocalRemoval?.id == failure.id },
                                    set: { if !$0 { pendingDeviceLocalRemoval = nil } }
                                ),
                                titleVisibility: .visible,
                                presenting: pendingDeviceLocalRemoval
                            ) { pending in
                                Button("dup_remove_local_only_action", role: .destructive) {
                                    do {
                                        try cleaner.removeFromThisDeviceOnly(sourceID: pending.sourceID)
                                    } catch {
                                        recoveryError = error.localizedDescription
                                    }
                                    pendingDeviceLocalRemoval = nil
                                    // 仍有其它源端失败时留在本表, 让剩余条目继续可见可处理。
                                    if cleaner.lastSourceFailures.isEmpty {
                                        dismiss()
                                    }
                                }
                                Button("cancel", role: .cancel) { pendingDeviceLocalRemoval = nil }
                            } message: { pending in
                                Text(String(
                                    format: String(localized: "dup_remove_local_only_message_format"),
                                    pending.count
                                ))
                            }
                        }
                    }
                }
            }
            .navigationTitle("dup_delete_result_title")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("close") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 360)
        #endif
        .sheet(item: $recoveringSource) { source in
            if source.type.requiresOAuth {
                CloudDriveConnectionView(source: source, selectedDirectories: .constant(source.scannedDirectories), requestReauthorization: true)
            } else {
                AddSourceView(sourceType: source.type, editingSource: source) { updated in
                    do {
                        guard try sourcesStore.updateDurably(updated.id, mutate: { $0 = updated }) else { return }
                        Task { await sourceManager.refreshConnector(for: updated.id) }
                    } catch {
                        recoveryError = error.localizedDescription
                    }
                }
            }
        }
        #if os(iOS)
        .sheet(item: $localSource) { source in
            VStack {
                Text("delete_source_original_selection").padding()
                if let recoveryError {
                    Text(recoveryError).foregroundStyle(.red).padding(.horizontal)
                }
                HStack {
                    Button("choose_folder") { localPickerMode = .referenceFolder }
                    Button("dup_delete_choose_files") { localPickerMode = .referenceFiles }
                    Button("cancel", role: .cancel) { localSource = nil }
                }
                .padding()
            }
            .sheet(item: $localPickerMode) { mode in
                IOSLocalDocumentPicker(mode: mode.value) { result in
                    localPickerMode = nil
                    switch result {
                    case .success(let urls): restoreLocalAccess(source, urls: urls)
                    case .failure(let error): recoveryError = error.localizedDescription
                    }
                }
            }
        }
        #elseif os(macOS)
        .onChange(of: localSource) { _, source in
            guard let source else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = true
            panel.message = String(localized: "delete_source_original_selection")
            panel.begin { response in
                guard response == .OK else { localSource = nil; return }
                restoreLocalAccess(source, urls: panel.urls)
            }
        }
        #endif
        .alert("dup_delete_result_title", isPresented: Binding(get: { recoveryError != nil && localSource == nil && recoveringSource == nil }, set: { if !$0 { recoveryError = nil } })) {
            Button("close", role: .cancel) { recoveryError = nil }
        } message: {
            Text(recoveryError ?? "")
        }
    }

    #if os(iOS)
    private enum LocalPicker: String, Identifiable {
        case referenceFolder, referenceFiles
        var id: String { rawValue }
        var value: LocalImportPickerMode { self == .referenceFolder ? .referenceFolder : .referenceFiles }
    }
    @State private var localPickerMode: LocalPicker?
    #endif

    private func latest(_ source: MusicSource) -> MusicSource { sourcesStore.source(id: source.id) ?? source }

    #if os(iOS) || os(macOS)
    private func restoreLocalAccess(_ source: MusicSource, urls: [URL]) {
        let snapshot = latest(source)
        Task { @MainActor in
            do {
                try await LocalBookmarkStore.reauthorizeOffMain(source: snapshot, urls: urls)
                await sourceManager.refreshConnector(for: snapshot.id, force: true)
                localSource = nil
            } catch {
                #if os(macOS)
                localSource = nil
                #endif
                recoveryError = error.localizedDescription
            }
        }
    }
    #endif

    private func helpText(_ reason: SourceFileDeletionFailureReason, source: MusicSource) -> String {
        switch reason {
        case .readOnly: // 飞牛音乐旧版本没有删除接口：说清楚要升级哪个应用。
            source.type == .fnMusic
                ? MusicServerDeletionError.unsupportedServer(.fnMusic).errorDescription ?? String(localized: "delete_source_read_only")
                : String(localized: "delete_source_read_only")
        case .permissionDenied: // 音乐服务器：说清楚在服务器的哪个设置里开删除权限。
            source.type == .local
                ? String(localized: "dup_delete_local_help")
                : source.type.deletesThroughMusicServer
                ? MusicServerDeletionError.notPermitted(source.type).errorDescription ?? String(localized: "dup_delete_permission_help")
                : String(localized: "dup_delete_permission_help")
        case .authenticationRequired:
            source.type == .local ? String(localized: "dup_delete_local_help") : String(localized: "dup_delete_auth_help")
        case .unavailable, .other: String(localized: "dup_delete_unavailable_help")
        }
    }
}
