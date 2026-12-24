import SwiftUI
import PrimuseKit

struct RecentlyDeletedView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @State private var configsTick: Int = 0
    @State private var showClearAllConfirmation = false
    @State private var pendingPurgePlan: RecentlyDeletedPurgePlan?
    @State private var clearAllFailureCount = 0
    @State private var isClearingAll = false

    private var purgePlan: RecentlyDeletedPurgePlan {
        let _ = configsTick
        return RecentlyDeletedPurgePlan(
            playlistIDs: Set(library.recentlyDeletedPlaylists.map(\.id)),
            smartPlaylistIDs: Set(library.recentlyDeletedSmartPlaylists.map(\.id)),
            sourceIDs: Set(sourcesStore.recentlyDeletedSources.map(\.id)),
            scraperConfigurationIDs: Set(
                ScraperConfigStore.shared.recentlyDeletedConfigs.map(\.id)
            )
        )
    }

    var body: some View {
        Form {
            playlistsSection
            smartPlaylistsSection
            hiddenMirrorPlaylistsSection
            locallyRemovedSongsSection
            sourcesSection
            scraperConfigsSection
        }
        #if os(macOS)
        .formStyle(.grouped)
        #else
        .navigationTitle("recently_deleted")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !purgePlan.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    if isClearingAll {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("clear_all", role: .destructive) {
                            pendingPurgePlan = purgePlan
                            showClearAllConfirmation = true
                        }
                        .settingsAnchor("deleted.clearAll")
                        .disabled(!sourcesStore.permanentDeletionInProgressIDs.isDisjoint(
                            with: purgePlan.sourceIDs
                        ))
                        // 挂在工具栏的按钮上，弹框从按钮长出来。
                        .confirmationDialog(
                            "recently_deleted_clear_all_confirm_title",
                            isPresented: $showClearAllConfirmation,
                            titleVisibility: .visible
                        ) {
                            Button("clear_all", role: .destructive) {
                                if let pendingPurgePlan {
                                    Task { await clearAll(pendingPurgePlan) }
                                }
                                pendingPurgePlan = nil
                            }
                            Button("cancel", role: .cancel) { pendingPurgePlan = nil }
                        } message: {
                            Text(verbatim: String(
                                format: String(localized: "recently_deleted_clear_all_confirm_message_format"),
                                pendingPurgePlan?.count ?? 0
                            ))
                        }
                    }
                }
            }
        }
        .alert(
            "recently_deleted_clear_all_failed_title",
            isPresented: Binding(
                get: { clearAllFailureCount > 0 },
                set: { if !$0 { clearAllFailureCount = 0 } }
            )
        ) {
            Button("ok", role: .cancel) {}
        } message: {
            Text(verbatim: String(
                format: String(localized: "recently_deleted_clear_all_failed_format"),
                clearAllFailureCount
            ))
        }
        .overlay {
            if library.recentlyDeletedPlaylists.isEmpty
                && library.recentlyDeletedSmartPlaylists.isEmpty
                && library.hiddenMirrorPlaylists.isEmpty
                && library.locallyRemovedSourceIDs.isEmpty
                && sourcesStore.recentlyDeletedSources.isEmpty
                && ScraperConfigStore.shared.recentlyDeletedConfigs.isEmpty {
                EmptyStateView(
                    titleKey: "recently_deleted_empty",
                    descriptionKey: "recently_deleted_empty_desc",
                    systemImage: "trash"
                )
                .pmFadeTransition()
            }
        }
    }

    @ViewBuilder
    private var hiddenMirrorPlaylistsSection: some View {
        let items = library.hiddenMirrorPlaylists
        if !items.isEmpty {
            Section {
                ForEach(items) { suppression in
                    hiddenMirrorRow(suppression)
                }
            } header: {
                SettingsInfoHeader("hidden_source_playlists") {
                    Text("hidden_source_playlists_desc")
                }
            }
            .settingsAnchor("deleted.hiddenPlaylists")
            .pmFadeTransition()
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var playlistsSection: some View {
        let items = library.recentlyDeletedPlaylists
        if !items.isEmpty {
            Section {
                ForEach(items) { playlist in
                    row(
                        title: playlist.name,
                        deletedAt: playlist.deletedAt,
                        systemImage: "music.note.list",
                        restore: {
                            pmWithAnimation(.list) { library.restorePlaylist(id: playlist.id) }
                        },
                        purge: {
                            pmWithAnimation(.list) { library.permanentlyDeletePlaylist(id: playlist.id) }
                        }
                    )
                }
            } header: {
                Text("recently_deleted_playlists")
            }
            .settingsAnchor("deleted.playlists")
            .pmFadeTransition()
        }
    }

    @ViewBuilder
    private var smartPlaylistsSection: some View {
        let items = library.recentlyDeletedSmartPlaylists
        if !items.isEmpty {
            Section {
                ForEach(items) { playlist in
                    row(
                        title: playlist.name,
                        deletedAt: playlist.deletedAt,
                        systemImage: "sparkles",
                        restore: {
                            pmWithAnimation(.list) { library.restoreSmartPlaylist(id: playlist.id) }
                        },
                        purge: {
                            pmWithAnimation(.list) { library.permanentlyDeleteSmartPlaylist(id: playlist.id) }
                        }
                    )
                }
            } header: {
                Text("recently_deleted_smart_playlists")
            }
            .settingsAnchor("deleted.smartPlaylists")
            .pmFadeTransition()
        }
    }

    /// 歌曲级的本机移除按来源聚合。逐首列在设置里没有意义, 真正要看明细和
    /// 逐首恢复的场景在来源页, 这里给的是"哪几个源还有东西可恢复"。
    @ViewBuilder
    private var locallyRemovedSongsSection: some View {
        let sourceIDs = library.locallyRemovedSourceIDs
        if !sourceIDs.isEmpty {
            Section {
                ForEach(sourcesStore.allSources.filter { sourceIDs.contains($0.id) }) { source in
                    NavigationLink {
                        SourceLocalRemovalsView(source: source)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: source.name)
                                Text(verbatim: String(
                                    format: String(localized: "local_removals_source_row_format"),
                                    library.locallyRemovedCount(forSourceID: source.id)
                                ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SourceTypeIcon(type: source.type, size: 22) {
                                Image(systemName: source.type.iconName)
                            }
                        }
                    }
                }
            } header: {
                SettingsInfoHeader("local_removals_title") {
                    Text("local_removals_footer")
                }
            }
            .settingsAnchor("deleted.localRemovals")
            .pmFadeTransition()
        }
    }

    @ViewBuilder
    private var sourcesSection: some View {
        let items = sourcesStore.recentlyDeletedSources
        if !items.isEmpty {
            Section {
                ForEach(items) { source in
                    let isDeleting = sourcesStore.permanentDeletionInProgressIDs.contains(source.id)
                    row(
                        title: source.name,
                        deletedAt: source.deletedAt,
                        systemImage: source.type.iconName,
                        sourceType: source.type,
                        statusMessage: sourcesStore.permanentDeletionFailureIDs.contains(source.id)
                            ? "\(String(localized: "status_unavailable")) · \(String(localized: "retry"))"
                            : nil,
                        isBusy: isDeleting,
                        restore: {
                            pmWithAnimation(.list) { AppServices.shared.restoreSource(id: source.id) }
                        },
                        // 彻底删除是异步的, 行的消失发生在 await 之后, 包在这里没有意义。
                        purge: {
                            Task { await sourcesStore.permanentlyDelete(id: source.id) }
                        }
                    )
                }
            } header: {
                Text("recently_deleted_sources")
            }
            .settingsAnchor("deleted.sources")
            .pmFadeTransition()
        }
    }

    @ViewBuilder
    private var scraperConfigsSection: some View {
        let _ = configsTick // re-evaluate when configsTick bumps
        let items = ScraperConfigStore.shared.recentlyDeletedConfigs
        if !items.isEmpty {
            Section {
                ForEach(items) { config in
                    row(
                        title: config.name,
                        deletedAt: config.deletedAt,
                        systemImage: "wand.and.stars",
                        restore: {
                            ScraperConfigStore.shared.restore(id: config.id)
                            pmWithAnimation(.list) { configsTick += 1 }
                        },
                        purge: {
                            ScraperConfigStore.shared.permanentlyDelete(id: config.id)
                            pmWithAnimation(.list) { configsTick += 1 }
                        }
                    )
                }
            } header: {
                Text("recently_deleted_scraper_configs")
            }
            .settingsAnchor("deleted.scraperConfigs")
            .pmFadeTransition()
        }
    }

    // MARK: - Row

    private func row(
        title: String,
        deletedAt: Date?,
        systemImage: String,
        sourceType: MusicSourceType? = nil,
        statusMessage: String? = nil,
        isBusy: Bool = false,
        restore: @escaping () -> Void,
        purge: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            // 删掉的音乐源用厂商图标认得出是哪家;没有厂商图标的照旧是灰色符号。
            SourceTypeIcon(type: sourceType, size: 24) {
                Image(systemName: systemImage).foregroundStyle(.secondary)
            }
            .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if let deletedAt {
                    Text(daysRemaining(from: deletedAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            // macOS 没法 swipe,inline 给两个按钮(恢复 / 彻底删除)。
            // iOS 维持 swipeActions,行内不再插按钮以免和滑动冲突。
            #if os(macOS)
            Button {
                restore()
            } label: {
                Label("restore", systemImage: "arrow.uturn.backward")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(Text("restore"))
            .disabled(isBusy)

            Button(role: .destructive) {
                purge()
            } label: {
                Label("delete_permanently", systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(Text("delete_permanently"))
            .disabled(isBusy)
            #endif
        }
        #if os(iOS)
        // 「来源」一节的彻底删除是异步的、不在动作里删行:不用 destructive(#475 那种集合视图断言闪退)。
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button { purge() } label: {
                Label("delete_permanently", systemImage: "trash.fill")
            }
            .tint(.red)
            .disabled(isBusy)
            Button { restore() } label: {
                Label("restore", systemImage: "arrow.uturn.backward")
            }
            .tint(.blue)
            .disabled(isBusy)
        }
        #endif
    }

    private func hiddenMirrorRow(_ suppression: MirrorPlaylistSuppression) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "eye.slash")
                .frame(width: 28)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(suppression.displayName)
                Text(suppression.hiddenAt, style: .date)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            #if os(macOS)
            Button {
                library.restoreHiddenMirrorPlaylist(suppression)
            } label: {
                Label("restore_hidden_playlist", systemImage: "eye")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(Text("restore_hidden_playlist"))
            #endif
        }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                library.restoreHiddenMirrorPlaylist(suppression)
            } label: {
                Label("restore_hidden_playlist", systemImage: "eye")
            }
            .tint(.blue)
        }
        #endif
    }

    private func daysRemaining(from deletedAt: Date) -> String {
        let days = RecoverableDeletionPolicy.daysRemaining(deletedAt: deletedAt)
        return String(format: NSLocalizedString("auto_remove_in_n_days", comment: ""), days)
    }

    @MainActor
    private func clearAll(_ plan: RecentlyDeletedPurgePlan) async {
        guard !plan.isEmpty, !isClearingAll else { return }
        isClearingAll = true
        defer { isClearingAll = false }

        pmWithAnimation(.list) {
            library.permanentlyDeletePlaylists(ids: plan.playlistIDs)
            library.permanentlyDeleteSmartPlaylists(ids: plan.smartPlaylistIDs)
        }
        let deletedConfigIDs = ScraperConfigStore.shared.permanentlyDelete(
            ids: plan.scraperConfigurationIDs
        )
        // 刮削配置那一段的消失由 configsTick 触发, 动画得挂在这一步上。
        pmWithAnimation(.list) { configsTick &+= 1 }
        let sourceResults = await sourcesStore.permanentlyDelete(ids: plan.sourceIDs)

        let failedSourceCount = sourceResults.values.filter {
            $0 != .deleted && $0 != .sourceNotFound
        }.count
        let failedPlaylistCount = library.recentlyDeletedPlaylists.filter {
            plan.playlistIDs.contains($0.id)
        }.count
        let failedSmartPlaylistCount = library.recentlyDeletedSmartPlaylists.filter {
            plan.smartPlaylistIDs.contains($0.id)
        }.count
        let failedConfigCount = plan.scraperConfigurationIDs
            .subtracting(deletedConfigIDs)
            .count
        clearAllFailureCount = failedSourceCount
            + failedPlaylistCount
            + failedSmartPlaylistCount
            + failedConfigCount
    }
}
