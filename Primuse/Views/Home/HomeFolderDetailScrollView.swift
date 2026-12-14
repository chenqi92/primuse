#if !os(macOS)
import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 具体来源或子目录页(`nodeID != nil`)在 iOS / iPadOS 上的无缝分窗滚动内容。
///
/// 取代原先 `SwiftUI.List` 截断前 300 首再靠底部「查看全部」推入二级页面的做法:
/// 上方展示子目录,下方通过 `SongListScrollWindow` 只挂载当前视口附近的歌曲行,
/// 避免 `LazyVStack` 在数千至数十万首目录中累积离屏视图引发 `LibraryListModel` 分页缓存抖动。
struct HomeFolderDetailScrollView<ChildMenu: View, PinButton: View>: View {
    let nodeID: LibraryFolderNodeID
    let children: [LibraryFolderNode]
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
    @State private var headerHeight: CGFloat = 0
    @State private var usableViewportHeight: CGFloat = 0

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
        let usableViewportHeight: Int
    }

    private struct LocationTrigger: Equatable {
        let request: SongLibraryLocationRequest?
        let songCount: Int
        let headerHeight: Int
        let usableViewportHeight: Int
    }

    var body: some View {
        let ids = songList.ids(for: nodeID)
        let currentRowHeight = rowHeight
        let window = SongListScrollWindow.range(
            totalCount: ids.count,
            firstVisibleRow: firstVisibleRow,
            viewportHeight: Double(usableViewportHeight > 0 ? usableViewportHeight : 720),
            rowHeight: Double(currentRowHeight)
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                headerContent(hasSongs: !ids.isEmpty)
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
            .padding(.horizontal, 16)
            .padding(.bottom, bottomPadding)
        }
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
            let usable = max(0, scroll.containerSize.height - scroll.contentInsets.top - scroll.contentInsets.bottom)
            return ScrollMetrics(
                firstVisibleRow: row / SongListScrollWindow.rowStride * SongListScrollWindow.rowStride,
                usableViewportHeight: Int(usable.rounded())
            )
        } action: { _, metrics in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if firstVisibleRow != metrics.firstVisibleRow {
                    firstVisibleRow = metrics.firstVisibleRow
                }
                let nextViewport = CGFloat(metrics.usableViewportHeight)
                if usableViewportHeight != nextViewport {
                    usableViewportHeight = nextViewport
                }
            }
        }
        .onChange(of: window, initial: true) { _, activeWindow in
            guard !activeWindow.isEmpty else { return }
            songList.rows?.prefetch(visibleRange: activeWindow)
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

    @ViewBuilder
    private func headerContent(hasSongs: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !children.isEmpty {
                sectionHeader(Text(verbatim: HomeDiscoveryText.string("folders")), isFirst: true)
                ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                    childFolderRow(child, index: index, count: children.count)
                }
            }
            if hasSongs {
                sectionHeader(Text("tab_songs"), isFirst: children.isEmpty)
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
        VStack(spacing: 0) {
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
