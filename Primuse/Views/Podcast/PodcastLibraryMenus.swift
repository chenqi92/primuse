import PrimuseKit
import SwiftUI

struct PodcastShareMenu: View {
    let navigation: PodcastNavigationModel
    #if os(macOS)
    /// 见 `ListeningShareMenu.macHeaderLabel`。
    var macHeaderLabel = false
    #endif
    var body: some View {
        #if os(macOS)
        ListeningShareMenu(scope: .podcasts, selection: navigation.libraryShareSelection, macHeaderLabel: macHeaderLabel)
        #else
        ListeningShareMenu(scope: .podcasts, selection: navigation.libraryShareSelection)
        #endif
    }
}

extension PodcastNavigationModel {
    /// 「分享与导入」里分享出去的节目：多选时是选中的几档，平时是全部订阅。
    var libraryShareSelection: ListeningShareSelection {
        .init(
            title: ListeningShareText.string("podcasts"),
            podcasts: organizer.isSelecting ? organizer.selectedShows : PodcastStore.shared.shows
        )
    }
}

/// 「…」:刷新、收听历史、选择、导出、调整区块、设置。工具栏与极简页头共用。
struct PodcastMoreMenu: View {
    let navigation: PodcastNavigationModel
    let library: MusicLibrary
    var systemImage = "ellipsis.circle"

    private var store: PodcastStore { PodcastStore.shared }

    var body: some View {
        Menu { items } label: { Label("more", systemImage: systemImage) }
            .accessibilityIdentifier("podcast.more")
    }

    @ViewBuilder
    var items: some View {
        Button { Task { await store.refreshAll() } } label: {
            Label("podcast_refresh_all", systemImage: "arrow.clockwise")
        }
        .disabled(store.shows.isEmpty || store.isRefreshingAll)
        Button {
            navigation.pushedListeningHistory = true
        } label: {
            Label("podcast_listening_history", systemImage: "clock.arrow.circlepath")
        }
        .accessibilityIdentifier("podcast.history")
        if !store.shows.isEmpty {
            // 选几档一起归进文件夹、贴标签或退订。
            Button { navigation.organizer.beginSelecting() } label: {
                Label("batch_select", systemImage: "checkmark.circle")
            }
            .accessibilityIdentifier("podcast.select")
            ShareLink(item: PodcastOPMLDocument(), preview: SharePreview(String(localized: "podcast_export_opml"))) {
                Label("podcast_export_opml", systemImage: "square.and.arrow.up")
            }
        }
        Divider()
        PodcastSectionsEditorButton(navigation: navigation, library: library)
        Button {
            navigation.showsSettings = true
        } label: {
            Label("podcast_settings", systemImage: "gearshape")
        }
    }
}

/// 「…」菜单里的几项:刷新、收听历史、按地址添加、导入导出、设置。页内的操作条和 Mac 播客页共用。
struct PodcastActionsMenuItems: View {
    let navigation: PodcastNavigationModel
    let library: MusicLibrary

    private var store: PodcastStore { PodcastStore.shared }
    private var availability: PodcastAvailabilityService { PodcastAvailabilityService.shared }

    var body: some View {
        Button { Task { await store.refreshAll() } } label: {
            Label("podcast_refresh_all", systemImage: "arrow.clockwise")
        }
        .disabled(store.shows.isEmpty || store.isRefreshingAll)
        Button {
            navigation.pushedListeningHistory = true
        } label: {
            Label("podcast_listening_history", systemImage: "clock.arrow.circlepath")
        }
        .accessibilityIdentifier("podcast.history")
        if availability.allowsCustomFeeds {
            Button {
                navigation.showsAddFeed = true
            } label: {
                Label("podcast_add_by_url", systemImage: "link")
            }
            Button {
                navigation.showsOPMLImporter = true
            } label: {
                Label("podcast_import_opml", systemImage: "square.and.arrow.down")
            }
        }
        if !store.shows.isEmpty {
            ShareLink(item: PodcastOPMLDocument(), preview: SharePreview(String(localized: "podcast_export_opml"))) {
                Label("podcast_export_opml", systemImage: "square.and.arrow.up")
            }
        }
        Divider()
        PodcastSectionsEditorButton(navigation: navigation, library: library)
        Button {
            navigation.showsSettings = true
        } label: {
            Label("podcast_settings", systemImage: "gearshape")
        }
    }
}
