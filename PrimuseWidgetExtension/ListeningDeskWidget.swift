import SwiftUI
import WidgetKit
import AppIntents
import PrimuseKit

/// One of the desk's two tiles: what it shows and what a tap plays.
struct ListeningDeskTile {
    enum Action {
        case listening(id: String, kind: ListeningWidgetKind)
        case book(id: String)
        case album(key: String)
    }

    let content: PrimuseListeningDeskTileContent
    var title: String?
    var coverImageName: String?
    var action: Action?
    /// 这一格放的正是在播的那个台 / 那一集 / 那本书: 跟电台、播客小组件一样标出来,
    /// 点了台是停, 单集和书是暂停。
    var isPlaying = false
}

struct ListeningDeskEntry: TimelineEntry {
    let date: Date
    let state: PlaybackState?
    let albums: [RecentAlbumEntry]
    let leading: ListeningDeskTile
    let trailing: ListeningDeskTile
    /// 电台的上一首 / 下一首是切台, 跟 App 一样只有一个台时不出这两个键。
    var canSwitchStation = false
}

struct ListeningDeskProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ListeningDeskEntry {
        Self.preview(for: PrimuseListeningDeskConfigurationIntent())
    }

    func snapshot(for configuration: PrimuseListeningDeskConfigurationIntent, in context: Context) async -> ListeningDeskEntry {
        context.isPreview ? Self.preview(for: configuration) : Self.current(for: configuration)
    }

    func timeline(for configuration: PrimuseListeningDeskConfigurationIntent, in context: Context) async -> Timeline<ListeningDeskEntry> {
        let entry = Self.current(for: configuration)
        let next = WidgetSettings.nextRefreshDate(from: entry.date)
        return Timeline(entries: [entry], policy: next.map(TimelineReloadPolicy.after) ?? .never)
    }

    private static func current(for configuration: PrimuseListeningDeskConfigurationIntent) -> ListeningDeskEntry {
        let leading = configuration.leading
        let trailing = configuration.trailing
        guard WidgetSettings.syncEnabled() else {
            return .init(date: Date(), state: nil, albums: [],
                         leading: .init(content: leading), trailing: .init(content: trailing))
        }
        let scope = WidgetSettings.sharedDataScope()
        var state = WidgetSettings.widgetEnabled(PrimuseConstants.widgetNowPlayingEnabledKey) ? PlaybackState.load() : nil
        if !scope.includesCover { state?.coverImageName = nil }
        if !scope.includesProgress { state?.duration = 0; state?.currentTime = 0 }
        let albums = (WidgetSettings.widgetEnabled(PrimuseConstants.widgetRecentAlbumsEnabledKey) ? RecentAlbumsStore.load() : [])
            .map { scope.includesCover ? $0 : $0.withoutCover() }
        let radioItems = ListeningWidgetKind.radio.load()?.items
        let podcastItems = (leading == .podcast || trailing == .podcast)
            ? ListeningWidgetKind.podcast.load()?.items
            : nil
        let spokenWordBooks = (leading == .audiobook || trailing == .audiobook)
            ? SpokenWordShelfSnapshot.load()?.books
            : nil
        return .init(
            date: Date(),
            state: state,
            albums: albums,
            leading: tile(
                leading, index: 0, albums: albums, scope: scope, state: state,
                podcastItems: podcastItems, radioItems: radioItems, spokenWordBooks: spokenWordBooks
            ),
            trailing: tile(
                trailing, index: leading == trailing ? 1 : 0, albums: albums, scope: scope, state: state,
                podcastItems: podcastItems, radioItems: radioItems, spokenWordBooks: spokenWordBooks
            ),
            canSwitchStation: (radioItems?.count ?? 0) > 1
        )
    }

    /// The `index`-th item of a kind. Both tiles set to the same kind show its
    /// first two items rather than the same one twice.
    private static func tile(_ content: PrimuseListeningDeskTileContent, index: Int,
                             albums: [RecentAlbumEntry], scope: WidgetSharedDataScope,
                             state: PlaybackState?,
                             podcastItems: [ListeningWidgetSnapshot.Item]?,
                             radioItems: [ListeningWidgetSnapshot.Item]?,
                             spokenWordBooks: [SpokenWordShelfSnapshot.Book]?) -> ListeningDeskTile {
        switch content {
        case .podcast, .radio:
            let kind: ListeningWidgetKind = content == .podcast ? .podcast : .radio
            let items = content == .podcast ? podcastItems : radioItems
            guard let items, items.indices.contains(index) else { return .init(content: content) }
            let item = items[index]
            return .init(content: content, title: item.title, coverImageName: item.coverImageName,
                         action: .listening(id: item.id, kind: kind),
                         isPlaying: kind.playingItemID(in: state) == item.id)
        case .music:
            // Books and podcast shows are recorded as albums too; this tile is music.
            let music = albums.filter { $0.listeningSpace == .music }
            guard music.indices.contains(index) else { return .init(content: content) }
            let album = music[index]
            return .init(content: content, title: album.title, coverImageName: album.coverImageName,
                         action: .album(key: album.id))
        case .audiobook:
            guard let books = spokenWordBooks, books.indices.contains(index) else {
                return .init(content: content)
            }
            let book = books[index]
            return .init(content: content, title: book.title,
                         coverImageName: scope.includesCover ? book.coverImageName : nil,
                         action: .book(id: book.id),
                         isPlaying: state?.playingSpokenWordBookID == book.id)
        }
    }

    private static func preview(for configuration: PrimuseListeningDeskConfigurationIntent) -> ListeningDeskEntry {
        let leading = configuration.leading
        let trailing = configuration.trailing
        return .init(date: Date(), state: PlaybackState(currentSongID: "preview", songTitle: "Beautiful Boy",
                                                        artistName: "John Lennon", albumTitle: "Double Fantasy", fileFormat: "FLAC",
                                                        coverArtData: nil, coverImageName: nil, isPlaying: true,
                                                        currentTime: 88, duration: 248, queueSongIDs: []),
                     albums: [.init(id: "1", title: "Kind of Blue", artistName: "Miles Davis", coverImageName: nil),
                              .init(id: "2", title: "Rumours", artistName: "Fleetwood Mac", coverImageName: nil)],
                     leading: previewTile(leading, index: 0),
                     trailing: previewTile(trailing, index: leading == trailing ? 1 : 0),
                     canSwitchStation: true)
    }

    private static func previewTile(_ content: PrimuseListeningDeskTileContent, index: Int) -> ListeningDeskTile {
        let titles: [String]
        switch content {
        case .podcast: titles = ["The Art of Listening", "A Little Curiosity"]
        case .radio: titles = ["Jazz Radio", "Classical"]
        case .music: titles = ["Kind of Blue", "Rumours"]
        case .audiobook: titles = ["Pride and Prejudice", "The Odyssey"]
        }
        return .init(content: content, title: titles[min(index, titles.count - 1)])
    }
}

struct ListeningDeskWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "ListeningDeskWidget", intent: PrimuseListeningDeskConfigurationIntent.self,
                               provider: ListeningDeskProvider()) { entry in
            ListeningDeskView(entry: entry)
        }
        .configurationDisplayName(PMString("ext.widget.desk.title"))
        .description(PMString("ext.widget.desk.description"))
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

extension PrimuseListeningDeskTileContent {
    var space: ListeningSpace {
        switch self {
        case .podcast: .podcast
        case .radio: .radio
        case .music: .music
        case .audiobook: .spokenWord
        }
    }

    /// 和 App 首页顶部切换里那一类同一个图标。
    var symbol: String { space.systemImage }

    var label: String {
        switch self {
        case .podcast: PMString("ext.widget.podcast.title")
        case .radio: PMString("ext.widget.radio.title")
        case .music: PMString("ext.widget.desk.music")
        case .audiobook: PMString("ext.widget.desk.audiobook")
        }
    }

    /// The app's hue for each way of listening (`ListeningSpace.fixedTint`);
    /// music follows the brand accent.
    var tint: Color { WidgetDesign.tint(for: space) }

    /// A playing station stops; an episode or a book pauses. The key is the
    /// neutral glass one (#320); only the playing dot keeps the radio red.
    var playingSymbol: String { self == .radio ? "stop.fill" : "pause.fill" }
    var playingAccessibilityKey: String { self == .radio ? "widget_desk_stop" : "ext.control.pause" }
}

struct ListeningDeskView: View {
    let entry: ListeningDeskEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var large: Bool { family == .systemLarge }

    var body: some View {
        WidgetCanvas(padding: 16) {
            GeometryReader { geometry in
                let spacing: CGFloat = large ? 14 : 10
                // 两格目的地: 大号 62 + 上下 10 的内边距, 中号 22 + 20; 大号底下再有一排最近专辑(38 + 3)。
                // 余下的才是上面那块(主角)的高度: iPad mini 中号只剩 57pt、4.7 寸 iPhone 64, 封面原来固定 74,
                // 现在按这块的高度取。
                let tilesHeight: CGFloat = large ? 82 : 42
                // 最近专辑那排 38 + 上 3, 再给转了 ±5° 的封面伸出来的角留 2。
                let albumsHeight: CGFloat = large && !entry.albums.isEmpty ? 43 + spacing : 0
                let heroWithoutHeader: CGFloat = geometry.size.height - tilesHeight - albumsHeight - spacing
                // 大号的标题一行约 22pt: 带上它主角那块就放不下 118 的封面时(iPad mini 大号只剩约 86、
                // 4.7 寸 iPhone 约 105), 先省掉标题。
                let showsHeader = large && heroWithoutHeader - 22 - spacing >= 118
                VStack(alignment: .leading, spacing: spacing) {
                    if showsHeader { header }
                    // 主角那块吃掉其余几行剩下的高度, 封面按量到的高度取。原来按估算的各行高度扣出一个定高,
                    // iPhone 15 Pro Max 大号上正好用满, 实际排出来多一两点, 最近播放那排就被挤出底边裁掉(#345)。
                    GeometryReader { proxy in
                        hero(height: proxy.size.height)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    HStack(spacing: 10) {
                        destination(entry.leading)
                        destination(entry.trailing)
                    }
                    if large, !entry.albums.isEmpty {
                        recentAlbums
                            .padding(.bottom, 2)
                    }
                }
                .widgetBounds(geometry.size)
            }
        }
        .widgetURL(URL(string: "primuse://"))
    }

    private var header: some View {
        HStack {
            Text(PMString("ext.widget.desk.title"))
                .font(.system(size: 18, weight: .bold, design: .rounded))
            Spacer()
            Image(systemName: "hifispeaker.2").foregroundStyle(WidgetDesign.brandTint).widgetAccentable()
        }
    }

    /// 正在放的那一条; 没有时主角那块写「尚未播放」。
    private var playingState: PlaybackState? {
        guard let state = entry.state, state.currentSongID != nil else { return nil }
        return state
    }

    /// 有声书和播客的进度挪到封面右边那一栏(#320): 在封面底下横一长条看着别扭, 音乐照旧横在整排底下。
    private func showsProgressBesideCover(_ state: PlaybackState) -> Bool {
        state.listeningSpace == .spokenWord || state.listeningSpace == .podcast
    }

    private func playbackProgress(_ state: PlaybackState) -> PlaybackProgress {
        .init(state: state, elapsed: state.currentTime, referenceDate: state.updatedAt ?? entry.date)
    }

    private func hero(height: CGFloat) -> some View {
        let largestSide: CGFloat = large ? 118 : 74
        let side: CGFloat = min(largestSide, height)
        return HStack(spacing: large ? 18 : 12) {
            Group {
                if let state = playingState {
                    WidgetPlaybackArtwork(state: state)
                } else {
                    WidgetRecordSleeve(coverImageName: nil)
                }
            }
            .frame(width: side, height: side)
            heroText
                .frame(maxWidth: .infinity, alignment: .leading)
                // 大号右栏和封面一样高: 眉题顶着封面上沿, 底下那排按键压到封面下沿(#336)。
                .frame(height: large ? side : nil, alignment: .top)
            if !large, let state = playingState {
                WidgetPlaybackButton(state: state)
            }
        }
        .overlay(alignment: .bottom) {
            if large, let state = playingState, state.duration > 0, !showsProgressBesideCover(state) {
                ProgressLine(progress: playbackProgress(state))
                    .offset(y: 7)
            }
        }
    }

    /// 封面右边那一栏。大号歌名两行连眉题、歌手、播放键约 130pt(有声书和播客多一条进度约 140), 中号约 71;
    /// 主角那块矮的时候(iPad mini、4.7 寸 iPhone)歌名先收成一行, 还不够再省掉「正在播放」那行眉题。
    @ViewBuilder private var heroText: some View {
        if let state = playingState {
            ViewThatFits(in: .vertical) {
                // 有声书和播客的名字只占一行, 放不下写省略号(#336): 章节名有长有短, 折成两行时
                // 下面的进度和按键跟着上下跳。
                if !showsProgressBesideCover(state) {
                    nowPlayingText(state, titleLines: 2, showsStatus: true)
                }
                nowPlayingText(state, titleLines: 1, showsStatus: true)
                nowPlayingText(state, titleLines: 1, showsStatus: false)
            }
        } else {
            ViewThatFits(in: .vertical) {
                emptyText(titleLines: 2)
                emptyText(titleLines: 1)
            }
        }
    }

    private func nowPlayingText(_ state: PlaybackState, titleLines: Int, showsStatus: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: large ? 7 : 4) {
                if showsStatus {
                    Text(PMString(state.isPlaying ? "ext.widget.nowPlaying.playing" : "ext.widget.nowPlaying.paused"))
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                }
                Text(state.songTitle ?? PMString("ext.widget.unknownSong"))
                    .font(.system(size: large ? 20 : 16, weight: .bold))
                    .lineLimit(titleLines).minimumScaleFactor(0.88)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: state.currentSongID)
                Text(state.spokenWord?.bookTitle ?? state.artistName ?? PMString("ext.widget.unknownArtist"))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                if large, showsProgressBesideCover(state), state.duration > 0 {
                    ProgressLine(progress: playbackProgress(state))
                }
            }
            if large {
                // 按键压到右栏底边(和封面下沿齐), 和上面至少隔开原来那一格 7。
                Spacer(minLength: 7)
                transport(state)
            }
        }
    }

    private func emptyText(titleLines: Int) -> some View {
        VStack(alignment: .leading, spacing: large ? 7 : 4) {
            Text(PMString("ext.widget.nowPlaying.empty.title"))
                .font(.system(size: large ? 20 : 16, weight: .bold)).lineLimit(titleLines)
            Text(PMString("ext.widget.nowPlaying.empty.openShort"))
                .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    /// 上一首、播放 / 暂停、下一首。有声书和播客换成按设置秒数的后退 / 前进, 电台是切台。
    /// 打头那颗键的符号贴着左边, 和上面的文字左对齐(#336)。
    private func transport(_ state: PlaybackState) -> some View {
        HStack(spacing: 12) {
            if let info = state.spokenWord, state.isSpokenWord {
                transportButton(PrimuseWidgetSkipBackwardIntent(), symbol: info.skipBackwardSymbol,
                                label: PMString("ext.widget.spokenWord.skipBackFormat", info.skipBackwardSeconds),
                                leading: true)
                WidgetPlaybackButton(state: state, size: 36)
                transportButton(PrimuseWidgetSkipForwardIntent(), symbol: info.skipForwardSymbol,
                                label: PMString("ext.widget.spokenWord.skipForwardFormat", info.skipForwardSeconds))
            } else if state.isLiveStream {
                if entry.canSwitchStation {
                    transportButton(PrimuseWidgetPreviousIntent(), symbol: "backward.fill",
                                    label: PMString("widget_desk_previous_station"), leading: true)
                }
                WidgetPlaybackButton(state: state, size: 36)
                if entry.canSwitchStation {
                    transportButton(PrimuseWidgetNextIntent(), symbol: "forward.fill",
                                    label: PMString("widget_desk_next_station"))
                }
            } else {
                transportButton(PrimuseWidgetPreviousIntent(), symbol: "backward.fill", label: PMString("ext.control.previous"),
                                leading: true)
                WidgetPlaybackButton(state: state, size: 36)
                transportButton(PrimuseWidgetNextIntent(), symbol: "forward.fill", label: PMString("ext.control.next"))
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func transportButton<Intent: AppIntent>(_ intent: Intent, symbol: String, label: String,
                                                    leading: Bool = false) -> some View {
        let icon = Image(systemName: symbol).font(.system(size: 17))
            .foregroundStyle(WidgetDesign.controlForeground)
            .frame(width: 32, height: 36, alignment: leading ? .leading : .center)
            .contentShape(Rectangle())
        if WidgetSettings.clickableInteractionEnabled() {
            Button(intent: intent) { icon }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
        } else {
            icon.accessibilityHidden(true)
        }
    }

    @ViewBuilder private func destination(_ tile: ListeningDeskTile) -> some View {
        if let action = tile.action, WidgetSettings.clickableInteractionEnabled() {
            Group {
                switch action {
                case .listening(let id, let kind):
                    Button(intent: PrimusePlayListeningWidgetIntent(itemID: id, kind: kind.rawValue)) { destinationLabel(tile) }
                case .book(let id):
                    Button(intent: PrimuseResumeSpokenWordBookIntent(bookID: id)) { destinationLabel(tile) }
                case .album(let key):
                    Button(intent: PrimusePlayRecentAlbumIntent(albumKey: key)) { destinationLabel(tile) }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(PMString(tile.isPlaying ? tile.content.playingAccessibilityKey : "ext.control.play")
                                + ", " + (tile.title ?? tile.content.label))
        } else {
            destinationLabel(tile)
        }
    }

    private func destinationLabel(_ tile: ListeningDeskTile) -> some View {
        let tint = tile.content.tint
        // 在播的台前面那颗状态点照旧是红的, 跟 App 电台页一样; 右边的键是中性的毛玻璃。
        let playingAccent = tile.content == .radio ? Color.red : tint
        return HStack(spacing: 8) {
            if large, tile.title != nil {
                tileArtwork(tile)
                    .frame(width: 34, height: 34)
            } else {
                Image(systemName: tile.content.symbol)
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(tint).widgetAccentable()
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if tile.isPlaying {
                        Circle().fill(playingAccent).frame(width: 5, height: 5).widgetAccentable()
                    }
                    Text(tile.content.label)
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                }
                if large {
                    Text(tile.title ?? PMString("ext.widget.nowPlaying.empty.openShort"))
                        .font(.system(size: 12, weight: .semibold)).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if tile.title != nil, !large {
                WidgetGlassKeyLabel(symbol: tile.isPlaying ? tile.content.playingSymbol : "play.fill",
                                    diameter: 22, symbolScale: 0.42)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: large ? 62 : 22)
        .padding(10)
        .background(tint.opacity(0.065), in: RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }

    /// Books keep their whole cover (squared over a blurred backdrop); everything else fills.
    @ViewBuilder private func tileArtwork(_ tile: ListeningDeskTile) -> some View {
        if tile.content == .audiobook {
            WidgetBookCover(coverImageName: tile.coverImageName,
                            width: SpokenWordCoverLayout.width(forHeight: 34), cornerRadius: 5)
        } else {
            WidgetCoverImageView(coverImageName: tile.coverImageName, cornerRadius: 6)
        }
    }

    private var recentAlbums: some View {
        HStack(spacing: 10) {
            // 左边写的是第一张的名字,点它也播第一张。
            playAlbum(entry.albums.first) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(PMString("ext.widget.recent.eyebrow"))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    Text(entry.albums.first?.title ?? "")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            ForEach(Array(entry.albums.prefix(3).enumerated()), id: \.element.id) { index, album in
                playAlbum(album) {
                    RecentAlbumCoverView(entry: album, cornerRadius: 5)
                }
                .frame(width: 38, height: 38)
                .rotationEffect(.degrees(Double(index - 1) * 5))
            }
        }
        .padding(.top, 3)
    }

    /// 一张最近播放的专辑点了就播它;关掉小组件交互时保持原样, 点了只打开 App。
    @ViewBuilder private func playAlbum<Content: View>(_ album: RecentAlbumEntry?,
                                                      @ViewBuilder content: () -> Content) -> some View {
        if let album, WidgetSettings.clickableInteractionEnabled() {
            Button(intent: PrimusePlayRecentAlbumIntent(albumKey: album.id)) { content() }
                .buttonStyle(.plain)
                .accessibilityLabel(PMString("ext.control.play") + ", " + album.title)
        } else {
            content()
        }
    }
}
