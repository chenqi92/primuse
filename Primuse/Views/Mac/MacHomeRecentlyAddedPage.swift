#if os(macOS)
import SwiftUI
import PrimuseKit

/// Mac 首页「最近添加」的「查看全部」(UB):从曲库目录按页列出,顺序与成员同首页那一排
/// (`MacHomeRecentlyAddedQuery`,每首歌按自己的加入时间、「显示外部专辑」开关),歌曲模型在不在内存里都马上打开,
/// 首页快照不必留着全部专辑。只在还没读到过时显示加载(`MacHomeCollectionLoading`);读到过的,重读失败、打开专辑再回来都照旧摆着。
struct MacHomeRecentlyAddedPage: View {
    let includingExternalSongs: Bool
    /// 首页快照里的总张数:第一页行号到之前标题旁先显示它。
    let knownTotal: Int
    @Binding var showsExternalAlbums: Bool
    let onBack: () -> Void
    @Environment(MusicLibrary.self) private var library
    @State private var list: LibraryListModel<MacHomeRecentlyAddedQuery>?

    var body: some View {
        GeometryReader { proxy in
            if let list, hasRows(list) {
                grid(list, width: proxy.size.width - 2 * PMSpace.xxxl)
            } else {
                VStack(spacing: 0) {
                    header
                    MacHomeCollectionLoading()
                }
            }
        }
        .background(PMColor.bg.ignoresSafeArea())
        .navigationBarBackButtonHidden(true)
        .task(id: includingExternalSongs) { start() }
        .onDisappear { list?.deactivate() }
    }

    private var header: some View {
        MacHomeCollectionHeader(
            eyebrow: "library_title",
            title: LocalizedStringKey(HomeDiscoveryText.string("recent_albums")),
            detail: LibraryCountText.albums(shownTotal),
            onBack: onBack
        )
        .padding(.top, 24)
        .padding(.bottom, 18)
    }

    private func grid(_ list: LibraryListModel<MacHomeRecentlyAddedQuery>, width: CGFloat) -> some View {
        let tracks = MacCoverGridPolicy.recentlyAdded
        let columns = tracks.columnCount(width: width), side = tracks.cellWidth(width: width)
        let count = list.count
        return MacWindowedRows(
            rowCount: (count + columns - 1) / columns,
            rowHeight: side + MacHomeAlbumCard.captionHeight + tracks.spacing,
            bottomPadding: 112,
            overscan: 2,
            onRowsChange: { list.prefetch(visibleRange: $0.lowerBound * columns..<$0.upperBound * columns) }
        ) {
            header
        } row: { row in
            HStack(alignment: .top, spacing: tracks.spacing) {
                ForEach(min(row * columns, count)..<min((row + 1) * columns, count), id: \.self) { index in
                    card(list.item(at: index)).frame(width: side)
                }
            }
            .padding(.horizontal, PMSpace.xxxl)
        }
        .scrollIndicators(.never)
    }

    /// 一张专辑;那一页还没取到时是与封面同样大小的空白。
    @ViewBuilder
    private func card(_ album: Album?) -> some View {
        if let album {
            MacHomeDetailLink(album: album) {
                MacHomeAlbumCard(album: album)
            }
            .contextMenu { Toggle("home_show_preview_albums", isOn: $showsExternalAlbums) }
        } else {
            Color.clear.aspectRatio(1, contentMode: .fit)
        }
    }

    private func hasRows(_ list: LibraryListModel<MacHomeRecentlyAddedQuery>) -> Bool {
        list.count > 0 || (list.lastError == nil && !list.isLoading)
    }

    private var shownTotal: Int {
        guard let list, hasRows(list) else { return knownTotal }
        return list.count
    }

    /// 换了「显示外部专辑」就换一份列表,没换时接着用离开前那份。没有曲库目录时不建(页面显示加载)。
    private func start() {
        if let list, list.query.includingExternalSongs == includingExternalSongs {
            list.resumeFromPark()
            return
        }
        list?.deactivate()
        guard let host = library.catalogHost else {
            list = nil
            return
        }
        let model = LibraryListModel(
            query: MacHomeRecentlyAddedQuery(includingExternalSongs: includingExternalSongs),
            reader: host.reader, revisions: host.revisions
        )
        model.activate()
        list = model
    }
}

/// 首页「最近添加」的一张专辑卡(首页那一排与「查看全部」共用)。
struct MacHomeAlbumCard: View {
    /// 封面下的字有多高:标题、艺人、歌曲数各一行,哪种文字都一样。
    static let captionHeight: CGFloat = 67

    let album: Album

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AlbumArtworkView(album: album, cornerRadius: PMRadius.m)
                .aspectRatio(1, contentMode: .fit)
                .shadow(color: .black.opacity(0.22), radius: 8, y: 4)

            Text(album.displayTitle)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(PMColor.text)
                .lineLimit(1)
            if let artist = album.artistName {
                Text(artist)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }
            Text(LibraryCountText.songs(album.songCount))
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textFaint)
        }
    }
}

/// 首页「查看全部」那几页的页头:小标题、大标题、数目与返回键。
struct MacHomeCollectionHeader: View {
    let eyebrow: LocalizedStringKey
    let title: LocalizedStringKey
    let detail: String
    let onBack: () -> Void

    var body: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(eyebrow)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textMuted)
                HStack(alignment: .lastTextBaseline, spacing: 12) {
                    Text(title)
                        .font(.system(size: 32, weight: .bold))
                        .foregroundStyle(PMColor.text)
                    Text(verbatim: detail)
                        .font(.system(size: 12))
                        .foregroundStyle(PMColor.textFaint)
                }
            }
            Spacer(minLength: 16)
            MacNavigationBackButton(
                accessibilityIdentifier: "homeSectionInlineBack",
                action: onBack
            )
        }
        .padding(.horizontal, PMSpace.xxxl)
    }
}

struct MacHomeCollectionLoading: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, minHeight: 160)
    }
}
#endif
