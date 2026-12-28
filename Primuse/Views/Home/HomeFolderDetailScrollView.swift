#if !os(macOS)
import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 具体来源或子目录页(`nodeID != nil`)在 iOS / iPadOS 上的无缝分窗滚动内容。
///
/// 子目录与歌曲共用一个滚动视图,各自只挂载视口附近的行。
/// 子目录区的总高度包含离屏行,以便定位歌曲时直接计算整页偏移。
struct HomeFolderDetailScrollView<ChildMenu: View, PinButton: View>: View {
    let nodeID: LibraryFolderNodeID
    let order: HomeFolderSongOrder
    let songList: HomeFolderSongList
    let songLocation: SongListLocation
    @ViewBuilder let childContextMenu: (LibraryFolderNode) -> ChildMenu
    @ViewBuilder let pinButton: (LibraryFolderNodeID) -> PinButton

    @Environment(HomeDiscoveryModel.self) private var model
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.songRowStyle) private var rowStyle
    #if os(iOS)
    @Environment(\.appNavigationMode) private var appNavigationMode
    #endif

    @State private var scrollPosition = ScrollPosition()
    @State private var firstVisibleRow = 0
    @State private var firstVisibleFolder = 0
    @State private var sortedFolders: SortedFolders?
    @ScaledMetric(relativeTo: .body) private var folderTextHeight: CGFloat = 60
    @State private var headerHeight: CGFloat = 0
    @State private var usableViewportHeight: CGFloat = 0
    @State private var folderSearchText = ""
    @State private var folderSearchResults = LibraryFolderSearchResults()

    private var activeFolderSearchQuery: String {
        folderSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var rowHeight: CGFloat {
        rowStyle.artworkSize + 16
    }

    private var bottomPadding: CGFloat {
        #if os(iOS)
        appNavigationMode == .minimal ? 16 : 112
        #else
        112
        #endif
    }

    private struct ScrollMetrics: Equatable {
        let firstVisibleRow: Int
        let firstVisibleFolder: Int
        let usableViewportHeight: Int
    }

    private struct FolderSortKey: Equatable {
        let nodeID: LibraryFolderNodeID
        let index: ObjectIdentifier
        let order: HomeFolderSongOrder
    }

    private struct SortedFolders {
        let key: FolderSortKey
        let ids: [LibraryFolderNodeID]
    }

    private struct LocationTrigger: Equatable {
        let request: SongLibraryLocationRequest?
        let songCount: Int
        let headerHeight: Int
        let usableViewportHeight: Int
    }

    var body: some View {
        let index = model.index
        let sortKey = order.sortsFolderNames ? index.map {
            FolderSortKey(nodeID: nodeID, index: ObjectIdentifier($0), order: order)
        } : nil
        let folderIDs = childIDs(in: index, sortKey: sortKey)
        let folderHeight = max(60, folderTextHeight + 20)
        let folders = HomeFolderRowWindow(
            count: folderIDs.count, firstVisible: firstVisibleFolder,
            viewportHeight: usableViewportHeight, rowHeight: folderHeight
        )
        let ids = songList.ids(for: nodeID)
        let currentRowHeight = rowHeight
        let window = SongListScrollWindow.range(
            totalCount: ids.count,
            firstVisibleRow: firstVisibleRow,
            viewportHeight: Double(usableViewportHeight > 0 ? usableViewportHeight : 720),
            rowHeight: Double(currentRowHeight)
        )

        Group {
            if !activeFolderSearchQuery.isEmpty {
                HomeFolderSearchResultsView(results: folderSearchResults, bottomPadding: bottomPadding)
            } else {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                headerContent(folderIDs, window: folders, hasSongs: !ids.isEmpty)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        guard abs(headerHeight - height) > 0.5 else { return }
                        headerHeight = height
                    }

                if !ids.isEmpty {
                    Color.clear
                        .frame(height: CGFloat(window.lowerBound) * currentRowHeight)
                        .accessibilityHidden(true)

                    ForEach(window, id: \.self) { index in
                        let songID = ids[index]
                        HomeFolderDetailSongRow(
                            index: index,
                            songID: songID,
                            totalCount: ids.count,
                            rowHeight: currentRowHeight,
                            songList: songList,
                            onPlay: {
                                HomeDiscoveryPlayback.play(
                                    ids: ids,
                                    startingAt: songID,
                                    startingOffset: index,
                                    library: library,
                                    player: player
                                )
                            }
                        )
                        .songLocationRow(songID, assignsScrollID: false)
                        .id(songID)
                    }

                    Color.clear
                        .frame(height: CGFloat(ids.count - window.upperBound) * currentRowHeight)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, bottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.songListLocation, songLocation)
        .scrollPosition($scrollPosition)
        .onScrollPhaseChange { _, phase in
            if phase == .tracking || phase == .interacting {
                songLocation.cancel()
            }
        }
        .onScrollGeometryChange(for: ScrollMetrics.self) { scroll in
            let topOffset = max(0, scroll.contentOffset.y + scroll.contentInsets.top)
            let songsOffset = max(0, topOffset - headerHeight)
            let row = Int(songsOffset / max(1, currentRowHeight))
            let folder = min(folderIDs.count, Int(topOffset / folderHeight))
            let usable = max(0, scroll.containerSize.height - scroll.contentInsets.top - scroll.contentInsets.bottom)
            return ScrollMetrics(
                firstVisibleRow: row / SongListScrollWindow.rowStride * SongListScrollWindow.rowStride,
                firstVisibleFolder: folder / SongListScrollWindow.rowStride * SongListScrollWindow.rowStride,
                usableViewportHeight: Int(usable.rounded())
            )
        } action: { _, metrics in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if firstVisibleRow != metrics.firstVisibleRow {
                    firstVisibleRow = metrics.firstVisibleRow
                }
                if firstVisibleFolder != metrics.firstVisibleFolder {
                    firstVisibleFolder = metrics.firstVisibleFolder
                }
                let nextViewport = CGFloat(metrics.usableViewportHeight)
                if usableViewportHeight != nextViewport {
                    usableViewportHeight = nextViewport
                }
            }
        }
            }
        }
        #if os(iOS)
        .libraryPageFind(text: $folderSearchText, prompt: "folder_search_placeholder")
        #endif
        .task(id: "\(nodeID.sourceID)|\(nodeID.normalizedRelativePath)|\(activeFolderSearchQuery)") {
            let query = activeFolderSearchQuery
            guard !query.isEmpty else {
                folderSearchResults = LibraryFolderSearchResults()
                return
            }
            if let reader = library.readableCatalogReader {
                let sourceID = nodeID.sourceID
                let initialDirectory = nodeID.normalizedRelativePath
                var found = (try? await reader.read {
                    try $0.searchSongsInFolder(
                        sourceID: sourceID,
                        directory: initialDirectory,
                        query: query
                    )
                }) ?? LibraryFolderSearchResults()
                if found.isEmpty, let firstID = songList.ids(for: nodeID).first,
                   let firstSong = songList.song(at: 0, id: firstID, library: library) {
                    let resolvedDir = AlbumArtistInferencePolicy.directory(ofPath: firstSong.filePath)
                    if resolvedDir != initialDirectory {
                        found = (try? await reader.read {
                            try $0.searchSongsInFolder(
                                sourceID: sourceID,
                                directory: resolvedDir,
                                query: query
                            )
                        }) ?? LibraryFolderSearchResults()
                    }
                }
                guard !Task.isCancelled else { return }
                folderSearchResults = found
            }
        }
        .onChange(of: window, initial: true) { _, activeWindow in
            guard !activeWindow.isEmpty else { return }
            songList.rows?.prefetch(visibleRange: activeWindow)
        }
        .task(id: sortKey) {
            guard let index, let sortKey, folderIDs.count > 1 else {
                sortedFolders = nil
                return
            }
            guard sortedFolders?.key != sortKey else { return }
            let result = await Task.detached(priority: .userInitiated) {
                let nodes = LibraryFolderBrowsePolicy.displayedChildren(in: index, of: sortKey.nodeID)
                return LibraryFolderBrowsePolicy.sortedNodes(nodes, order: sortKey.order).map(\.id)
            }.value
            guard !Task.isCancelled, model.index === index else { return }
            sortedFolders = SortedFolders(key: sortKey, ids: result)
        }
        .task(id: LocationTrigger(
            request: songLocation.request,
            songCount: ids.count,
            headerHeight: Int(headerHeight.rounded()),
            usableViewportHeight: Int(usableViewportHeight.rounded())
        )) {
            guard let request = songLocation.request,
                  songLocation.needsScroll,
                  !ids.isEmpty,
                  headerHeight > 0,
                  usableViewportHeight > 0,
                  let offset = ids.firstIndex(of: request.songID) else { return }
            let targetRow = offset / SongListScrollWindow.rowStride * SongListScrollWindow.rowStride
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                firstVisibleRow = targetRow
            }
            songList.prefetch(at: offset)
            await Task.yield()
            guard !Task.isCancelled,
                  songLocation.request?.id == request.id,
                  songLocation.needsScroll else { return }
            let rowTop = headerHeight + CGFloat(offset) * currentRowHeight
            let targetY = max(0, rowTop - max(0, (usableViewportHeight - currentRowHeight) / 2))
            scrollPosition.scrollTo(y: targetY)
        }
        #if os(iOS)
        .pmExtendsUnderVerticalBar()
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        #endif
    }

    private func childIDs(in index: LibraryFolderIndex?, sortKey: FolderSortKey?) -> [LibraryFolderNodeID] {
        guard let index else { return [] }
        if let sortedFolders, sortedFolders.key == sortKey { return sortedFolders.ids }
        return LibraryFolderBrowsePolicy.displayedChildIDs(in: index, of: nodeID)
    }

    private func headerContent(
        _ ids: [LibraryFolderNodeID], window: HomeFolderRowWindow, hasSongs: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !ids.isEmpty {
                sectionHeader(Text(verbatim: HomeDiscoveryText.string("folders")), isFirst: true)
                Color.clear.frame(height: window.leadingHeight).accessibilityHidden(true)
                ForEach(Array(ids[window.range].enumerated()), id: \.element) { offset, id in
                    if let child = model.index?.node(withID: id) {
                        childFolderRow(child, index: window.range.lowerBound + offset, count: ids.count)
                            .frame(height: window.fixedHeight)
                    }
                }
                Color.clear.frame(height: window.trailingHeight).accessibilityHidden(true)
            }
            if hasSongs {
                sectionHeader(Text("tab_songs"), isFirst: ids.isEmpty)
            }
        }
        .padding(.top, 8)
    }

    private func sectionHeader(_ title: Text, isFirst: Bool) -> some View {
        title
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 16)
            .padding(.top, isFirst ? 8 : 24)
            .padding(.bottom, 7)
            .accessibilityAddTraits(.isHeader)
    }

    private func childFolderRow(_ child: LibraryFolderNode, index: Int, count: Int) -> some View {
        HStack(spacing: 8) {
            NavigationLink {
                HomeFolderBrowser(nodeID: child.id)
                    .environment(model)
            } label: {
                HStack(spacing: 12) {
                    HomeFolderChildLabel(node: child)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                childContextMenu(child)
            }

            pinButton(child.id)

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .overlay(alignment: .bottom) {
            if index < count - 1 {
                Divider()
                    .padding(.leading, 72)
            }
        }
        .background {
            HomeFolderGroupedRowBackground(index: index, count: count)
        }
    }
}

/// 小目录随标题换行自适应。大目录为离屏行预留相同高度，换窗时下方歌曲的起点保持不动。
struct HomeFolderRowWindow {
    let range: Range<Int>
    let fixedHeight: CGFloat?
    let leadingHeight: CGFloat
    let trailingHeight: CGFloat

    init(count: Int, firstVisible: Int, viewportHeight: CGFloat, rowHeight: CGFloat) {
        let window = SongListScrollWindow.range(
            totalCount: count, firstVisibleRow: firstVisible,
            viewportHeight: Double(viewportHeight), rowHeight: Double(rowHeight)
        )
        range = window
        fixedHeight = window.count < count ? rowHeight : nil
        leadingHeight = CGFloat(window.lowerBound) * rowHeight
        trailingHeight = CGFloat(count - window.upperBound) * rowHeight
    }
}

private struct HomeFolderDetailSongRow: View {
    let index: Int
    let songID: String
    let totalCount: Int
    let rowHeight: CGFloat
    let songList: HomeFolderSongList
    let onPlay: () -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.songRowStyle) private var rowStyle

    var body: some View {
        let resolvedSong = songList.song(at: index, id: songID, library: library)

        Group {
            if let song = resolvedSong {
                HStack(spacing: 0) {
                    SongRowView(
                        song: song,
                        isPlaying: player.currentSong?.id == song.id,
                        trackNumber: index + 1,
                        largestTrackNumber: totalCount
                    )
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: onPlay)
            } else {
                let _ = songList.rows?.materializedGeneration
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
        }
        .frame(height: rowHeight)
        .overlay(alignment: .bottom) {
            if index < totalCount - 1 {
                Divider()
                    .padding(.leading, rowStyle.separatorLeadingInset)
            }
        }
        .background {
            HomeFolderGroupedRowBackground(index: index, count: totalCount)
        }
    }
}

private struct HomeFolderGroupedRowBackground: View {
    let index: Int
    let count: Int

    private static let cornerRadius: CGFloat = 12

    private var topRadius: CGFloat { index == 0 ? Self.cornerRadius : 0 }
    private var bottomRadius: CGFloat { index == count - 1 ? Self.cornerRadius : 0 }

    var body: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
        #if os(iOS)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
        #else
        .fill(.background)
        #endif
    }
}
#endif
