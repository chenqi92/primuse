import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private struct PlayerCoversContentKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var playerCoversContent: Bool {
        get { self[PlayerCoversContentKey.self] }
        set { self[PlayerCoversContentKey.self] = newValue }
    }
}

/// Task handles are operational state, not rendering state. Keeping them in
/// `@State` made every debounce cancellation/replacement invalidate HomeView,
/// defeating the debounce while background metadata batches were arriving.
@MainActor
private final class HomeRefreshCoordinator {
    var debounceTask: Task<Void, Never>?
    /// 歌单变化的刷新。和资料库版本的去抖分开: 那边每次都会取消重来。
    var playlistRefreshTask: Task<Void, Never>?
    var recommendationTask: Task<Void, Never>?
    var libraryHighlightsTask: Task<Void, Never>?
    var pendingSignature: HomeView.HomeSnapshotSignature?
    /// 上一次真正做完整库重算的时刻, 给资料库版本驱动的刷新做节流。
    var lastRefreshAt: Date?
    /// 最新入库的那几十首、最近添加的专辑只跟曲库有关。每放完一首歌听歌记录就变、首页就要重算，
    /// 曲库没变时沿用上次的，不为这个把整库再走两遍；只重排跟听歌记录有关的顶部封面和最近播放。
    var highlightsBase: HomeHighlightsBase?

    func cancelAll() {
        debounceTask?.cancel()
        playlistRefreshTask?.cancel()
        recommendationTask?.cancel()
        libraryHighlightsTask?.cancel()
        debounceTask = nil
        playlistRefreshTask = nil
        recommendationTask = nil
        libraryHighlightsTask = nil
        pendingSignature = nil
    }
}

/// 首页顶部封面、最近添加里只由曲库决定的那部分，以及它是照哪一版曲库算的。
struct HomeHighlightsBase {
    struct LibraryKey: Equatable {
        let searchRevision: Int
        /// 任何一次歌曲替换（补读、改标签）都换：入库时间、专辑归属可能跟着变。
        let replacementToken: UUID
        let collectionRevision: Int
        let musicSongsRevision: UInt64
        let visibleSongs: MusicLibrary.VisibleSongsVersion
        let albumCount: Int
        let includesExternalAlbums: Bool
    }

    let key: LibraryKey
    let latestAdded: [Song]
    let albumTiles: [HomeView.HomeAlbumTile]
}

@MainActor
private final class HomeScrollMemory {
    var currentY: CGFloat = 0
    var offsets: [String: CGFloat] = [:]
}

struct PersistedHomeAlbumTile: Codable, Sendable {
    let albumID: String
    let artworkSongID: String?
    var preview: Album? = nil

    func startupAlbum(representedBy song: Song?, showsExternal: Bool) -> Album? {
        guard let song, song.albumID == albumID, showsExternal || song.isExternal != true,
              let preview, preview.id == albumID, preview.sourceID == nil || preview.sourceID == song.sourceID else { return nil }
        return preview
    }
}

/// 首页区块标题上「全部」推进来的整页。
///
/// 这两页里的专辑、艺术家、歌单卡片是 `NavigationLink(value:)`,要走首页导航栈的 path;
/// 「全部」本身若是闭包式链接,SwiftUI 会把 path 里的详情页排在它下面 —— 点卡片没反应、
/// 返回才露出详情,点几次就压几层。所以「全部」也只能用 value 式链接进 path。
private enum HomeLibraryPage: Hashable {
    case recentAlbum(String)
    case recentlyAddedAlbums
    case quickAccess
    case musicVideos
}

private struct RecentlyAddedAlbumsView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.pmHeightClass) private var heightClass
    @State private var albums: [Album] = []
    @State private var isPrepared = false
    @State private var query = ""
    @AppStorage(RecentlyAddedAlbumPolicy.showsExternalAlbumsKey) private var showsExternalAlbums = false

    private var filteredAlbums: [Album] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return albums }
        return albums.filter {
            $0.title.localizedCaseInsensitiveContains(text)
                || ($0.artistName?.localizedCaseInsensitiveContains(text) ?? false)
        }
    }

    var body: some View {
        ScrollView {
            if !isPrepared {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else if albums.isEmpty {
                EmptyStateView(titleKey: "no_albums", descriptionKey: "no_albums_desc", systemImage: "square.stack")
            } else if filteredAlbums.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                // 手机横屏与资料库的专辑网格用同一档列宽，一屏能看到一行半以上。
                LazyVGrid(
                    columns: [GridItem(
                        .adaptive(minimum: heightClass.value(150, compact: 100)),
                        spacing: 16,
                        alignment: .top
                    )],
                    spacing: heightClass.value(20, compact: 14)
                ) {
                    // 走首页导航栈上的 Album 目的地,和资料库的专辑网格一样从卡片放大展开。
                    ForEach(filteredAlbums) { album in
                        NavigationLink(value: album) {
                            AlbumCardView(album: album, showsSongCount: true)
                        }
                        .buttonStyle(.pmPressable)
                        .mediaZoomSource(.album, id: album.id)
                        .contextMenu { Toggle("home_show_preview_albums", isOn: $showsExternalAlbums) }
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle(HomeDiscoveryText.string("recent_albums"))
        .searchable(text: $query, prompt: Text("filter_albums_placeholder"))
        .toolbar {
            Menu {
                Toggle("home_show_preview_albums", isOn: $showsExternalAlbums)
            } label: { Image(systemName: "line.3.horizontal.decrease") }
            .accessibilityLabel(Text("home_show_preview_albums"))
        }
        .task(id: "\(library.searchRevision)-\(showsExternalAlbums)") {
            let visibleSongs = library.visibleSongs
            let visibleAlbums = library.visibleAlbums
            let includesExternal = showsExternalAlbums
            let sorted = await Task.detached(priority: .utility) {
                RecentlyAddedAlbumPolicy.sorted(albums: visibleAlbums, songs: visibleSongs,
                                                includingExternalSongs: includesExternal)
            }.value
            guard !Task.isCancelled else { return }
            albums = sorted
            isPrepared = true
        }
    }
}

struct PersistedHomeRecommendation: Codable, Sendable {
    let songID: String
    let score: Double
    let reasons: [String]
}

/// Small, disposable projection of the last complete home page. The library
/// remains the source of truth: cached IDs are rehydrated from current models,
/// then the expensive highlights and recommendations refresh in the background.
struct PersistedHomeSnapshot: Codable, Sendable {
    static let currentVersion = 2
    static let compactCarouselKey = "primuse.home.compactCarouselPreview.v1"

    var usesCompactCarousel: Bool? {
        guard version == Self.currentVersion else { return nil }
        return heroSongIDs.count < HomeHeroCarouselSelection.minimumCardCount
    }


    let version: Int
    let dayStamp: Int
    let visibleSongCount: Int
    let visibleAlbumCount: Int
    let visibleArtistCount: Int
    let recentSongIDs: [String]
    /// 顶部封面轮播留给下次打开的那一组,按 `heroSeed` 挑的;下次打开沿用这个种子,
    /// 首帧与后台重算是同一组(`HomeHeroCarouselSeeds`)。旧快照没有种子。
    let heroSongIDs: [String]
    let recentlyAddedAlbums: [PersistedHomeAlbumTile]
    let recommendations: [PersistedHomeRecommendation]
    var heroSeed: UInt64? = nil
    var showsExternalAlbums: Bool? = nil
    /// 「最近添加的歌曲」那几首,最新的在前。旧快照没有这一项。
    var recentlyAddedSongIDs: [String]? = nil
}

actor HomeInitialSnapshotCacheStore {
    static let shared = HomeInitialSnapshotCacheStore()

    private let url: URL
    private let defaults: UserDefaults
    private var newestCapture: ContinuousClock.Instant?

    init(directory: URL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true), defaultsSuite: String? = nil) {
        self.url = directory.appendingPathComponent("home-initial-snapshot.plist")
        self.defaults = defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    func load() -> PersistedHomeSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let snapshot = try? PropertyListDecoder().decode(PersistedHomeSnapshot.self, from: data)
        if let snapshot { rememberCarouselLayout(snapshot) }
        return snapshot
    }

    // 首帧只读一个布局标记；旧版本已有的快照在首次读取时补上。
    private func rememberCarouselLayout(_ snapshot: PersistedHomeSnapshot) {
        guard let compact = snapshot.usesCompactCarousel,
              defaults.bool(forKey: PersistedHomeSnapshot.compactCarouselKey) != compact else { return }
        defaults.set(compact, forKey: PersistedHomeSnapshot.compactCarouselKey)
    }

    func save(_ snapshot: PersistedHomeSnapshot, capturedAt: ContinuousClock.Instant = .now) {
        guard newestCapture.map({ capturedAt >= $0 }) ?? true else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            newestCapture = capturedAt
            rememberCarouselLayout(snapshot)
        } catch {
            plog("⚠️ Home snapshot cache write failed: \(error.localizedDescription)")
        }
    }
}

/// Tracks the rapidly changing revision in its own observation scope so scan
/// batches do not invalidate the much larger home-page view tree.
private struct HomeLibraryRevisionObserver: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(ScanService.self) private var scanService
    let onLibraryRevisionChange: () -> Void
    let onPlaylistRevisionChange: () -> Void
    let onScanningChange: (Bool) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: library.searchRevision) { _, _ in
                onLibraryRevisionChange()
            }
            // 「在不在扫」一轮只翻两次, 不读每秒变好几次的进度。
            .onChange(of: scanService.scanningSourceIDs.isEmpty, initial: true) { _, idle in
                onScanningChange(!idle)
            }
            .onChange(of: library.playlistCollectionRevision) { _, _ in
                onPlaylistRevisionChange()
            }
    }
}

/// 把一个首页分区的构造推迟到这一层自己的 `body` 里，由 SwiftUI 单独求值。
///
/// Debug（-Onone）构建不复用栈槽：`homeSectionContent` 的 10 路 switch 会给每个分区、
/// 每层条件包装都预留一份栈，没走到的分支也照样留。播放页同样形状的 switch 已经在
/// iPhone 主线程 1MB 的栈上撞过保护页（见 `NowPlayingDeferredContent`）。
private struct HomeDeferredSection<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}

/// 首页区块的单栏排布:从上往下排、贴前沿,和两栏排布同一条规则——没内容(量出来零高度)的区块
/// 不占位置,也不占区块间距。有的区块没内容时还留着一个看不见的零高度视图(挂着
/// `navigationDestination(item:)` 的空分支就是;情景推荐专辑没挑出专辑时正是这样),
/// `VStackLayout` 照样给它留一份间距,上一块下面就平白多空出一截。
private struct HomeSingleColumnSectionsLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let sizes = subviews
            .map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            .filter { $0.height > 0 }
        let height = sizes.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(sizes.count - 1, 0))
        return CGSize(width: width ?? sizes.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        var placedAny = false
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            guard size.height > 0 else {
                // 没内容的区块放在左上角、按零尺寸摆,和两栏排布一样。
                subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: .zero)
                continue
            }
            if placedAny { y += spacing }
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: size.height)
            )
            y += size.height
            placedAny = true
        }
    }
}

/// 首页区块的两栏排布(iPhone Duo 内屏横握):有内容的区块按量出来的高度分进左右两栏,
/// 头两块一左一右,之后尽量让两栏底部齐平(`WideCanvasColumnsPolicy.homeColumns`),
/// 不会因为一栏全是矮的横排、另一栏有大网格而在底下空出半屏。两栏各占一半宽度、各自从上往下排,
/// 区块贴各栏的前沿。
/// 单栏时首页用的是同间距的 `HomeSingleColumnSectionsLayout`,两者经 `AnyLayout` 互换,区块的视图身份不变。
private struct HomeTwoColumnSectionsLayout: Layout {
    var spacing: CGFloat

    private struct Placement {
        var index: Int
        var origin: CGPoint
        var size: CGSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let columnWidth = columnWidth(for: proposal.width, subviews: subviews)
        let placements = placements(columnWidth: columnWidth, subviews: subviews)
        let height = placements.map { $0.origin.y + $0.size.height }.max() ?? 0
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? columnWidth * 2
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columnWidth = columnWidth(for: bounds.width, subviews: subviews)
        let placed = placements(columnWidth: columnWidth, subviews: subviews)
        var placedIndices = Set<Int>()
        for placement in placed {
            placedIndices.insert(placement.index)
            subviews[placement.index].place(
                at: CGPoint(x: bounds.minX + placement.origin.x, y: bounds.minY + placement.origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: columnWidth, height: placement.size.height)
            )
        }
        // 没内容(量出来零高度)的区块不占位置,放在左上角、按零尺寸摆。
        for index in subviews.indices where !placedIndices.contains(index) {
            subviews[index].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: .zero)
        }
    }

    /// 每栏的宽度:整行的一半。没给宽度时(求理想尺寸)取各区块理想宽度里最宽的。
    private func columnWidth(for width: CGFloat?, subviews: Subviews) -> CGFloat {
        if let width, width.isFinite {
            return max(0, width / 2)
        }
        return subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    }

    private func placements(columnWidth: CGFloat, subviews: Subviews) -> [Placement] {
        let proposal = ProposedViewSize(width: columnWidth, height: nil)
        let visible: [(index: Int, size: CGSize)] = subviews.indices.compactMap { index in
            let size = subviews[index].sizeThatFits(proposal)
            return size.height > 0 ? (index, size) : nil
        }
        let columns = WideCanvasColumnsPolicy.homeColumns(
            heights: visible.map { Double($0.size.height) },
            spacing: Double(spacing)
        )
        var result: [Placement] = []
        for (column, members) in [columns.leading, columns.trailing].enumerated() {
            var y: CGFloat = 0
            for member in members {
                let item = visible[member]
                result.append(Placement(
                    index: item.index,
                    origin: CGPoint(x: CGFloat(column) * columnWidth, y: y),
                    size: item.size
                ))
                y += item.size.height + spacing
            }
        }
        return result
    }
}

/// 冷启动第一次从骨架(或空白)换成内容时,各区块自上而下错峰入场:每块淡入、上浮几个点,
/// 一块比一块晚几十毫秒。整个进程只放这一次:之后刷新、换筛选、从设置里打开首页编辑器
/// 重建出来的区块都直接到位。
@MainActor
private enum HomeColdStartEntrance {
    private static var startedAt: TimeInterval?

    /// 这一段时间里建出来的区块都按入场来;延迟构造(`HomeDeferredSection`)晚一两帧才出来的
    /// 区块也赶得上。
    private static let window: TimeInterval = 1

    /// 相邻两块错开多久、最多错开到第几块(再往下的已经在屏幕外,不必再等)。
    static let stagger: TimeInterval = 0.045
    static let maximumStaggerSteps = 7
    /// 上浮的距离。
    static let rise: CGFloat = 10

    /// 内容第一次要画出来时调用:开始入场并返回 true;已经放过、过了那一小段时间就返回 false。
    static func beginIfNeeded() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let startedAt else {
            startedAt = now
            return true
        }
        return now - startedAt < window
    }

    /// 正在入场的那一小段里为 true。只读,不开始入场。
    static var isRevealing: Bool {
        guard let startedAt else { return false }
        return ProcessInfo.processInfo.systemUptime - startedAt < window
    }

    static func delay(forStep step: Int) -> TimeInterval {
        Double(min(max(step, 0), maximumStaggerSteps)) * stagger
    }
}

/// 冷启动骨架里的一块:照这一块真实的排布画个大概 —— 有没有标题,横排、网格、列表还是一张卡片,
/// 卡片多大。数字取自各区块的实际尺寸,差几点不要紧:内容换上来时是原地淡入。
private struct HomeLoadingSkeletonBlock {
    enum Body {
        /// 横排卡片,叠 `rows` 行;`artwork` 为 nil 时整张卡片是一块底色(继续听、为你推荐那种)。
        case row(card: CGSize, artwork: CGFloat?, circular: Bool, rows: Int, spacing: CGFloat, inset: CGFloat)
        /// 纵向网格,封面按列宽铺成正方形(艺人是圆)。
        case grid(columns: Int, rows: Int, circular: Bool)
        /// 收藏的三列小图标,放在一块圆角底板里。
        case iconGrid(rows: Int)
        /// 纵向列表,每行左边一张封面加两行字;`filled` 时每行有自己的底色。
        case list(rows: Int, rowHeight: CGFloat, artwork: CGFloat, spacing: CGFloat, filled: Bool)
        /// 整宽的一张卡片。
        case card(height: CGFloat)
        /// 「开始听」的网格:首卡(整行,或宽网格里左边两列两行)与收起时的色块。
        case tiles(columns: Int, lead: ListeningIntentLeadPlacement, count: Int)
    }

    var body: Body
    var hasHeader = true

    init(_ body: Body, hasHeader: Bool = true) {
        self.body = body
        self.hasHeader = hasHeader
    }

    static let headerHeight: CGFloat = 20
    static let headerSpacing: CGFloat = 10
    static let gridSpacing: CGFloat = 16
    static let gridRowSpacing: CGFloat = 20
    /// 封面下面两行字占的高度。
    static let captionHeight: CGFloat = 36

    /// 估这一块有多高,决定骨架画到第几块就够一屏。
    func estimatedHeight(contentWidth: CGFloat) -> CGFloat {
        let header = hasHeader ? Self.headerHeight + Self.headerSpacing : 0
        let content: CGFloat
        switch body {
        case .row(let card, _, _, let rows, let spacing, _):
            content = CGFloat(rows) * card.height + CGFloat(max(rows - 1, 0)) * spacing
        case .grid(let columns, let rows, let circular):
            let cell = circular
                ? 80
                : (contentWidth - CGFloat(columns - 1) * Self.gridSpacing) / CGFloat(max(columns, 1))
            content = CGFloat(rows) * (cell + Self.captionHeight) + CGFloat(max(rows - 1, 0)) * Self.gridRowSpacing
        case .iconGrid(let rows):
            content = CGFloat(rows) * 76 + CGFloat(max(rows - 1, 0)) * 14 + 28
        case .list(let rows, let rowHeight, _, let spacing, _):
            content = CGFloat(rows) * rowHeight + CGFloat(max(rows - 1, 0)) * spacing
        case .card(let height):
            content = height
        case .tiles(let columns, let lead, let count):
            content = CGFloat(ListeningIntentShelfPolicy.gridFrames(
                width: Double(contentWidth),
                columns: columns,
                spacing: Double(StartListeningShelf.gridSpacing),
                lead: lead,
                tileCount: count,
                leadHeight: { _ in Double(ListeningIntentHeroTile.minHeight) },
                tileHeight: { _, _ in Double(ListeningIntentTile.minHeight) }
            ).height)
        }
        return header + content
    }
}

/// 按 `HomeLoadingSkeletonBlock` 画出来的一块骨架。只有圆角矩形与圆,不读任何数据。
private struct HomeLoadingSkeletonSection: View {
    let block: HomeLoadingSkeletonBlock
    let surface: Color

    private static let lineFill = Color.secondary.opacity(0.14)

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLoadingSkeletonBlock.headerSpacing) {
            if block.hasHeader {
                line(width: 128, height: HomeLoadingSkeletonBlock.headerHeight)
                    .padding(.horizontal, 20)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var content: some View {
        switch block.body {
        case .row(let card, let artwork, let circular, let rows, let spacing, let inset):
            // 一行摆到超出右缘为止,和真的横排一样露出一角;超出的部分裁掉,不撑宽页面。
            // 只写 maxWidth 时框跟着八张卡的总宽走,两栏首页里左栏这一行会盖到右栏上。
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(0..<rows, id: \.self) { _ in
                    HStack(alignment: .top, spacing: spacing) {
                        ForEach(0..<8, id: \.self) { _ in
                            rowCard(card, artwork: artwork, circular: circular)
                        }
                    }
                }
            }
            .padding(.leading, inset)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
        case .grid(let columns, let rows, let circular):
            VStack(spacing: HomeLoadingSkeletonBlock.gridRowSpacing) {
                ForEach(0..<rows, id: \.self) { _ in
                    HStack(alignment: .top, spacing: HomeLoadingSkeletonBlock.gridSpacing) {
                        ForEach(0..<columns, id: \.self) { _ in
                            gridCell(circular: circular)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
        case .iconGrid(let rows):
            VStack(spacing: 14) {
                ForEach(0..<rows, id: \.self) { _ in
                    HStack(spacing: 10) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(spacing: 7) {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Self.lineFill)
                                    .frame(width: 52, height: 52)
                                line(width: 44, height: 10)
                            }
                            .frame(maxWidth: .infinity, minHeight: 76)
                        }
                    }
                }
            }
            .padding(14)
            .background(surface, in: .rect(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
        case .list(let rows, let rowHeight, let artwork, let spacing, let filled):
            VStack(spacing: spacing) {
                ForEach(0..<rows, id: \.self) { index in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(filled ? Self.lineFill : surface)
                            .frame(width: artwork, height: artwork)
                        VStack(alignment: .leading, spacing: 6) {
                            line(width: 120 + CGFloat(index % 3) * 24, height: 12)
                            line(width: 80, height: 10)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, filled ? 6 : 0)
                    .frame(height: rowHeight)
                    .background {
                        if filled {
                            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(surface)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
        case .card(let height):
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(surface)
                .frame(height: height)
                .padding(.horizontal, 16)
        case .tiles(let columns, let lead, let count):
            ListeningIntentShelfGridLayout(columns: columns, spacing: StartListeningShelf.gridSpacing, lead: lead) {
                RoundedRectangle(cornerRadius: ListeningIntentHeroTile.cornerRadius, style: .continuous)
                    .fill(surface)
                    .frame(minHeight: lead == .block ? 0 : ListeningIntentHeroTile.minHeight)
                ForEach(0..<count, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: ListeningIntentTile.cornerRadius, style: .continuous)
                        .fill(surface)
                        .frame(height: ListeningIntentTile.minHeight)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder
    private func rowCard(_ card: CGSize, artwork: CGFloat?, circular: Bool) -> some View {
        if let artwork {
            VStack(alignment: circular ? .center : .leading, spacing: 6) {
                artworkShape(circular: circular)
                    .frame(width: artwork, height: artwork)
                line(width: artwork * 0.8, height: 12)
                if card.height - artwork > 30 {
                    line(width: artwork * 0.5, height: 10)
                }
            }
            .frame(width: card.width, height: card.height, alignment: .top)
        } else {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(surface)
                .frame(width: card.width, height: card.height)
        }
    }

    private func gridCell(circular: Bool) -> some View {
        VStack(alignment: circular ? .center : .leading, spacing: 6) {
            if circular {
                Circle().fill(surface).frame(width: 80, height: 80)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(surface)
                    .aspectRatio(1, contentMode: .fit)
            }
            line(width: circular ? 56 : 96, height: 12)
            line(width: circular ? 36 : 64, height: 10)
        }
        .frame(maxWidth: .infinity, alignment: circular ? .center : .leading)
    }

    @ViewBuilder
    private func artworkShape(circular: Bool) -> some View {
        if circular {
            Circle().fill(surface)
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(surface)
        }
    }

    private func line(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2.5, style: .continuous)
            .fill(Self.lineFill)
            .frame(width: width, height: height)
    }
}

/// 首页排版拖动时显示的提示胶囊。
///
/// 预览在自己的视图图里渲染,这里只用文字和字形,不读任何环境对象。
private struct HomeSectionDragPreview: View {
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.footnote.weight(.semibold))
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
    }
}

/// 收藏横排上次量到的视口宽度。首页顶部切到电台、有声书再切回来时这一块是重建的,还没量到宽度的
/// 第一帧按它分列、定行数和格子顺序;不然先按一列排(行数、顺序都和收藏里的不一样),量到以后
/// 再在切回来的弹簧动画里挪成正确的样子(#283)。泛型视图里放不了静态存储属性,单独放这里。
@MainActor
private enum HomeQuickAccessCarouselWidthMemo {
    static var lastViewportWidth: CGFloat = 0
}

/// 首页顶上的「音乐 · 电台 · 有声」筛选胶囊(照 Spotify、YouTube Music 首页的做法)。
/// 都不选是「全部」;选中的那颗是这种听法自己的颜色、带一个 ✕,和播放条、首页卡片上的颜色一致。
/// 首页「收藏」横排。
///
/// 列宽按视口均分(`HomeQuickAccessCarouselMetrics`):第一列图标离左边与最后一列图标离右边一样远,
/// 往后滑一屏一屏地停。行高贴着条目本身(图标 52 + 间距 7 + 一行说明),一行时下面不再多空一截。
///
/// 两行时按收藏顺序先横后竖地读:`LazyHGrid` 自己是按列填的,第二项会掉到第二行、第一行变成
/// 1、3、5、7,和收藏页排的顺序对不上(#155)。所以格子顺序由 `cellOrder` 换算,页内空格用透明块占位;
/// 条目不够一屏时行数也跟着收,只收藏两本书就并排在第一行。
private struct HomeQuickAccessCarousel<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    /// 行数上限(首页编辑里设的)。
    let rowCount: Int
    @ViewBuilder let cell: (Item) -> Cell

    @State private var viewportWidth: CGFloat = 0
    @ScaledMetric(relativeTo: .caption) private var captionLineHeight: CGFloat = 16

    /// 网格里的一格:一个条目,或页内空着的位置。
    private enum GridCell: Identifiable {
        case item(Item)
        case placeholder(Int)

        enum ID: Hashable {
            case item(AnyHashable)
            case placeholder(Int)
        }

        var id: ID {
            switch self {
            case .item(let item): .item(AnyHashable(item.id))
            case .placeholder(let position): .placeholder(position)
            }
        }
    }

    private var rowHeight: CGFloat {
        max(76, 52 + 7 + captionLineHeight)
    }

    var body: some View {
        let metrics = HomeQuickAccessCarouselMetrics(
            viewportWidth: Double(viewportWidth > 0 ? viewportWidth : HomeQuickAccessCarouselWidthMemo.lastViewportWidth)
        )
        let rows = HomeQuickAccessCarouselMetrics.renderedRowCount(
            itemCount: items.count,
            rows: rowCount,
            columnsPerScreen: metrics.columnsPerScreen
        )
        let cells = HomeQuickAccessCarouselMetrics.cellOrder(
            itemCount: items.count,
            rows: rowCount,
            columnsPerScreen: metrics.columnsPerScreen
        ).enumerated().map { position, index -> GridCell in
            index.map { GridCell.item(items[$0]) } ?? .placeholder(position)
        }
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(
                rows: Array(
                    repeating: GridItem(.fixed(rowHeight), spacing: 16, alignment: .top),
                    count: rows
                ),
                spacing: CGFloat(HomeQuickAccessCarouselMetrics.spacing)
            ) {
                ForEach(cells) { gridCell in
                    switch gridCell {
                    case .item(let item):
                        cell(item)
                            .frame(width: CGFloat(metrics.itemWidth))
                    case .placeholder:
                        Color.clear
                            .frame(width: CGFloat(metrics.itemWidth), height: rowHeight)
                            .accessibilityHidden(true)
                    }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, CGFloat(HomeQuickAccessCarouselMetrics.inset), for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .pmStopsAtVerticalBar()
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            HomeQuickAccessCarouselWidthMemo.lastViewportWidth = width
            viewportWidth = width
        }
    }
}

#if os(iOS)
/// 首页编辑的「顶部切换」:筛选胶囊的顺序与开关。第一次改动时把跟着区块开关算出来的显隐落成自己的一份,
/// 往后与区块无关;「跟随首页区块」改回去。
private struct HomeFilterBarEditor: View {
    let sectionShown: (ListeningSpace) -> Bool

    @AppStorage(HomeFilterBarConfiguration.storageKey) private var rawValue = ""
    @Environment(\.dismiss) private var dismiss
    @State private var showsStylePicker = false

    private var configuration: HomeFilterBarConfiguration {
        .decode(rawValue)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { showsStylePicker = true } label: {
                        HStack {
                            Text("home_filter_bar_appearance")
                            Spacer()
                            Text(configuration.appearance.titleKey).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("home.filterBar.appearance")
                    Toggle("home_filter_bar_swipe", isOn: swipeBinding)
                        .accessibilityIdentifier("home.filterBar.swipe")
                    Toggle("home_filter_bar_monochrome", isOn: monochromeBinding)
                        .accessibilityIdentifier("home.filterBar.monochrome")
                }

                Section {
                    ForEach(configuration.order, id: \.self) { space in
                        HomeFilterBarEditorRow(
                            space: space,
                            monochrome: configuration.monochrome,
                            isOn: shownBinding(for: space)
                        )
                    }
                    .onMove(perform: move)
                } footer: {
                    Text(
                        configuration.followsSections
                            ? LocalizedStringKey("home_filter_bar_footer_following")
                            : LocalizedStringKey("home_filter_bar_footer")
                    )
                }

                if configuration.appearance.supportsLabelStyle {
                    Section {
                        Picker("home_filter_bar_label_style", selection: labelStyleBinding) {
                            ForEach(HomeFilterBarLabelStyle.allCases, id: \.self) { style in
                                Text(style.titleKey).tag(style)
                            }
                        }
                        .accessibilityIdentifier("home.filterBar.labelStyle")
                    } footer: {
                        if configuration.appearance == .classic {
                            Text("home_filter_bar_label_style_footer")
                        }
                    }
                }

                if !configuration.followsSections {
                    Section {
                        Button("home_filter_bar_follow_sections") {
                            // 顺序与显隐交回区块开关,显示方式留着。
                            rawValue = configuration.followingSectionsAgain().encoded()
                        }
                        .accessibilityIdentifier("home.filterBar.followSections")
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("home_filter_bar_title")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showsStylePicker) {
                HomeFilterBarStylePicker(selection: appearanceBinding, monochrome: configuration.monochrome)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func shownBinding(for space: ListeningSpace) -> Binding<Bool> {
        Binding {
            configuration.isShown(space, sectionShown: sectionShown)
        } set: { shown in
            var updated = configuration.customized(sectionShown: sectionShown)
            updated.setShown(shown, for: space)
            rawValue = updated.encoded()
        }
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        var updated = configuration.customized(sectionShown: sectionShown)
        updated.move(fromOffsets: source, toOffset: destination)
        rawValue = updated.encoded()
    }

    /// 显示方式和显隐互不牵连:没调过顺序时改它,显隐照旧跟着区块走。
    private var labelStyleBinding: Binding<HomeFilterBarLabelStyle> {
        Binding {
            configuration.labelStyle
        } set: { style in
            var updated = configuration
            updated.labelStyle = style
            rawValue = updated.encoded()
        }
    }

    private var appearanceBinding: Binding<HomeFilterBarAppearance> {
        Binding {
            configuration.appearance
        } set: { appearance in
            var updated = configuration
            updated.appearance = appearance
            rawValue = updated.encoded()
        }
    }

    private var swipeBinding: Binding<Bool> {
        Binding {
            configuration.swipeEnabled
        } set: { enabled in
            var updated = configuration
            updated.swipeEnabled = enabled
            rawValue = updated.encoded()
        }
    }

    private var monochromeBinding: Binding<Bool> {
        Binding {
            configuration.monochrome
        } set: { enabled in
            var updated = configuration
            updated.monochrome = enabled
            rawValue = updated.encoded()
        }
    }
}

/// 「顶部切换」里的一颗胶囊:开关、图标、名字。环境音打开了却出不来时,名字下面写明缺的是哪一样;
/// 是「单独归类环境音」关着的话就地给一颗打开键,不用再去设置里找。
private struct HomeFilterBarEditorRow: View {
    let space: ListeningSpace
    let monochrome: Bool
    @Binding var isOn: Bool
    @Environment(MusicLibrary.self) private var library

    private var ambientBlocker: AmbientHomeFilterChip.Blocker? {
        guard space == .ambient, isOn else { return nil }
        return AmbientHomeFilterChip.blocker(
            separatesAmbient: SpokenWordStore.shared.separatesAmbient,
            hasContent: library.hasAmbientContent
        )
    }

    var body: some View {
        let blocker = ambientBlocker
        Toggle(isOn: $isOn) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(space.titleKey)
                    if let blocker {
                        HomeFilterBarAmbientHint(blocker: blocker, turnOnSeparation: turnOnSeparation)
                    }
                }
            } icon: {
                Image(systemName: space.systemImage)
                    .foregroundStyle(monochrome ? Color.primary : space.tint)
            }
        }
        .accessibilityIdentifier("home.filterBar.toggle.\(space.rawValue)")
        // 开关整行读成一个元素,里面那颗打开键读屏摸不到,挂成这一行的操作。
        .accessibilityActions {
            if blocker == .separationOff {
                Button("home_filter_bar_ambient_turn_on", action: turnOnSeparation)
            }
        }
    }

    private func turnOnSeparation() {
        SpokenWordStore.shared.setSeparatesAmbient(true)
    }
}

/// 环境音那一行名字下面的说明。
private struct HomeFilterBarAmbientHint: View {
    let blocker: AmbientHomeFilterChip.Blocker
    let turnOnSeparation: @MainActor () -> Void

    var body: some View {
        switch blocker {
        case .separationOff:
            VStack(alignment: .leading, spacing: 4) {
                Text("home_filter_bar_ambient_separation_off")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("home_filter_bar_ambient_turn_on", action: turnOnSeparation)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("home.filterBar.ambient.turnOnSeparation")
            }
        case .noContent:
            Text("home_filter_bar_ambient_no_content")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

private extension HomeFilterBarLabelStyle {
    var titleKey: LocalizedStringKey {
        switch self {
        case .automatic: "home_filter_bar_label_automatic"
        case .iconAndTitle: "home_filter_bar_label_icon_and_title"
        case .iconOnly: "home_filter_bar_label_icon_only"
        case .titleOnly: "home_filter_bar_label_title_only"
        }
    }
}
#endif

/// 自带横向手势的电台大卡按屏幕坐标登记范围，起手时才读取，避免滚动触发重画。
@MainActor
final class HomeFaceSwipeExclusion {
    var frame: CGRect?
}

extension EnvironmentValues {
    @Entry var homeFaceSwipeExclusion: HomeFaceSwipeExclusion? = nil
}

#if os(iOS)
/// 横向翻页与纵向滚动同时识别，内部的横向内容由它自己的手势接管。
private struct HomeFaceSwipeContainer<Content: View>: View {
    let enabled: Bool
    let selectionID: String
    let canMove: (CGFloat) -> Bool
    let onMove: (CGFloat) -> Void
    let onProgress: (CGFloat, CGFloat) -> Void
    /// 正往哪边划(-1 左、1 右,没在划是 nil)。外面据此提前备好滑出去的转场:
    /// 被拿掉的视图用的是它最后一次画出来时挂着的转场,等松手再定就来不及了。
    let onDirectionChange: (CGFloat?) -> Void
    @ViewBuilder let content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0
    @State private var width: CGFloat = 0
    @State private var exclusion = HomeFaceSwipeExclusion()
    @State private var reportedDirection: CGFloat?

    var body: some View {
        content
            .environment(\.homeFaceSwipeExclusion, exclusion)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .offset(x: offset)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                width = newWidth
            }
            .gesture(HorizontalPageSwipeGesture(
                enabled: enabled,
                exclusion: selectionID == ListeningSpace.radio.rawValue ? exclusion : nil,
                onEvent: handle
            ))
            .onChange(of: selectionID) { _, _ in
                // 手势容器在换页时常驻；每次选择改变都归零，快速切回旧栏目也不会复用残留偏移。
                withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
                    offset = 0
                }
                reportedDirection = nil
            }
            .onChange(of: enabled) { _, value in
                if !value { settle() }
            }
            .onDisappear { settle() }
    }

    private func handle(_ event: HorizontalPageSwipeGesture.Event) {
        switch event {
        case .changed(let translation):
            offset = reduceMotion ? 0 : translation * (canMove(translation) ? 1 : 0.16)
            onProgress(canMove(translation) ? translation : 0, width)
            if translation != 0 { report(translation < 0 ? -1 : 1) }
        case .ended(let translation, let velocity):
            if canMove(translation),
               HomeFaceSwipePolicy.exits(translationX: Double(translation), velocityX: Double(velocity)) {
                onMove(translation)
            } else {
                settle()
            }
        case .cancelled:
            settle()
        }
    }

    private func report(_ direction: CGFloat?) {
        guard direction != reportedDirection else { return }
        reportedDirection = direction
        onDirectionChange(direction)
    }

    private func settle() {
        report(nil)
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
            offset = 0
            onProgress(0, width)
        }
    }
}

/// UIKit 的横向拖动手势:只在横着起手时接手,和页面的上下滚动同时识别;
/// 在横滑的一排里(播客「继续收听」、放不下时的筛选条)和电台大卡上起手的不接,让它们自己左右滑。
struct HorizontalPageSwipeGesture: UIGestureRecognizerRepresentable {
    enum Event {
        case changed(CGFloat)
        case ended(CGFloat, velocity: CGFloat)
        case cancelled
    }

    var enabled = true
    var exclusion: HomeFaceSwipeExclusion? = nil
    var respectsLibraryGestures = false
    let onEvent: (Event) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        let coordinator = Coordinator(exclusion: exclusion)
        coordinator.respectsLibraryGestures = respectsLibraryGestures
        return coordinator
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.minimumNumberOfTouches = 1
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = enabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.respectsLibraryGestures = respectsLibraryGestures
        context.coordinator.exclusion = exclusion
        recognizer.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        guard let view = recognizer.view else { return }
        let translation = recognizer.translation(in: view).x
        switch recognizer.state {
        case .began, .changed:
            onEvent(.changed(translation))
        case .ended:
            onEvent(.ended(translation, velocity: recognizer.velocity(in: view).x))
        case .cancelled, .failed:
            onEvent(.cancelled)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var exclusion: HomeFaceSwipeExclusion?
        var respectsLibraryGestures = false
        /// 这一次按下的时刻:按住一会儿才动的是长按菜单或拖动排序。
        private var touchDownTime: TimeInterval = 0

        init(exclusion: HomeFaceSwipeExclusion?) {
            self.exclusion = exclusion
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touchDownTime = touch.timestamp
            if let frame = exclusion?.frame, frame.contains(touch.location(in: nil)) { return false }
            if respectsLibraryGestures, let window = touch.window,
               LibrarySectionPagingPolicy.startsInEdgeExclusion(
                   startX: Double(touch.location(in: window).x),
                   containerWidth: Double(window.bounds.width),
                   isRightToLeft: window.effectiveUserInterfaceLayoutDirection == .rightToLeft
               ) {
                return false
            }
            var view = touch.view
            while let current = view {
                if let scrollView = current as? UIScrollView,
                   scrollView.contentSize.width > scrollView.bounds.width + 1 {
                    return false
                }
                view = current.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let recognizer = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = recognizer.view else { return false }
            let translation = recognizer.translation(in: view)
            let velocity = recognizer.velocity(in: view)
            return HomeFaceSwipePolicy.shouldBegin(
                translationX: Double(translation.x),
                translationY: Double(translation.y),
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y),
                heldBeforeMove: ProcessInfo.processInfo.systemUptime - touchDownTime
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            respectsLibraryGestures && otherGestureRecognizer is SongRowPanRecognizer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard respectsLibraryGestures, #available(iOS 26, *) else { return false }
            // 分类内容的横划先翻页；系统的边缘返回仍能从保留的起手区域触发。
            var responder: UIResponder? = gestureRecognizer.view
            while let current = responder {
                if let controller = current as? UIViewController,
                   let navigation = (controller as? UINavigationController) ?? controller.navigationController {
                    return otherGestureRecognizer === navigation.interactiveContentPopGestureRecognizer
                }
                responder = current.next
            }
            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let scrollView = otherGestureRecognizer.view as? UIScrollView else { return false }
            return otherGestureRecognizer === scrollView.panGestureRecognizer
        }
    }
}
#endif

private struct HomeRadioStationsPage: View {
    var body: some View {
        RadioStationsView()
            #if os(iOS)
            .minimalNavigationDetail()
            #endif
    }
}

/// 首页电台面顶上那张大卡。单独成视图:左右切台只重画这张卡,不让整个首页跟着重算;
/// 播放状态也只在这里观察。台名只排一行、下面那行说明始终占一行,
/// 有的台带格式码率、有的台名长,卡片高度都不变,切台时下面的电台墙不跟着上下跳。
private struct HomeRadioSpotlightCard: View {
    @Binding var selectedStationID: String?
    let stations: [RadioStation]
    let usesPadMetrics: Bool
    let onToggle: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.pmHeightClass) private var heightClass
    @AppStorage(HomeRadioWallPreferences.showsStreamInfoKey) private var showsStreamInfo = true
    @Environment(\.homeFaceSwipeExclusion) private var swipeExclusion

    private var selectedStation: RadioStation? {
        if let selectedStationID,
           let selected = stations.first(where: { $0.id == selectedStationID }) {
            return selected
        }
        if let current = player.currentRadioStation,
           stations.contains(where: { $0.id == current.id }) {
            return current
        }
        return stations.first
    }

    var body: some View {
        if let station = selectedStation {
            card(station)
        }
    }

    private func select(relativeTo station: RadioStation, offset: Int) {
        guard stations.count > 1,
              let index = stations.firstIndex(where: { $0.id == station.id }) else { return }
        selectedStationID = stations[(index + offset + stations.count) % stations.count].id
    }

    private func card(_ station: RadioStation) -> some View {
        let isCurrent = player.currentRadioStation?.id == station.id
        let isPlaying = isCurrent && (player.isPlaying || player.isLoading)
        let streamInfo = showsStreamInfo ? station.streamInfoSummary : nil
        let subtitle = isCurrent ? (player.radioMetadataTitle ?? streamInfo) : streamInfo

        return VStack(alignment: .leading, spacing: heightClass.value(14, compact: 10)) {
            HStack(spacing: 20) {
                RadioStationArtworkView(
                    station: station,
                    size: usesPadMetrics ? 126 : heightClass.value(106, compact: 76),
                    cornerRadius: 20
                )
                .shadow(color: .black.opacity(0.2), radius: 10, y: 5)
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }

                // 卡片按有说明那一行时的高度排(下面那份看不见的只用来撑高),切台时下面的电台墙不跟着
                // 上下跳(#320);没有说明的台收起这一行,多出来的高度分到上下两头,台名和按键之间
                // 不再空出一大截(#336)。
                ZStack(alignment: .leading) {
                    textColumn(station, subtitle: subtitle ?? " ", isPlaying: isPlaying)
                        .hidden()
                        .accessibilityHidden(true)
                    // 只取自己的高度居中摆,不跟着撑满:撑满时 Spacer 又会把按键推到底、空出那一截。
                    textColumn(station, subtitle: subtitle, isPlaying: isPlaying)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(heightClass.value(18, compact: 14))
        // 左边多留一点,封面不贴着卡片左缘,和右边「1 / 29」外侧的空白看着匀(#336)。
        .padding(.leading, 6)
        .frame(
            maxWidth: .infinity,
            minHeight: heightClass.value(142, compact: 110),
            alignment: .leading
        )
        .background {
            backdrop
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .simultaneousGesture(
            DragGesture(minimumDistance: 24).onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.25 else { return }
                select(relativeTo: station, offset: value.translation.width < 0 ? 1 : -1)
            }
        )
        // 在这张卡上左右划是切台,不是划回「全部」。
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            swipeExclusion?.frame = frame
        }
        .pmAnimation(.contentAppear, value: station.id)
    }

    private func textColumn(_ station: RadioStation, subtitle: String?, isPlaying: Bool) -> some View {
        let currentIndex = stations.firstIndex(where: { $0.id == station.id }) ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                // 只有真在播才亮红点 LIVE。无条件亮着的话，没播放时
                // 卡片也在说"正在直播"，跟底部播放条自相矛盾。
                if isPlaying {
                    Circle()
                        .fill(.red)
                        .frame(width: 7, height: 7)
                    Text("live_badge")
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                } else {
                    Image(systemName: "radio")
                        .font(.system(size: 10, weight: .semibold))
                    Text("radio_title")
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                }
                Spacer()
                Text("\(currentIndex + 1) / \(stations.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
            }

            Text(station.name)
                .font(.title3.weight(.bold))
                .lineLimit(1)

            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
            }

            Spacer(minLength: 2)

            HStack(spacing: 10) {
                Button {
                    select(relativeTo: station, offset: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(.white.opacity(0.14), in: Circle())
                .disabled(stations.count < 2)
                .accessibilityLabel("radio_previous_station")

                Button {
                    onToggle(station)
                } label: {
                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        .frame(width: 38, height: 38)
                        .contentTransition(.symbolEffect(.replace))
                        .pmAnimation(.control, value: isPlaying)
                }
                .buttonStyle(.plain)
                .foregroundStyle(ListeningSpace.radio.backdropTint)
                .background(.white, in: Circle())
                .accessibilityLabel(isPlaying ? "radio_stop" : "play")

                Button {
                    select(relativeTo: station, offset: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(.white.opacity(0.14), in: Circle())
                .disabled(stations.count < 2)
                .accessibilityLabel("radio_next_station")
            }
        }
    }

    /// 电台这一面跟电台的颜色(颜色和图标里电台那一项),不跟 App 主题色:
    /// 主题跟随封面时,这张卡不该随正在放的歌变色(#313)。
    private var backdrop: some View {
        ZStack {
            ListeningSpace.radio.backdropTint
            LinearGradient(
                colors: [ListeningSpace.radio.glyphTileTint.opacity(0.76), .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Color.black.opacity(0.08)
        }
    }
}

enum HomeRadioWallPreferences {
    /// 电台卡片名字下面那行格式与码率要不要显示(首页电台墙与上面那张大卡)。
    /// 正在播的那张照旧显示节目标题。
    static let showsStreamInfoKey = "primuse.home.radioShowsStreamInfo"
}

/// 首页电台态的「我的电台」墙，全部电台都在这里。
///
/// 照歌曲列表的做法拆成单独的视图并按电台清单判等：清单不变，首页因为播放
/// 状态、资料库刷新而重算时，这面墙不跟着重新描述；播放状态由每张卡片自己
/// 观察。音乐源镜像进来的台可能上千个，懒加载网格只建可见区里的卡片。
private struct HomeRadioWall: View, @MainActor Equatable {
    let stations: [RadioStation]
    let totalStationCount: Int
    let cardSurface: Color
    let onSelect: (RadioStation) -> Void
    let onAdd: () -> Void

    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage(HomeRadioWallPreferences.showsStreamInfoKey) private var showsStreamInfo = true

    /// 电台清单来自电台存储的排序缓存，没变化时是同一块数组存储，这里的比较
    /// 不会逐个比电台。
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stations == rhs.stations && lhs.totalStationCount == rhs.totalStationCount
            && lhs.cardSurface == rhs.cardSurface
    }

    /// iPad 等宽屏:默认列宽,按宽度多排几列。
    private static let regularLayout = RadioStationArtworkGridLayout()

    /// 手机竖屏排三列(375 宽也是),和书架、收藏页一样:两列时每张台标近两百点,
    /// 大屏手机一屏只看得见四个台(#155)。
    private static let compactWidthLayout = RadioStationArtworkGridLayout(
        minimumItemWidth: 100,
        maximumItemWidth: 170
    )

    /// 手机横屏下同样的列宽会让一排封面吃掉大半个视口。放低最小列宽让一排多放
    /// 两张，再给列宽封顶，一屏就能看全一整排还露出下一排的开头。
    private static let compactHeightLayout = RadioStationArtworkGridLayout(
        minimumItemWidth: 116,
        maximumItemWidth: 150
    )

    /// 标题始终预留两行，副标题再占一行。这样长台名可以自然换行，
    /// 短台名也不会把下一排封面提高。手机横屏留不下两行标题，收成一行。
    private var captionHeight: CGFloat {
        heightClass.value(59, compact: 42)
    }

    private var titleLineLimit: Int {
        heightClass.pick(2, compact: 1)
    }

    var body: some View {
        let wideLayout = sizeClass == .compact ? Self.compactWidthLayout : Self.regularLayout
        let layout = heightClass.pick(wideLayout, compact: Self.compactHeightLayout)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("home_radio_wall_title")
                    .font(.title3.weight(.bold))
                Spacer()
                // 跟电台自己的颜色走:不设时继承 App 主题色,主题跟随封面时会变成此刻在播的歌的颜色。
                NavigationLink {
                    HomeRadioStationsPage()
                } label: {
                    Text(String(
                        format: String(localized: "home_radio_wall_manage %lld"),
                        totalStationCount
                    ))
                    .font(.subheadline.weight(.medium))
                }
                .tint(RadioSpacePalette.accent)
                // 格式与码率一点就切(和书架的版式键一样),不再套一层只有一项的菜单。
                Button {
                    pmWithAnimation(.control) { showsStreamInfo.toggle() }
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showsStreamInfo ? RadioSpacePalette.accent : Color.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("home_radio_wall_stream_info"))
                .accessibilityAddTraits(showsStreamInfo ? .isSelected : [])
                .accessibilityIdentifier("home.radioWall.streamInfo")
            }
            .padding(.horizontal, 20)

            // 竖屏手机纵向有的是空间，横向反而最窄。原来做成横滑一排，
            // 结果是下面大片留白、电台却挤在一条窄带里还看不全名字。
            // 改成网格：手机排 3 列，宽屏自动扩展更多列并向下自然延伸。
            LazyVGrid(
                columns: [GridItem(
                    .adaptive(
                        minimum: CGFloat(layout.minimumItemWidth),
                        maximum: CGFloat(layout.maximumItemWidth)
                    ),
                    spacing: CGFloat(layout.spacing)
                )],
                alignment: .leading,
                spacing: 16
            ) {
                ForEach(stations) { station in
                    HomeRadioWallCard(
                        station: station,
                        captionHeight: captionHeight,
                        titleLineLimit: titleLineLimit,
                        showsStreamInfo: showsStreamInfo,
                        onSelect: onSelect
                    )
                }
                addCard
            }
            .padding(.horizontal, CGFloat(layout.horizontalPadding))
            // iPhone Duo 竖栏:最右一列台标伸进竖栏,系统的玻璃胶囊浮在上面。
            .pmCoversExtendUnderVerticalBar()
        }
    }

    private var addCard: some View {
        Button {
            onAdd()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(cardSurface)
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    .primary.opacity(0.12),
                                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                                )
                        }

                    VStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.system(size: 24, weight: .medium))
                        Text("radio_batch_add_title")
                            .font(.caption)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)

                Color.clear
                    .frame(height: captionHeight)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.pmPressable)
    }
}

/// 电台墙上的一张卡。播放状态在卡片自己的 body 里读：换台只重画新旧两张，
/// 节目标题更新只重画正在播的那张，而不是整面墙。
private struct HomeRadioWallCard: View {
    let station: RadioStation
    let captionHeight: CGFloat
    let titleLineLimit: Int
    let showsStreamInfo: Bool
    let onSelect: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let isCurrent = player.currentRadioStation?.id == station.id
        let isPlaying = isCurrent && (player.isPlaying || player.isLoading)
        let streamInfo = showsStreamInfo ? station.streamInfoSummary : nil
        let subtitle = isCurrent ? (player.radioMetadataTitle ?? streamInfo) : streamInfo

        Button {
            onSelect(station)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                // 用空白容器决定几何尺寸，避免长图的原始宽高比反过来撑大网格列。
                // 台标是 logo 而不是照片，完整显示比填满后裁掉文字更重要。
                Color.clear
                    .frame(maxWidth: .infinity)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        RadioStationArtworkContent(
                            station: station,
                            decodeSize: 320,
                            contentMode: .fit
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    // 整面墙都是电台，没在播的卡不再标「电台」；只有正在播的那张亮红色 LIVE。
                    .overlay(alignment: .topLeading) {
                        if isPlaying {
                            Text("live_badge")
                                .font(.system(size: 9.5, weight: .bold))
                                .tracking(0.8)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.red.opacity(0.9), in: RoundedRectangle(cornerRadius: 5))
                                .padding(9)
                                .transition(.opacity)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(isCurrent ? RadioSpacePalette.accent : .clear, lineWidth: 2)
                    }
                    // 选中描边看 isCurrent, 徽标看 isPlaying —— 暂停当前台时只有
                    // 后者会变, 两个值各挂一次才不会有一边硬切。
                    .pmAnimation(.hover, value: isCurrent)
                    .pmAnimation(.hover, value: isPlaying)

                // 名字长短不一，固定文字区高度让同一行的卡底边齐平。
                VStack(alignment: .leading, spacing: 3) {
                    Text(station.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(titleLineLimit, reservesSpace: true)
                        .multilineTextAlignment(.leading)

                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: captionHeight,
                    maxHeight: captionHeight,
                    alignment: .topLeading
                )
            }
            .contentShape(.rect)
        }
        .buttonStyle(.pmPressable)
    }
}

/// 首页的两种展示模式。翻面只切换首页内容，不改变当前音乐或电台的播放状态。
struct HomeView: View {
    var switchToSettingsTab: (() -> Void)?
    let model: Model
    let openLibrarySongs: () -> Void
    /// 由「设置 › 外观 › 界面编辑」嵌入时为 true：去掉自己的导航栈与工具栏，
    /// 每个区块套上编辑操作条，内容本身不可点 —— 编辑的是版面，不是内容。
    var editorMode = false
    /// Home cards and "see all" links that lead into radio or spoken word.
    var openListeningSpace: ((ListeningSpace) -> Void)? = nil
    var initialSnapshotCache = HomeInitialSnapshotCacheStore.shared
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(CoverTintProvider.self) private var tintProvider
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(RadioStationsStore.self) private var radioStationsStore
    #if os(iOS)
    @Environment(\.appNavigationMode) private var appNavigationMode
    @Environment(\.openLibraryDestination) private var openLibraryDestination
    @Environment(\.minimalPageSwitchMotion) private var pageSwitchMotion
    #endif

    /// iOS 的迷你条由标签页外层统一让位（`legacyMiniPlayerClearance`），这里只留基线间距；macOS 沿用原值。
    private var bottomChromeClearance: CGFloat {
        #if os(iOS)
        16
        #else
        100
        #endif
    }

    /// 音乐态是否有内容可展示。电台不再计入 —— 它有独立模式，光有电台
    /// 不该让音乐态藏起"去添加音乐源"的引导。
    private var hasContent: Bool {
        model.snapshot.hasContent
    }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return String(localized: "greeting_morning")
        case 12..<18: return String(localized: "greeting_afternoon")
        case 18..<22: return String(localized: "greeting_evening")
        default: return String(localized: "greeting_night")
        }
    }

    @Environment(AppUpdateChecker.self) private var updateChecker
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.playerCoversContent) private var playerCoversContent
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    /// iPhone 才在宽画布(Duo 内屏横握)上把区块排成两栏,iPad 保持原样。
    @Environment(\.pmIsPhoneIdiom) private var isPhoneIdiom
    /// 首页滚动区的尺寸,决定要不要排成两栏。
    @State private var homeCanvasSize: CGSize = .zero
    /// 折叠屏上根视图写入的窗口尺寸(与尺寸等级同一次更新);其它设备为 nil。
    @Environment(\.pmWindowCanvasSize) private var windowCanvasSize
    @State private var showUpdateSheet: Bool = false
    @State private var selectedHomeRadioID: String?
    @State private var pendingInsecureHomeStation: RadioStation?
    /// 顶上筛选胶囊选中的那一类,空串是「全部」。记在本机:听书的人退出再进来仍停在有声,
    /// 电台、播客同理。不进 iCloud 同步的首页布局 —— 各台设备各听各的。
    @AppStorage("primuse.home.filter") private var storedHomeFilter = ""

    private var homeFilter: ListeningSpace? {
        get { ListeningSpace(rawValue: storedHomeFilter) }
        nonmutating set { storedHomeFilter = newValue?.rawValue ?? "" }
    }
    @AppStorage("primuse.home.showRadio") private var showRadioOnHome = true
    @State private var showRadioBatchAdd = false
    @State private var isHomeVisible = false
    @State private var startupPlayback = LibraryStartupPlaybackCoordinator()
    /// 文件夹的钉选管理原本挂在设置那张列表上，那张列表已被界面编辑取代，
    /// 入口跟着搬到文件夹这一块的操作条里，免得整个功能没了去处。
    @State private var showsFolderManager = false
    /// 编辑态里「电台」「有声书」两块的挑选页。
    @State private var spotlightManagerSection: HomeSectionKind?
    @State private var showsListeningIntentManager = false
    /// 没有对应胶囊时,卡片上的「全部」「书架」推进来的那一页。
    @State private var pushedSpacePage: ListeningSpace?

    /// 筛选胶囊的顺序与显隐,在首页编辑的「顶部切换」里调。
    @AppStorage(HomeFilterBarConfiguration.storageKey) private var homeFilterBarRawValue = ""
    @AppStorage(HomeFilterBarConfiguration.showsLibrarySectionsKey) private var showsLibrarySections = false
    /// 没调过「顶部切换」时,「环境音」那颗跟着资料库里这个分类收没收起(`AmbientHomeFilterChip`)。
    @AppStorage(LibraryDisplayConfiguration.hiddenSectionsKey) private var hiddenLibrarySectionsRawValue = ""
    @AppStorage(HomeSubtabPresentation.pullDownKey) private var subtabPullDown = false
    @AppStorage(HomeSubtabPresentation.doubleTapKey) private var subtabDoubleTap = false
    @State private var expandedSubtabSpaces: Set<String> = []
    @State private var radioFolderScope: RadioStationFilter.FolderScope = .all
    @State private var radioActiveTags: Set<String> = []
    @State private var spokenShelfSection: SpokenWordShelfSection = .all
    @State private var showsFilterBarEditor = false

    /// 筛选胶囊有哪几颗、什么顺序(`HomeFilterBarConfiguration`)。没调过「顶部切换」时,
    /// 电台、有声、播客分别跟着首页编辑里「电台」「有声书」「播客更新」几块的开关走,环境音跟着资料库里那个分类;
    /// 调过之后只认那里,区块收起了胶囊照样常驻。有声还要真有有声内容、环境音还要分得出又真有环境音
    /// (没有电台时筛出来的是添加电台的入口,没订阅播客时是发现入口);只剩一颗时整排不出现。
    /// 极简导航的顶栏自带电台、有声分类,不摆这一排。
    private var homeFilterSpaces: [ListeningSpace] {
        guard !editorMode else { return [] }
        #if os(iOS)
        guard appNavigationMode != .minimal else { return [] }
        #endif
        return HomeFilterBarConfiguration.decode(homeFilterBarRawValue).visibleSpaces(
            sectionShown: isFilterSectionShown,
            isAvailable: isFilterSpaceAvailable
        )
    }

    /// 这一类当下筛不筛得出东西。打开了却不出现的环境音,「顶部切换」那一行写明原因。
    private func isFilterSpaceAvailable(_ space: ListeningSpace) -> Bool {
        switch space {
        case .spokenWord:
            LibraryStartupNavigationHint.showsSpokenWord(
                isReady: library.isReady, hasSpokenWord: library.hasSpokenWordContent,
                enabledSourceIDs: startupSourceIDs
            )
        case .ambient:
            AmbientHomeFilterChip.blocker(
                separatesAmbient: SpokenWordStore.shared.separatesAmbient,
                hasContent: library.hasAmbientContent
            ) == nil
        default: true
        }
    }

    /// 没调过「顶部切换」时,每颗胶囊跟着首页里哪一块的开关走;环境音没有首页区块,跟着资料库分类。
    private func isFilterSectionShown(_ space: ListeningSpace) -> Bool {
        switch space {
        case .music: true
        case .radio: showRadioOnHome
        case .spokenWord: showAudiobooks
        case .podcast: showPodcasts
        case .ambient:
            AmbientHomeFilterChip.isShownWhileFollowing(
                librarySectionHidden: LibraryDisplayConfiguration.decodeHiddenSections(hiddenLibrarySectionsRawValue)
                    .contains(.ambient)
            )
        }
    }

    /// 实际生效的筛选。选中的那一类没了(关掉了首页电台、书都移走了)就回到全部。
    private var activeHomeFilter: ListeningSpace? {
        guard let homeFilter, homeFilterSpaces.contains(homeFilter) else { return nil }
        return homeFilter
    }

    private var showsMusicHomeSnapshot: Bool {
        editorMode || activeHomeFilter == nil || activeHomeFilter == .music
    }

    /// 首页卡片上的「全部」「书架」:外壳接管时交给外壳;有那颗胶囊就在首页筛出那一类,
    /// 胶囊被关掉了(接着听、在听的书仍可能指向它)就直接推进电台页或书架页。
    private func openSpace(_ space: ListeningSpace) {
        if let openListeningSpace {
            openListeningSpace(space)
        } else if homeFilterSpaces.contains(space) {
            setHomeFilter(space)
        } else if space != .music, !editorMode {
            pushedSpacePage = space
        }
    }

    /// 是不是该按 iPad 那档取尺寸与条目数。
    ///
    /// 大屏手机横屏也是常规宽度,只看宽度会把 iPad 的大卡片、成倍的条目数
    /// 搬进一个只有四百来点高的视口 —— 同一个 App 在两台手机上长成两副样子。
    /// 常规宽度还得配上常规高度才算 iPad。
    ///
    /// iPhone(iPhone Duo 内屏竖握)还要画布真有内屏那么宽:展开的那一刻尺寸等级已经变成常规,
    /// 量出来的尺寸可能还是外屏的,这一帧照外屏的样子排,不先闪一下 iPad 的大卡片单栏。
    /// 还没量到尺寸(刚出现)时照旧按尺寸等级。
    private var usesPadMetrics: Bool {
        let canvasWidth = homeCanvas.width
        return sizeClass == .regular && !heightClass.isCompact && !usesTwoColumnHome
            && (!isPhoneIdiom || canvasWidth <= 0 || canvasWidth >= Self.phonePadMetricsMinimumWidth)
    }

    /// iPhone 上按 iPad 那档取值的最窄画布:iPhone Duo 内屏竖握(约 626–669)够,外屏(466 以内)不够。
    private static let phonePadMetricsMinimumWidth: CGFloat = 600

    /// 判断栏数用的画布:折叠屏上用根上和尺寸等级同一次更新的窗口尺寸(展开第一帧就按两栏排),
    /// 拿不到时(普通 iPhone、iPad、Mac)用量出来的滚动区尺寸。
    private var homeCanvas: CGSize {
        windowCanvasSize ?? homeCanvasSize
    }

    /// 宽画布(Duo 内屏横握)上区块排成两栏,每栏按手机的尺寸取值 —— 像「音乐」那样,
    /// 外屏的竖向单栏在内屏变宽时重排,内容与顺序不变。编辑态始终单栏。
    private var usesTwoColumnHome: Bool {
        let canvas = homeCanvas
        return !editorMode && WideCanvasColumnsPolicy.usesTwoColumns(
            isPhone: isPhoneIdiom,
            isRegularWidth: sizeClass == .regular,
            isCompactHeight: heightClass.isCompact,
            width: Double(canvas.width),
            height: Double(canvas.height)
        )
    }

    private var homeScrollContent: some View {
        ScrollViewReader { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    #if os(iOS)
                    if editorMode {
                        librarySectionTabsEditorRow
                    }
                    #endif
                    let spaces = homeFilterSpaces
                    if !spaces.isEmpty {
                        HomeSpaceFilterBar(
                            spaces: spaces,
                            selection: activeHomeFilter,
                            labelStyle: homeFilterConfiguration.labelStyle,
                            appearance: homeFilterConfiguration.appearance,
                            monochrome: homeFilterConfiguration.monochrome,
                            motion: homeSwipeMotion
                        ) { space in
                            // 再点一次选中的那颗(或它上面的 ✕)回到全部。
                            setHomeFilter(activeHomeFilter == space ? nil : space)
                        }
                        // iPhone Duo 竖栏:静止时就在竖排状态栏旁边,横滑的筛选胶囊停在竖栏前,不滑到时间和电量底下。
                        .pmPinnedRowStopsAtVerticalBar()
                        .id(Self.homeTopAnchor)
                        #if os(iOS)
                        .gesture(HomeSubtabPullGesture(enabled: canPresentSubtabs && subtabPullDown) { expanded in
                            setSubtabsExpanded(expanded)
                        })
                        .accessibilityActions {
                            if canPresentSubtabs, subtabPresentation.usesGestures {
                                Button("home_show_library_sections") { setSubtabsExpanded(true) }
                            }
                        }
                        #endif
                    }

                    #if os(iOS)
                    if canPresentSubtabs, subtabsAreVisible {
                        homeSubtabs
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    #endif

                    LibraryStartupPlaybackFeedback(coordinator: startupPlayback)

                    // 换场时新旧两面叠在同一处:直接放在 VStack 里,被拿掉的那一面换场途中还占着位置,
                    // 新的一面先被挤到它下面,滑进来时就不是并排的了。
                    homeFace {
                        ZStack(alignment: .topLeading) {
                            homePageContent
                                .frame(minHeight: max(homeCanvasSize.height - 120, 200), alignment: .topLeading)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("home.page." + (activeHomeFilter?.rawValue ?? "overview"))
                                .id(activeHomeFilter?.rawValue ?? "overview")
                                .transition(homeFaceTransition)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.bottom, bottomChromeClearance)
                .pmAnimation(.contentAppear, value: model.isPrepared)
            }
            // 下拉就去问一遍各服务器源有没有新歌,有就在后台同步;编辑版面时不接这个手势。
            .serverCatalogPullToRefresh(isEnabled: !editorMode, shouldRefresh: { homeOverviewPull.shouldRefresh() })
            .homePullToOverview(state: homeOverviewPull, isEnabled: !editorMode && activeHomeFilter != nil) {
                setHomeFilter(nil)
            }
            // iPhone Duo 竖栏：文字行和按钮停在竖栏左侧，横滑卡片和封面网格铺到屏幕右缘，系统的玻璃胶囊浮在上面。
            .pmExtendsUnderVerticalBar()
            .scrollPosition($homeScrollPosition)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, value in
                homeScrollMemory.currentY = value
            }
            .onChange(of: activeHomeFilter) { _, filter in
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    homeScrollPosition.scrollTo(y: homeScrollMemory.offsets[filter?.rawValue ?? "overview"] ?? 0)
                }
            }
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            homeCanvasSize = size
        }
    }

    private var homeDataObservedContent: some View {
        homeScrollContent
        .task(id: library.isReady ? nil : startupSourceIDs) {
            await refreshHomeSnapshotAfterPresentationIfNeeded()
        }
        .background {
            HomeLibraryRevisionObserver(
                onLibraryRevisionChange: scheduleDebouncedHomeRefresh,
                onPlaylistRevisionChange: refreshHomeSnapshotForPlaylistChange,
                onScanningChange: updateLibraryScanning
            )
            if library.isReady || library.readableCatalogReader != nil, showsMusicHomeSnapshot, !playerCoversContent,
               showFolders || showListeningRanking {
                HomeDiscoveryObserver(model: model.discovery)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primusePlaybackHistoryDidChange)) { _ in
            refreshHomeSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseListeningStatsDidChange)) { _ in
            refreshHomeSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            refreshHomeSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            refreshHomeSnapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            tintProvider.invalidateArtwork(from: note)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            tintProvider.invalidateArtwork(from: note)
        }
    }

    private var homeSettingsObservedContent: some View {
        homeDataObservedContent
        .onChange(of: quickAccessRawValue) { _, _ in
            // Quick access is part of the cached home snapshot. Without an
            // explicit refresh, edits made in Library remained invisible
            // until another library revision happened to arrive.
            refreshHomeSnapshot()
        }
        .onChange(of: subtabPresentation) { _, _ in
            expandedSubtabSpaces.removeAll()
        }
        .onChange(of: showsLibrarySections) { _, enabled in
            expandedSubtabSpaces.removeAll()
            if !enabled {
                radioFolderScope = .all
                radioActiveTags = []
                spokenShelfSection = .all
            }
        }
        .onChange(of: LibraryFavoritesStore.shared.revision) { _, _ in
            // 收藏的专辑 / 艺人记在喜欢的账本里，详情页点一下心就该在首页收藏区出现。
            refreshHomeSnapshot()
        }
        .onChange(of: showsExternalAlbums) { _, _ in
            model.snapshot.recentlyAddedAlbums = []
            refreshHomeSnapshot()
        }
        .onChange(of: showForYou) { _, _ in
            refreshHomeSnapshot()
        }
    }

    private var observedHomeContent: some View {
        homeSettingsObservedContent
        .onAppear {
            isHomeVisible = true
            isSceneActive = scenePhase == .active
            startupPlayback.setContext(isVisible: true, isActive: isSceneActive)
        }
        .onChange(of: LibraryStartupPlaybackCoordinator.intent(of: player)) { _, intent in
            startupPlayback.cancelIfSuperseded(by: intent)
        }
        .onChange(of: startupSourceIDs) { _, _ in startupPlayback.cancel() }
        .onChange(of: activeHomeFilter) { _, _ in
            startupPlayback.cancel()
            refreshCoordinator.cancelAll()
            if showsMusicHomeSnapshot {
                Task { await refreshHomeSnapshotAfterPresentationIfNeeded() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            isSceneActive = phase == .active
            startupPlayback.setContext(isVisible: isHomeVisible, isActive: isSceneActive)
            if phase == .active {
                guard isHomeVisible, needsHomeRefreshWhenActive else { return }
                needsHomeRefreshWhenActive = false
                if model.isPrepared {
                    scheduleDebouncedHomeRefresh()
                } else {
                    Task { await refreshHomeSnapshotAfterPresentationIfNeeded() }
                }
            } else {
                needsHomeRefreshWhenActive = true
                refreshCoordinator.cancelAll()
            }
        }
        .onChange(of: playerCoversContent) { _, covered in
            if covered {
                needsHomeRefreshWhenActive = true
                refreshCoordinator.cancelAll()
            } else if isHomeVisible, isSceneActive, needsHomeRefreshWhenActive {
                needsHomeRefreshWhenActive = false
                Task { await refreshHomeSnapshotAfterPresentationIfNeeded() }
            }
        }
        .onDisappear {
            isHomeVisible = false
            startupPlayback.setContext(isVisible: false, isActive: false)
            refreshCoordinator.cancelAll()
        }
    }

    var body: some View {
        Group {
            if editorMode {
                observedHomeContent
                    .sheet(isPresented: $showsFolderManager) {
                        NavigationStack { HomeFolderManagementView() }
                    }
                    .sheet(item: $spotlightManagerSection) { section in
                        NavigationStack { HomeSpotlightManagementView(section: section) }
                    }
                    .sheet(isPresented: $showsListeningIntentManager) {
                        NavigationStack { ListeningIntentsManagementSheet() }
                    }
            } else {
                navigationRoot
            }
        }
        .environment(model.discovery)
    }

    private var navigationRoot: some View {
        NavigationStack {
            observedHomeContent
            .navigationTitle("home_title")
            .toolbarTitleDisplayMode(.inlineLarge)
            // iPhone Duo 竖栏时标题带很薄，滚上去的卡片不能和「首页」叠字。
            .pmVerticalBarTitleEdge()
            #if os(iOS)
            .minimalNavigationRoot(page: .home)
            .background {
                HomeTabDoubleTapObserver(enabled: canPresentSubtabs && subtabDoubleTap && isHomeVisible) {
                    let expanded = !subtabsAreVisible
                    setSubtabsExpanded(expanded)
                    if expanded { homeScrollPosition.scrollTo(y: 0) }
                }
            }
            .navigationDestination(for: HomeHeroRecommendationDestination.self) { destination in
                switch destination {
                case .albums:
                    HomeHeroRecommendationDetail(model: heroRecommendations.albums, content: .albums)
                        .minimalNavigationDetail()
                case .songs(let theme):
                    HomeHeroRecommendationDetail(model: heroRecommendations.collection(theme), content: .songs)
                        .minimalNavigationDetail()
                }
            }
            #endif
            .sheet(isPresented: $showRadioBatchAdd) {
                RadioBatchAddView()
            }
            .navigationDestination(item: $pushedSpacePage) { space in
                if space == .radio {
                    HomeRadioStationsPage()
                } else if space == .podcast {
                    PodcastLibraryView()
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                } else if space == .ambient {
                    AmbientSoundsView()
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                } else {
                    SpokenWordLibraryView()
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                }
            }
            .podcastRouteDestinations()
            .podcastNavigationDestinations(podcastNavigation)
            .navigationDestination(for: Album.self) {
                AlbumDetailView(album: $0)
                    .mediaZoomDestination(.album, id: $0.id)
            }
            .navigationDestination(for: Artist.self) {
                ArtistDetailView(artist: $0)
                    .mediaZoomDestination(.artist, id: $0.id)
            }
            .navigationDestination(for: Playlist.self) {
                PlaylistDetailView(playlist: $0)
                    .mediaZoomDestination(.playlist, id: $0.id)
            }
            .navigationDestination(for: SmartPlaylist.self) {
                SmartPlaylistDetailView(smartPlaylistID: $0.id)
            }
            .navigationDestination(for: HomeLibraryPage.self) { page in
                switch page {
                case .recentAlbum(let id):
                    libraryPageWhenReady {
                        if let album = library.visibleAlbum(id: id) {
                            AlbumDetailView(album: album)
                                .mediaZoomDestination(.album, id: id)
                        } else {
                            ContentUnavailableView("no_albums", systemImage: "square.stack")
                        }
                    }
                case .recentlyAddedAlbums:
                    libraryPageWhenReady { RecentlyAddedAlbumsView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                case .quickAccess:
                    FavoriteCollectionView()
                        .navigationTitle(Text("library_quick_access"))
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        .minimalNavigationDetail()
                        #endif
                case .musicVideos:
                    libraryPageWhenReady { MusicVideoLibraryView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                }
            }
            // 更新提示改成 sheet 弹框 ── 之前内嵌在首页顶部当 banner 用,
            // 用户更想要"弹框"的 modal 体感, 也避免占用首页空间。
            // checker.availableUpdate 从 nil 变非 nil 时自动弹出。
            // 首页不在屏幕上时不弹 —— 设置里手动检查到新版会自己弹同一张卡片,
            // 这里再弹就成了从隐藏的标签页里叠出第二个。
            .onChange(of: updateChecker.availableUpdate) { _, newValue in
                guard newValue != nil else { return }
                guard isHomeVisible, !showUpdateSheet else { return }
                UpdateBannerSheet.presentWithoutSystemTransition { showUpdateSheet = true }
            }
            .onAppear {
                isHomeVisible = true
                if updateChecker.availableUpdate != nil {
                    UpdateBannerSheet.presentWithoutSystemTransition { showUpdateSheet = true }
                }
            }
            .alert("insecure_http_warning_title", isPresented: Binding(
                get: { pendingInsecureHomeStation != nil },
                set: { if !$0 { pendingInsecureHomeStation = nil } }
            )) {
                Button("cancel", role: .cancel) {
                    pendingInsecureHomeStation = nil
                }
                Button("insecure_http_continue", role: .destructive) {
                    guard let station = pendingInsecureHomeStation,
                          let url = station.url,
                          let trustTarget = TrustedHTTPTransport.trustTarget(for: url) else { return }
                    SSLTrustStore.shared.allowInsecureHTTP(domain: trustTarget)
                    pendingInsecureHomeStation = nil
                    performHomeRadioToggle(station)
                }
            } message: {
                Text(String(
                    format: String(localized: "insecure_http_warning_message %@"),
                    pendingInsecureHomeStation?.url.flatMap(TrustedHTTPTransport.trustTarget(for:)) ?? ""
                ))
            }
            // fullScreenCover + 透明背景实现居中 modal 弹框, 替代之前
            // 的底部 sheet (sheet 视觉上像"双层弹框", 用户反馈丑)。
            // macOS 没有 fullScreenCover, 退化成普通 sheet。
            #if os(iOS)
            .fullScreenCover(isPresented: $showUpdateSheet) {
                UpdateBannerSheet()
            }
            #else
            .sheet(isPresented: $showUpdateSheet) {
                UpdateBannerSheet()
            }
            #endif
        }
        .mediaZoomNamespace(homeZoomNamespace)
    }

    // MARK: - Content

    // Section toggles. 顶部欢迎卡片不参与排序,但同样可以在首页编辑里隐藏。
    @AppStorage("primuse.home.showHero") private var showHero = true
    #if os(iOS)
    @AppStorage(HomeHeroStyle.storageKey) private var heroStyle: HomeHeroStyle = .carousel
    @AppStorage(PersistedHomeSnapshot.compactCarouselKey) private var compactCarouselPreview = false
    @State private var heroRecommendations = HomeHeroRecommendationCatalog()
    #endif
    /// 老版本全首页一个封面大小;没单独调过的块跟着它,见 `HomeCoverSize.legacyStorageKey`。
    @AppStorage(HomeCoverSize.legacyStorageKey) private var legacyCoverSize: HomeCoverSize = .large
    @AppStorage("primuse.home.showStatsGlimpse") private var showStatsGlimpse: Bool = true
    @AppStorage("primuse.home.showForYou") private var showForYou: Bool = true
    @AppStorage("primuse.home.showTopArtists") private var showTopArtists: Bool = true
    @AppStorage("primuse.home.showRecentlyAdded") private var showRecentlyAdded: Bool = true
    /// 「MV」一排:曲库里有 MV 才出现,所以默认开着。
    @AppStorage("primuse.home.showMusicVideos") private var showMusicVideos: Bool = true
    @AppStorage("primuse.home.showRecentlyAddedSongs") private var showRecentlyAddedSongs: Bool = true
    @AppStorage(RecentlyAddedAlbumPolicy.showsExternalAlbumsKey) private var showsExternalAlbums = false
    @AppStorage("primuse.home.showContinueListening") private var showContinueListening: Bool = true
    @AppStorage("primuse.home.showQuickAccess") private var showQuickAccess: Bool = true
    @AppStorage("primuse.home.showPlaylists") private var showPlaylists: Bool = true
    @AppStorage("primuse.home.showFolders") private var showFolders = true
    @AppStorage("primuse.home.showListeningRanking") private var showListeningRanking = true
    @AppStorage("primuse.home.showContinueSpaces") private var showContinueSpaces = true
    @AppStorage(AlbumRecommendationService.homeVisibilityKey) private var showAlbumPick = true
    @AppStorage(ListeningIntentService.homeVisibilityKey) private var showStartListening = true
    @AppStorage("primuse.home.showBooksInProgress") private var showBooksInProgress = true
    @AppStorage("primuse.home.showAudiobooks") private var showAudiobooks = true
    /// 「播客更新」默认关着:播客要先订阅才有内容,用的人在界面编辑里打开。
    @AppStorage("primuse.home.showPodcasts") private var showPodcasts = false

    /// 上面这些显隐开关(连同电台那一块)的默认值。首页编辑「恢复默认布局」把它们写回来,
    /// 经 iCloud 键值同步的那几项也一并推到别的设备。改了哪个开关的键或默认值,这里跟着改。
    static let defaultSectionVisibility: [String: Bool] = [
        HomeFilterBarConfiguration.showsLibrarySectionsKey: false,
        HomeSubtabPresentation.pullDownKey: false,
        HomeSubtabPresentation.doubleTapKey: false,
        "primuse.home.showHero": true,
        "primuse.home.showStatsGlimpse": true,
        "primuse.home.showForYou": true,
        "primuse.home.showTopArtists": true,
        "primuse.home.showRecentlyAdded": true,
        "primuse.home.showMusicVideos": true,
        "primuse.home.showRecentlyAddedSongs": true,
        "primuse.home.showContinueListening": true,
        "primuse.home.showQuickAccess": true,
        "primuse.home.showPlaylists": true,
        "primuse.home.showFolders": true,
        "primuse.home.showListeningRanking": true,
        "primuse.home.showContinueSpaces": true,
        AlbumRecommendationService.homeVisibilityKey: true,
        ListeningIntentService.homeVisibilityKey: true,
        "primuse.home.showBooksInProgress": true,
        "primuse.home.showAudiobooks": true,
        "primuse.home.showPodcasts": false,
        "primuse.home.showRadio": true,
    ]

    static func restoreDefaultSectionVisibility(defaults: UserDefaults = .standard) {
        for (key, value) in defaultSectionVisibility {
            defaults.set(value, forKey: key)
        }
    }
    /// 首页「播客」那一面的导航与弹出(发现、按地址添加、设置)。
    @State private var podcastNavigation = PodcastNavigationModel()
    @AppStorage(HomeSectionConfiguration.orderKey) private var homeSectionOrderRawValue = ""
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var homeSectionLayoutRawValue = ""
    @AppStorage(LibraryPinStorage.defaultsKey) private var quickAccessRawValue = ""
    /// 首页这一层导航栈的 zoom 命名空间:卡片放大成详情页,返回时缩回卡片。
    @Namespace private var homeZoomNamespace
    @State private var needsHomeRefreshWhenActive = false
    /// 场景此刻在不在前台。刷新路径里判断前台读这一份，不读 `scenePhase`：异步任务里读到的
    /// `scenePhase` 是任务创建那一刻的值，冷启动时首页若在场景进入前台之前出现，任务醒来后仍以为
    /// 在后台，把首次加载推给「回到前台」—— 而那次回到前台已经过去了，首页就一直停在加载占位。
    @State private var isSceneActive = false
    @State private var hasShownHomeContent = false
    /// 当前翻页方向；拖动时提前写入，让被移除页面使用正确的退出方向。
    @State private var homeFaceSwipeDirection: CGFloat?
    @State private var homeSwipeMotion = HomeFilterSwipeMotion()
    @State private var homeScrollPosition = ScrollPosition(edge: .top)
    @State private var homeScrollMemory = HomeScrollMemory()
    @State private var homeOverviewPull = HomePullToOverviewState()
    /// 书架分好的组。顶部切到电台、有声书时「全部」那一面整块卸下,分组结果放在这一层才留得住,
    /// 切回来书相关的区块不再先空着再弹出来;「有声书」那一面也用同一份(#283)。
    @State private var spokenWordBooks = SpokenWordBooksModel()
    /// 有源在扫描。扫描期间资料库版本驱动的重算放宽到更长的最小间隔。
    @State private var isLibraryScanning = false
    // Debounce for `searchRevision`-driven refreshes. MusicLibrary bumps
    // `searchRevision` on *every* upsert batch during a scan, so a large
    // library scan would otherwise fire refreshHomeSnapshot() dozens
    // of times — each one a full main-thread resort/regroup/recommend.
    // Coalesce the storm and only recompute once it settles.
    @State private var refreshCoordinator = HomeRefreshCoordinator()

    // Owned by ContentView so navigation can discard the page without losing
    // its last complete projection or treating cancelled work as a cache hit.
    @MainActor
    @Observable
    final class Model: ObservableObject {
        fileprivate var snapshot = HomeSnapshot()
        @ObservationIgnored fileprivate var startupScope: StartupScope?
        @ObservationIgnored fileprivate var startupPrewarm: Task<Void, Never>?
        var isPrepared = false
        let discovery = HomeDiscoveryModel()
        @ObservationIgnored var signature: HomeSnapshotSignature?
        @ObservationIgnored var highlightsSignature: HomeSnapshotSignature?
        @ObservationIgnored var recommendationSignature: HomeSnapshotSignature?
        /// 顶部封面轮播这一次与下一次打开的种子,第一次装载首页时按上次存下的定。
        @ObservationIgnored var heroSeeds: HomeHeroCarouselSeeds?
        /// 按 `heroSeeds.next` 挑好、随首页快照存下留给下次打开的那一组。
        @ObservationIgnored var preparedNextHero: (seed: UInt64, songIDs: [String])?

        func beginPrewarming(library: MusicLibrary, sources: SourcesStore) {
            startupPrewarm = Task {
                defer { startupPrewarm = nil }
                await prewarm(library: library, sources: sources)
            }
        }

        func prewarm(library: MusicLibrary, sources: SourcesStore,
                     cache: HomeInitialSnapshotCacheStore = .shared, defaults: UserDefaults = .standard) async {
            guard !isPrepared, !library.isReady, let saved = await cache.load(),
                  saved.version == PersistedHomeSnapshot.currentVersion else { return }
            let scope = StartupScope(library: library, sources: sources, defaults: defaults)
            guard let songs = await library.prepareStartupSongs(
                ids: HomeView.startupSongIDs(in: saved), sourceIDs: scope.sources, musicOnly: true
            ), !songs.isEmpty, !isPrepared, !library.isReady, !Task.isCancelled,
               scope == StartupScope(library: library, sources: sources, defaults: defaults) else { return }
            heroSeeds = HomeHeroCarouselSeeds(prepared: saved.heroSeed, dayStamp: HomeHeroRecommendationPolicy.dayStamp(Date()))
            snapshot = HomeView.startupSnapshot(saved, music: songs, showsExternalAlbums: scope.showsExternalAlbums,
                                                showForYou: scope.showForYou)
            startupScope = scope
            isPrepared = true
        }

        func needsRefresh(for signature: HomeSnapshotSignature) -> Bool {
            !isPrepared || self.signature != signature
                || highlightsSignature != signature
                || (signature.showsRecommendations && recommendationSignature != signature)
        }
    }

    fileprivate struct StartupScope: Equatable {
        let sources: Set<String>
        let classification: SpokenWordClassificationInputs
        let generation: UInt64
        let showsExternalAlbums: Bool
        let showForYou: Bool

        @MainActor init(library: MusicLibrary, sources: SourcesStore, defaults: UserDefaults) {
            self.sources = Set(sources.sources.filter(\.isEnabled).map(\.id))
            classification = SpokenWordStore.shared.classificationSnapshot
            generation = library.songMutationGenerationForMaintenance
            showsExternalAlbums = defaults.bool(forKey: RecentlyAddedAlbumPolicy.showsExternalAlbumsKey)
            showForYou = defaults.object(forKey: "primuse.home.showForYou") as? Bool ?? true
        }
    }

    struct HomeSnapshotSignature: Equatable {
        let libraryRevision: Int
        let playlistRevision: Int
        let historyRevision: Int
        let visibleSongCount: Int?
        let visibleAlbumCount: Int?
        let visibleArtistCount: Int?
        let recentSongIDs: [String]
        let dayStamp: Int
        let localeIdentifier: String
        let timeZoneIdentifier: String
        let quickAccess: String
        let favoritesRevision: Int
        let showsRecommendations: Bool
        var showsExternalAlbums = false
    }

    struct HomeAlbumTile: Identifiable, Equatable, Sendable {
        let album: Album
        let artworkSong: Song?

        var id: String { album.id }
    }

    private struct HomeAlbumAccumulator: Sendable {
        var firstSong: Song
        var firstCoveredSong: Song?
    }

    fileprivate struct HomePlaylistTile: Identifiable {
        let playlist: Playlist
        let songCount: Int

        var id: String { playlist.id }
    }

    fileprivate enum HomeQuickItem: Identifiable {
        case liked(Playlist)
        case album(Album)
        case artist(Artist)
        case playlist(HomePlaylistTile)
        /// 收藏的有声书,只记书的 id:书名与封面画的时候从首页已经分好的书架快照里取,
        /// 这里不在主线程上分书。
        case book(id: String)

        var id: String {
            switch self {
            case .liked: "playlist:\(MusicLibrary.likedSongsPlaylistID)"
            case .album(let album): "album:\(album.id)"
            case .artist(let artist): "artist:\(artist.id)"
            case .playlist(let tile): "playlist:\(tile.id)"
            case .book(let id): "book:\(id)"
            }
        }
    }

    fileprivate struct HomeSnapshot {
        var hasContent = false
        var statsGlimpse: PlayHistoryStore.Summary?
        var forYouResults: [MusicDiscoveryResult] = []
        var recentSongs: [Song] = []
        var heroCoverSongs: [Song] = []
        var recentlyAddedAlbums: [HomeAlbumTile] = []
        var recentlyAddedSongs: [Song] = []
        var topArtists: [Artist] = []
        var topArtistsHasHistory = false
        var playlists: [HomePlaylistTile] = []
        var quickItems: [HomeQuickItem] = []
        var likedPlaylist: Playlist?
    }

    struct InitialHomeSnapshotPayload: Sendable {
        let heroCoverSongs: [Song]
        let recentlyAddedAlbums: [HomeAlbumTile]
        let forYouResults: [MusicDiscoveryResult]
        var recentlyAddedSongs: [Song] = []
    }

    private var homeSectionOrder: [HomeSectionKind] {
        HomeSectionConfiguration.decode(homeSectionOrderRawValue)
    }

    private var likedPlaylist: Playlist {
        model.snapshot.likedPlaylist
            ?? Playlist(
                id: MusicLibrary.likedSongsPlaylistID,
                name: String(localized: "playlist_liked_name")
            )
    }

    private var contentView: some View {
        // Section contents are bounded. Stable vertical sizes avoid lazy
        // placement loops when a ranking card changes height near the viewport.
        SpokenWordLibraryContent(showsPlaceholderUntilPrepared: false, model: spokenWordBooks) { snapshot in
            VStack(alignment: .leading, spacing: editorMode ? 12 : 24) {
                if editorMode {
                    Text("home_editor_hint")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                    filterBarEditorRow
                    heroEditorRow
                } else if model.snapshot.hasContent, showHero {
                    libraryHeroSection
                        .pmEntrance(rise: HomeColdStartEntrance.rise, isActive: HomeColdStartEntrance.isRevealing)
                }

                homeSections(snapshot)
            }
        }
    }

    /// 首页各区块。宽画布(Duo 内屏横握)上排成两栏:按高度分进左右两栏、底部尽量齐平,各栏按紧凑宽度(手机)排版。
    ///
    /// 单栏与两栏用 `AnyLayout` 互换而不是换一棵视图树:开合、转屏时区块保持原来的身份,
    /// 从原位置滑到新位置,横滑区块滚到的位置、长按菜单的宿主都留着。
    private func homeSections(_ books: SpokenWordLibrarySnapshot) -> some View {
        let twoColumns = usesTwoColumnHome
        let sectionLayout = homeLayout
        let sectionOrder = homeSectionOrder
        let revealsEntrance = !editorMode && HomeColdStartEntrance.isRevealing
        let layout = twoColumns
            ? AnyLayout(HomeTwoColumnSectionsLayout(spacing: 24))
            : AnyLayout(HomeSingleColumnSectionsLayout(spacing: editorMode ? 12 : 24))
        return layout {
            ForEach(editorMode ? editableHomeSections : sectionOrder) { section in
                homeSectionRow(section, books: books)
                    // 每块的封面大小各调各的:接着听、书、播客、电台、文件夹几块从环境里读边长。
                    .environment(\.homeCoverCardWidth, coverCardWidth(for: section, in: sectionLayout))
                    // 冷启动第一次出来时自上而下错峰入场(顶上的主视觉算第 0 块);编辑版面时不放。
                    .pmEntrance(
                        delay: HomeColdStartEntrance.delay(
                            forStep: (sectionOrder.firstIndex(of: section) ?? 0) + 1
                        ),
                        rise: HomeColdStartEntrance.rise,
                        isActive: revealsEntrance
                    )
            }
        }
        .environment(\.horizontalSizeClass, twoColumns ? .compact : sizeClass)
        // 两栏时左栏的网格不贴着竖栏,铺过去会压到右栏上:两栏都不铺,封面网格停在竖栏左侧。
        .transformEnvironment(\.pmVerticalBarOverlap) { overlap in
            if twoColumns { overlap = 0 }
        }
        // iPhone Duo 开合、内屏转屏时单栏 ⇄ 两栏:各区块从原位置滑到新位置。
        .pmLayoutSwitchAnimation(twoColumns)
    }

    /// 分区本身经 `HomeDeferredSection` 推迟构造，别直接内联回来（见那个类型的说明）；
    /// 显示条件留在这里判断，失效范围与原来一致。
    @ViewBuilder
    private func homeSectionContent(_ section: HomeSectionKind, books: SpokenWordLibrarySnapshot) -> some View {
        let style = homeLayout.style(for: section)
        // 横跨三类的区块只在「全部」里出现;筛到音乐时只留音乐自己的区块。
        let showsCrossSpace = activeHomeFilter == nil
        switch section {
        case .continueSpaces:
            if showContinueSpaces, showsCrossSpace {
                HomeContinueSpacesRow(books: books.inProgress, openSpace: openSpace)
            }
            if showContinueSpaces, activeHomeFilter == nil || activeHomeFilter == .music {
                QueueBookmarksSection()
            }
        case .startListening:
            // 音乐的区块: 「全部」与筛到音乐时都在。
            if showStartListening {
                HomeDeferredSection { StartListeningShelf(arrangement: startListeningArrangement(style)) }
            }
        case .albumPick:
            // 音乐的区块: 「全部」与筛到音乐时都在。
            if showAlbumPick {
                let count = sectionItemCount(.albumPick, HomeSectionLayoutPolicy.defaultItemCount(for: .albumPick))
                HomeDeferredSection { HomeAlbumPickSection(count: count) }
            }
        case .booksInProgress:
            if showBooksInProgress, showsCrossSpace {
                HomeBooksInProgressStrip(
                    snapshot: books,
                    limit: sectionItemCount(.booksInProgress, 12),
                    openSpace: openSpace
                )
            }
        case .audiobooks:
            if showAudiobooks, showsCrossSpace, library.hasSpokenWordContent {
                HomeAudiobooksSection(
                    snapshot: books,
                    limit: sectionItemCount(.audiobooks, 10),
                    excludesInProgressWhenAutomatic: showBooksInProgress,
                    openSpace: openSpace
                )
            }
        case .continueListening:
            if showContinueListening {
                HomeDeferredSection { continueListeningSection(style) }
            }
        case .radio:
            // 「全部」里一条电台横排,没有电台时是一张添加卡片;「全部 ›」筛到电台。
            if showRadioOnHome, showsCrossSpace {
                HomeRadioSpaceSection(limit: sectionItemCount(.radio, 12), openSpace: openSpace)
            }
        case .podcasts:
            if showPodcasts, showsCrossSpace {
                HomePodcastsSection(limit: sectionItemCount(.podcasts, 10), openSpace: openSpace)
            }
        case .quickAccess:
            if showQuickAccess, !visibleQuickItems(books).isEmpty {
                HomeDeferredSection { quickAccessSection(style, books: books) }
            }
        case .forYou:
            if showForYou, !model.snapshot.forYouResults.isEmpty {
                HomeDeferredSection { forYouSection(style) }
            }
        case .playlists:
            if showPlaylists, !model.snapshot.playlists.isEmpty {
                HomeDeferredSection { playlistsSection(style) }
            }
        case .folders:
            if showFolders { HomeFoldersSection() }
        case .listeningRanking:
            if showListeningRanking { HomeListeningRankingSection() }
        case .topArtists:
            if showTopArtists, !model.snapshot.topArtists.isEmpty {
                HomeDeferredSection { artistsSection(style) }
            }
        case .recentlyAdded:
            if showRecentlyAdded, !model.snapshot.recentlyAddedAlbums.isEmpty || PlaybackSurfaceCountsModel.visibleAlbumCount(in: library) != 0 {
                HomeDeferredSection { recentlyAddedAlbumsSection(style) }
            }
        case .recentlyAddedSongs:
            if showRecentlyAddedSongs, !model.snapshot.recentlyAddedSongs.isEmpty {
                HomeDeferredSection { recentlyAddedSongsSection(style) }
            }
        case .stats:
            if showStatsGlimpse, let summary = model.snapshot.statsGlimpse {
                HomeDeferredSection { statsGlimpseSection(summary) }
            }
        case .musicVideos:
            if showMusicVideos, library.hasMusicVideoContent {
                let favoriteArtistIDs = model.snapshot.topArtists.map(\.id)
                let recentIDs = Set(model.snapshot.recentSongs.map(\.id))
                let limit = sectionItemCount(.musicVideos, HomeSectionLayoutPolicy.defaultItemCount(for: .musicVideos))
                HomeDeferredSection {
                    HomeMusicVideoSection(
                        limit: limit,
                        style: style,
                        usesPadMetrics: usesPadMetrics,
                        favoriteArtistIDs: favoriteArtistIDs,
                        recentlyPlayedIDs: recentIDs,
                        isInteractive: !editorMode
                    ) {
                        NavigationLink(value: HomeLibraryPage.musicVideos) {
                            HStack(spacing: 5) {
                                Text("home_section_view_all")
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .font(.subheadline)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("home.musicVideos.viewAll")
                    }
                }
            }
        }
    }

    /// 每块区域选定的排布。编辑入口在「设置 › 外观 › 界面编辑」—— 调整是低频
    /// 操作，而首页是高频界面，把按钮常驻在这里只会挡路；但编辑时看到的必须是
    /// 真实首页，所以那个入口把这张页面原样嵌进去，只多套一层操作条。
    private var homeLayout: HomeSectionLayoutConfiguration {
        HomeSectionLayoutConfiguration.decode(homeSectionLayoutRawValue)
    }

    /// 快照的取数上限。必须不小于设置里能调到的最大值,否则用户调大了也不会
    /// 多出内容,看起来就像设置没生效。
    nonisolated static let recentlyAddedAlbumPoolLimit = 24
    /// 「最近添加的歌曲」最多摆 30 首(条目数上限),播放键排进队列的也是这些。
    nonisolated static let recentlyAddedSongPoolLimit = 30
    nonisolated static let playlistPoolLimit = 20
    nonisolated static let topArtistPoolLimit = 20

    /// 用户没设过条目数时,沿用各排布原本按尺寸类给的默认值。
    private func sectionItemCount(_ section: HomeSectionKind, _ fallback: Int) -> Int {
        homeLayout.itemCount(for: section) ?? fallback
    }

    /// 「开始听」按首页编辑里选的排布与张数摆。网格的列数随宽度定,张数凑满整行,
    /// 所以默认张数各尺寸都一样:手机三行两列,iPad 两行四列。
    private func startListeningArrangement(_ style: HomeSectionLayoutStyle) -> StartListeningShelf.Arrangement {
        let limit = sectionItemCount(.startListening, HomeSectionLayoutPolicy.defaultItemCount(for: .startListening))
        guard style == .carousel else {
            return .grid(limit: limit, narrowColumns: homeLayout.columnCount(for: .startListening))
        }
        return .carousel(
            rows: HomeSectionLayoutPolicy.renderedRowCount(
                configured: homeLayout.rowCount(for: .startListening),
                isCompactHeight: heightClass.isCompact
            ),
            limit: limit
        )
    }

    // MARK: - 编辑态

    /// 编辑态列出全部可配置区块,包括已隐藏和当前没内容的 —— 否则关掉一块之后
    /// 它就从界面上消失了,用户没有任何入口把它开回来。
    private var editableHomeSections: [HomeSectionKind] {
        homeSectionOrder.filter(\.isUserConfigurable)
    }

    private func isSectionVisible(_ section: HomeSectionKind) -> Bool {
        switch section {
        case .continueSpaces: showContinueSpaces
        case .startListening: showStartListening
        case .albumPick: showAlbumPick
        case .booksInProgress: showBooksInProgress
        case .audiobooks: showAudiobooks
        case .podcasts: showPodcasts
        case .continueListening: showContinueListening
        case .quickAccess: showQuickAccess
        case .forYou: showForYou
        case .playlists: showPlaylists
        case .folders: showFolders
        case .listeningRanking: showListeningRanking
        case .topArtists: showTopArtists
        case .recentlyAdded: showRecentlyAdded
        case .stats: showStatsGlimpse
        case .radio: showRadioOnHome
        case .musicVideos: showMusicVideos
        case .recentlyAddedSongs: showRecentlyAddedSongs
        }
    }

    private func setSectionVisible(_ section: HomeSectionKind, _ visible: Bool) {
        switch section {
        case .continueSpaces: showContinueSpaces = visible
        case .startListening: showStartListening = visible
        case .albumPick: showAlbumPick = visible
        case .booksInProgress: showBooksInProgress = visible
        case .audiobooks: showAudiobooks = visible
        case .podcasts: showPodcasts = visible
        case .continueListening: showContinueListening = visible
        case .quickAccess: showQuickAccess = visible
        case .forYou: showForYou = visible
        case .playlists: showPlaylists = visible
        case .folders: showFolders = visible
        case .listeningRanking: showListeningRanking = visible
        case .topArtists: showTopArtists = visible
        case .recentlyAdded: showRecentlyAdded = visible
        case .stats: showStatsGlimpse = visible
        case .radio: showRadioOnHome = visible
        case .musicVideos: showMusicVideos = visible
        case .recentlyAddedSongs: showRecentlyAddedSongs = visible
        }
    }

    /// 行数在 1–3 之间轮换 —— 三档而已,一个按钮点过去比塞一对加减号省地方。
    private func advanceSectionRows(_ section: HomeSectionKind) {
        let style = homeLayout.style(for: section)
        guard let range = HomeSectionLayoutPolicy.rowsRange(for: section, style: style) else { return }
        var configuration = homeLayout
        let next = homeLayout.rowCount(for: section) >= range.upperBound
            ? range.lowerBound
            : homeLayout.rowCount(for: section) + 1
        configuration.setRowCount(next, for: section)
        homeSectionLayoutRawValue = configuration.encoded()
    }

    private func advanceSectionColumns(_ section: HomeSectionKind) {
        var configuration = homeLayout
        configuration.advanceColumnCount(for: section)
        homeSectionLayoutRawValue = configuration.encoded()
    }

    private func setCoverSize(_ size: HomeCoverSize, for section: HomeSectionKind) {
        var configuration = homeLayout
        configuration.setCoverSize(size, for: section, following: legacyCoverSize)
        homeSectionLayoutRawValue = configuration.encoded()
    }

    private func advanceSectionLayout(_ section: HomeSectionKind) {
        var configuration = homeLayout
        configuration.advanceStyle(for: section)
        homeSectionLayoutRawValue = configuration.encoded()
    }

    private func adjustSectionCount(_ section: HomeSectionKind, by delta: Int) {
        guard let range = HomeSectionLayoutPolicy.itemCountRange(for: section) else { return }
        let current = homeLayout.itemCount(for: section)
            ?? HomeSectionLayoutPolicy.defaultItemCount(for: section)
        var configuration = homeLayout
        configuration.setItemCount(min(max(current + delta, range.lowerBound), range.upperBound), for: section)
        homeSectionLayoutRawValue = configuration.encoded()
    }

    private func moveSection(_ section: HomeSectionKind, by offset: Int) {
        var order = homeSectionOrder
        guard let from = order.firstIndex(of: section) else { return }
        let to = from + offset
        guard order.indices.contains(to) else { return }
        order.swapAt(from, to)
        homeSectionOrderRawValue = HomeSectionConfiguration.encode(order)
    }

    /// 把 `moved` 放到 `target` 原来的位置上。拖放只给得到「落在谁身上」,具体是
    /// 插到前面还是后面由两者当前的先后决定,这样上拖下拖都落在手指所指那一块。
    private func moveSection(_ moved: HomeSectionKind, onto target: HomeSectionKind) {
        guard moved != target else { return }
        var order = homeSectionOrder
        guard let from = order.firstIndex(of: moved),
              let to = order.firstIndex(of: target) else { return }
        order.remove(at: from)
        order.insert(moved, at: to)
        homeSectionOrderRawValue = HomeSectionConfiguration.encode(order)
    }

    /// 编辑态里一块的外框:一层底色加虚线描边,隐藏的块整体压暗。
    private func editorBlockFrame<Content: View>(
        visible: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(homeCardSurface.opacity(visible ? 0.55 : 0.28))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        .tint.opacity(visible ? 0.45 : 0.18),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                    )
            }
            .opacity(visible ? 1 : 0.55)
            .padding(.horizontal, 12)
    }

    #if os(iOS)
    private var librarySectionTabsEditorRow: some View {
        editorBlockFrame(visible: true) {
            Toggle("home_show_library_sections", isOn: $showsLibrarySections)
                .padding(.horizontal, 20)
                .accessibilityIdentifier("home.librarySectionTabs.toggle")
            if showsLibrarySections {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("home_subtabs_pull_down", isOn: $subtabPullDown)
                        .accessibilityIdentifier("home.subtabs.pullDown")
                    Toggle("home_subtabs_double_tap", isOn: $subtabDoubleTap)
                        .accessibilityIdentifier("home.subtabs.doubleTap")
                    Text("home_subtabs_trigger_footer")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
            }
            if showsLibrarySections, appNavigationMode == .standard {
                StandardLibrarySectionTabs(selection: nil) { _ in }
                    .allowsHitTesting(false)
            }
        }
        .settingsAnchor("home.librarySectionTabs")
    }
    #endif

    /// 顶上的筛选胶囊钉在最上面,编辑态里一行预览,点按钮排顺序、开关每一颗。极简模式换成顶栏那几格。
    @ViewBuilder
    private var filterBarEditorRow: some View {
        #if os(iOS)
        if appNavigationMode != .minimal {
            let configuration = HomeFilterBarConfiguration.decode(homeFilterBarRawValue)
            // 预览只摆真会出现的那几颗:打开了却出不来的(没有有声内容、环境音分不出来)在编辑页那一行写明。
            let shown = configuration.order.filter {
                configuration.isShown($0, sectionShown: isFilterSectionShown) && isFilterSpaceAvailable($0)
            }
            editorBlockFrame(visible: shown.count > 1) {
                HStack(spacing: 10) {
                    Image(systemName: "pin.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text("home_filter_bar_title")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button { showsFilterBarEditor = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityLabel(Text("home_filter_bar_edit"))
                    .accessibilityIdentifier("home.edit.filterBar")
                }
                .padding(.horizontal, 20)

                if shown.count > 1 {
                    HomeSpaceFilterBar(spaces: shown, selection: nil, labelStyle: configuration.labelStyle, appearance: configuration.appearance, monochrome: configuration.monochrome) { _ in }
                        .allowsHitTesting(false)
                } else {
                    Text("home_filter_bar_none")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                }
            }
            .sheet(isPresented: $showsFilterBarEditor) {
                HomeFilterBarEditor(sectionShown: isFilterSectionShown)
            }
        } else {
            // 极简模式首页顶上没有筛选胶囊，这里调的是顶栏那几格（另存一份，见 `MinimalTopTabConfiguration`）。
            editorBlockFrame(visible: true) {
                MinimalTopTabsHomeEditorBlock()
            }
        }
        #endif
    }

    /// 顶部欢迎卡片钉在所有区块之上，可切换样式和显隐。
    private var heroEditorRow: some View {
        editorBlockFrame(visible: showHero) {
            HStack(spacing: 10) {
                Image(systemName: "pin.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text("home_hero_section_title")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                Spacer(minLength: 8)

                #if os(iOS)
                HomeHeroSettingsButton()
                #endif
                Button {
                    pmWithAnimation(.list) { showHero.toggle() }
                } label: {
                    Image(systemName: showHero ? "eye" : "eye.slash")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityLabel(Text("home_hero_section_title"))
                .accessibilityIdentifier("home.edit.visibility.hero")
            }
            .padding(.horizontal, 20)

            if showHero, model.snapshot.hasContent {
                libraryHeroSection
                    .allowsHitTesting(false)
            }
        }
        .settingsAnchor("home.hero")
    }

    @ViewBuilder
    private func homeSectionRow(_ section: HomeSectionKind, books: SpokenWordLibrarySnapshot) -> some View {
        if editorMode {
            editorBlockFrame(visible: isSectionVisible(section)) {
                homeSectionEditBar(section)
                if isSectionVisible(section) {
                    // 编辑的是版面，不是内容：区块里的封面和按钮一律不响应，
                    // 免得一边排版一边误触播放或跳转。
                    homeSectionContent(section, books: books)
                        .allowsHitTesting(false)
                }
            }
            // 拖动会把内容搬进独立的预览宿主,那里拿不到本页注入的环境对象,
            // 区块里读 MusicLibrary / HomeDiscoveryModel 之类的子视图会当场闪退。
            // 给一个只有区块名字的轻量预览,整块内容就不会在那个宿主里重新渲染。
            .draggable(section.rawValue) {
                HomeSectionDragPreview(title: section.title)
            }
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, let moved = HomeSectionKind(rawValue: raw) else { return false }
                pmWithAnimation(.list) { moveSection(moved, onto: section) }
                return true
            }
            .contextMenu {
                Button {
                    pmWithAnimation(.list) { moveSection(section, by: -1) }
                } label: { Label("home_edit_move_up", systemImage: "arrow.up") }
                Button {
                    pmWithAnimation(.list) { moveSection(section, by: 1) }
                } label: { Label("home_edit_move_down", systemImage: "arrow.down") }
            }
        } else {
            homeSectionContent(section, books: books)
        }
    }

    private func homeSectionEditBar(_ section: HomeSectionKind) -> some View {
        let visible = isSectionVisible(section)
        let style = homeLayout.style(for: section)
        let range = HomeSectionLayoutPolicy.itemCountRange(for: section)
        let count = homeLayout.itemCount(for: section)
            ?? HomeSectionLayoutPolicy.defaultItemCount(for: section)
        let showsCoverSize = homeLayout.supportsCoverSize(for: section)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "line.3.horizontal")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text(section.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                Spacer(minLength: 8)

                if section.spotlightSpace != nil {
                    Button { spotlightManagerSection = section } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityLabel(Text("home_spotlight_manage"))
                    .accessibilityIdentifier("home.edit.spotlight." + section.rawValue)
                }

                if section == .startListening {
                    Button { showsListeningIntentManager = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityLabel(Text("listening_intent_page_title"))
                    .accessibilityIdentifier("home.edit.listeningIntents")
                }

                if section == .folders {
                    Button { showsFolderManager = true } label: {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityLabel(Text(HomeDiscoveryText.string("manage_folders")))
                    .accessibilityIdentifier("home.edit.manageFolders")
                }

                Button {
                    pmWithAnimation(.list) { setSectionVisible(section, !visible) }
                } label: {
                    Image(systemName: visible ? "eye" : "eye.slash")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityLabel(section.title)
                .accessibilityIdentifier("home.edit.visibility." + section.rawValue)
            }

            if visible, section == .booksInProgress || HomeSectionLayoutPolicy.isConfigurable(section) || range != nil || showsCoverSize {
                // 13 mini 这类 375 点宽的手机上一排挤不下时,先省掉「条目数」那几个字,再把方案按钮
                // 收成只剩图标,按钮里的字不折成两行。放得下的屏幕与原来一致。
                ViewThatFits(in: .horizontal) {
                    sectionLayoutControls(section, style: style, range: range, count: count,
                                          showsLayoutTitle: true, showsCountLabel: true)
                    sectionLayoutControls(section, style: style, range: range, count: count,
                                          showsLayoutTitle: true, showsCountLabel: false)
                    sectionLayoutControls(section, style: style, range: range, count: count,
                                          showsLayoutTitle: false, showsCountLabel: false)
                }
            }
        }
        .padding(.horizontal, 20)
        // 设置搜索「封面大小」落在排在最前、能调封面的那一块上(每块各调各的,不再有单独一行)。
        .settingsAnchor(section == firstCoverSizedSection ? "home.coverSize" : "home.edit.section." + section.rawValue)
    }

    /// 编辑态里排在最前、此刻能调封面大小的那一块。
    private var firstCoverSizedSection: HomeSectionKind? {
        let layout = homeLayout
        return editableHomeSections.first { section in
            isSectionVisible(section)
                && layout.supportsCoverSize(for: section)
        }
    }

    /// 「开始听」的列数只管手机竖着拿这种窄网格;iPad、横屏按宽度分列,编辑条上不给这个按钮。
    /// 编辑态是单栏,网格宽度是画布减去外框与左右留白。
    private var startListeningFollowsPickedColumns: Bool {
        let width = homeCanvas.width > 0 ? homeCanvas.width - 24 - 40 : 0
        return ListeningIntentShelfPolicy.followsPickedColumns(
            width: Double(width),
            spacing: Double(StartListeningShelf.gridSpacing)
        )
    }

    /// 编辑条第二排:方案、行数或列数、封面大小、条目数。文字一律单行;放不下时由调用处换更省地方的一种。
    private func sectionLayoutControls(
        _ section: HomeSectionKind,
        style: HomeSectionLayoutStyle,
        range: ClosedRange<Int>?,
        count: Int,
        showsLayoutTitle: Bool,
        showsCountLabel: Bool
    ) -> some View {
        HStack(spacing: 10) {
            if section == .booksInProgress {
                let listeningStyle = homeLayout.booksInProgressStyle
                Menu {
                    Picker(section.title, selection: Binding(
                        get: { homeLayout.booksInProgressStyle },
                        set: { newValue in
                            var configuration = homeLayout
                            configuration.booksInProgressStyle = newValue
                            homeSectionLayoutRawValue = configuration.encoded()
                        }
                    )) {
                        ForEach(SpokenWordContinueStyle.allCases) { option in
                            Label(LocalizedStringKey(option.titleKey), systemImage: option.icon).tag(option)
                        }
                    }
                } label: {
                    Label(LocalizedStringKey(listeningStyle.titleKey), systemImage: listeningStyle.icon)
                        .labelStyle(.titleAndIcon)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("home.edit.layout.booksInProgress")
            } else if HomeSectionLayoutPolicy.isConfigurable(section) {
                Button {
                    pmWithAnimation(.list) { advanceSectionLayout(section) }
                } label: {
                    if showsLayoutTitle {
                        Label(LocalizedStringKey(style.titleKey), systemImage: style.icon)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    } else {
                        Label(LocalizedStringKey(style.titleKey), systemImage: style.icon)
                            .labelStyle(.iconOnly)
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("home.edit.layout." + section.rawValue)
            }

            if HomeSectionLayoutPolicy.rowsRange(for: section, style: style) != nil {
                Button {
                    pmWithAnimation(.list) { advanceSectionRows(section) }
                } label: {
                    Text(
                        String(
                            format: String(localized: "home_rows_format"),
                            homeLayout.rowCount(for: section)
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("home.edit.rows." + section.rawValue)
            }

            if HomeSectionLayoutPolicy.columnsRange(for: section, style: style) != nil,
               startListeningFollowsPickedColumns {
                Button {
                    pmWithAnimation(.list) { advanceSectionColumns(section) }
                } label: {
                    Text(
                        String(
                            format: String(localized: "home_columns_format"),
                            homeLayout.columnCount(for: section)
                        )
                    )
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("home.edit.columns." + section.rawValue)
            }

            if homeLayout.supportsCoverSize(for: section) {
                let size = coverSize(for: section)
                Button {
                    pmWithAnimation(.list) { setCoverSize(size.toggled, for: section) }
                } label: {
                    Label {
                        Text(showsLayoutTitle ? size.labelKey : size.shortLabelKey)
                    } icon: {
                        Image(systemName: "square.resize")
                    }
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityLabel(Text("home_cover_size_title"))
                .accessibilityValue(Text(size.shortLabelKey))
                .accessibilityIdentifier("home.edit.coverSize." + section.rawValue)
            }

            if let range {
                Spacer(minLength: 4)
                if showsCountLabel {
                    Text("home_count_label")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
                Text(count.formatted())
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    // 「条目数」几个字省掉与否,旁白都把它和数一起念。
                    .accessibilityLabel(Text("home_count_label"))
                    .accessibilityValue(Text(count.formatted()))
                Button {
                    pmWithAnimation(.list) { adjustSectionCount(section, by: -1) }
                } label: {
                    Image(systemName: "minus").font(.caption2.weight(.bold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.mini)
                .disabled(count <= range.lowerBound)
                .accessibilityIdentifier("home.edit.count.decrement." + section.rawValue)
                Button {
                    pmWithAnimation(.list) { adjustSectionCount(section, by: 1) }
                } label: {
                    Image(systemName: "plus").font(.caption2.weight(.bold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.mini)
                .disabled(count >= range.upperBound)
                .accessibilityIdentifier("home.edit.count.increment." + section.rawValue)
            }
        }
    }

    // MARK: - 筛选音乐 / 电台 / 有声

    private static let homeTopAnchor = "home.top"

    private var homeFaceTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        if let direction = homeFaceSwipeDirection {
            // 旧页面顺着手指退出，下一页从另一侧进入。
            let distance = max(homeCanvas.width, 320)
            return .asymmetric(
                insertion: .offset(x: -direction * distance),
                removal: .offset(x: direction * distance)
            )
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 10)),
            removal: .opacity
        )
    }

    private var homeFilterConfiguration: HomeFilterBarConfiguration {
        .decode(homeFilterBarRawValue)
    }

    private var subtabPresentation: HomeSubtabPresentation {
        #if os(iOS)
        let hasBottomTabs = AppNavigationLayoutPolicy.rootLayout(
            mode: appNavigationMode, usesRegularWidth: sizeClass == .regular,
            allowsSidebar: UIDevice.current.userInterfaceIdiom == .pad
        ) == .standardTabs
        return HomeSubtabPresentation(
            pullDown: subtabPullDown && !homeFilterSpaces.isEmpty,
            doubleTap: subtabDoubleTap && hasBottomTabs
        )
        #else
        return HomeSubtabPresentation()
        #endif
    }

    private var subtabSpaceID: String { (activeHomeFilter ?? .music).rawValue }

    private var subtabsAreVisible: Bool {
        subtabPresentation.isVisible(
            enabled: showsLibrarySections,
            expanded: expandedSubtabSpaces.contains(subtabSpaceID)
        )
    }

    #if os(iOS)
    private var canPresentSubtabs: Bool {
        !editorMode && showsLibrarySections && appNavigationMode == .standard
            && activeHomeFilter != .podcast && activeHomeFilter != .ambient
    }

    private func setSubtabsExpanded(_ expanded: Bool) {
        pmWithAnimation(.panel) {
            if expanded {
                expandedSubtabSpaces.insert(subtabSpaceID)
            } else {
                expandedSubtabSpaces.remove(subtabSpaceID)
            }
        }
    }

    @ViewBuilder
    private var homeSubtabs: some View {
        switch activeHomeFilter {
        case .radio:
            RadioStationFilterBar(folderScope: $radioFolderScope, activeTags: $radioActiveTags)
        case .spokenWord:
            SpokenWordShelfSectionTabs(selection: $spokenShelfSection)
        default:
            StandardLibrarySectionTabs(selection: nil) { section in
                openLibrarySection(section)
            }
        }
    }

    /// 首页顶上那排分类点过去：资料库排在首页后面，旧页截屏淡出，分类页从后沿那一侧轻推进来
    /// （见 `MinimalPageSwitchMotion`），资料库的导航栈原地换页，不再先露总览再推入。
    private func openLibrarySection(_ section: LibrarySection) {
        let side = reduceMotion ? nil : MinimalPageSwitchPolicy.entrySide(
            fromIndex: 0, toIndex: 1, isRightToLeft: layoutDirection == .rightToLeft
        ).map { CGFloat($0) }
        pageSwitchMotion?.begin(from: .home, to: .librarySection(section), entrySide: side)
        openLibraryDestination?(.section(section))
    }
    #endif

    @ViewBuilder
    private var homePageContent: some View {
        if editorMode {
            contentView
        } else if activeHomeFilter == .radio {
            radioModeContent
        } else if activeHomeFilter == .spokenWord {
            SpokenWordShelf(showsArchived: false, model: spokenWordBooks, section: spokenShelfSection)
                .padding(.horizontal, 16)
        } else if activeHomeFilter == .podcast {
            PodcastHomeFace(navigation: podcastNavigation) { pushedSpacePage = .podcast }
        } else if activeHomeFilter == .ambient {
            AmbientSoundBoard()
                .padding(.horizontal, 16)
        } else if !model.isPrepared || (!library.isReady && (!hasContent || !validStartupScope)) {
            // 曲库还没装好时的「随机播放」「全部播放」就是顶部封面骨架里那两颗(见 `heroLoadingPlaceholder`),
            // 不在骨架上面另加一排:那一排换上内容时整行消失,下面的主视觉跟着往上跳。
            initialLoadingView
        } else if hasContent {
            // 冷启动第一次换上内容时由各区块自己错峰入场,整块不再跟着淡一遍(两层透明度会相乘);
            // 骨架照旧淡出。之后再换上内容(比如从空态)还是整块淡入。
            contentView
                .transition(!library.isReady ? .identity : HomeColdStartEntrance.beginIfNeeded()
                    ? AnyTransition.asymmetric(insertion: .identity, removal: .opacity)
                    : AnyTransition.opacity)
                .onAppear { hasShownHomeContent = true }
        } else {
            emptyView
        }
    }

    private func swipeNeighbor(_ translation: CGFloat) -> ListeningSpace? {
        guard translation != 0 else { return nil }
        let forward = layoutDirection == .rightToLeft ? translation > 0 : translation < 0
        return HomeFilterPagingPolicy.neighbor(in: homeFilterSpaces, selection: activeHomeFilter, forward: forward)
    }

    @ViewBuilder
    private func homeFace<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        #if os(iOS)
        HomeFaceSwipeContainer(
            enabled: !editorMode && homeFilterConfiguration.swipeEnabled && homeFilterSpaces.count > 1,
            selectionID: activeHomeFilter?.rawValue ?? "overview",
            canMove: { swipeNeighbor($0) != nil },
            onMove: { translation in
                guard let next = swipeNeighbor(translation) else { return }
                setHomeFilter(next, swipeDirection: translation < 0 ? -1 : 1)
            },
            onProgress: { translation, width in
                homeSwipeMotion.target = swipeNeighbor(translation)
                homeSwipeMotion.progress = CGFloat(HomeFilterPagingPolicy.progress(translation: Double(translation), width: Double(width)))
            },
            onDirectionChange: { homeFaceSwipeDirection = $0 },
            content: content
        )
        #else
        content()
        #endif
    }

    private func setHomeFilter(_ space: ListeningSpace?, swipeDirection: CGFloat? = nil) {
        let space = space.flatMap { homeFilterSpaces.contains($0) ? $0 : nil }
        guard space != activeHomeFilter else { return }
        homeFaceSwipeDirection = swipeDirection
        homeScrollMemory.offsets[activeHomeFilter?.rawValue ?? "overview"] = homeScrollMemory.currentY
        if reduceMotion {
            homeFilter = space
            homeSwipeMotion.target = nil
            homeSwipeMotion.progress = 0
        } else {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                homeFilter = space
                homeSwipeMotion.target = nil
                homeSwipeMotion.progress = 0
            }
        }
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    // MARK: - 电台态

    private var visibleHomeRadioStations: [RadioStation] {
        let filter = RadioStationFilter(
            folder: radioFolderScope, tagNames: radioActiveTags
        )
        let stations = radioStationsStore.stations
        return filter.isNarrowed ? RadioStationOrganization.filtered(stations, with: filter) : stations
    }

    /// 电台那一面：正在直播的大卡 + 我的电台墙。跟音乐面互斥，切过来时
    /// 用户面对的只有电台这一件事。
    ///
    /// 外层是普通 VStack：电台墙自己就是懒加载网格，外面再套一层懒加载容器，
    /// 内层网格能不能只建可见区里的卡片就取决于系统怎么量外层了。
    @ViewBuilder
    private var radioModeContent: some View {
        let stations = visibleHomeRadioStations

        VStack(alignment: .leading, spacing: 24) {
            if radioStationsStore.stations.isEmpty {
                radioModeEmptyState
            } else if stations.isEmpty {
                ContentUnavailableView {
                    Label("radio_filter_empty_title", systemImage: "line.3.horizontal.decrease.circle")
                } actions: {
                    Button("radio_filter_clear") {
                        radioFolderScope = .all
                        radioActiveTags = []
                    }
                }
            } else {
                HomeRadioSpotlightCard(
                    selectedStationID: $selectedHomeRadioID,
                    stations: stations,
                    usesPadMetrics: usesPadMetrics,
                    onToggle: toggleHomeRadio
                )
                .padding(.horizontal, 16)

                HomeRadioWall(
                    stations: stations,
                    totalStationCount: radioStationsStore.stations.count,
                    cardSurface: homeCardSurface,
                    onSelect: { station in
                        selectedHomeRadioID = station.id
                        toggleHomeRadio(station)
                    },
                    onAdd: { showRadioBatchAdd = true }
                )
                .equatable()
            }
        }
        .onChange(of: player.currentRadioStation?.id) { _, stationID in
            guard let stationID,
                  radioStationsStore.stations.contains(where: { $0.id == stationID }) else { return }
            selectedHomeRadioID = stationID
        }
    }

    private var radioModeEmptyState: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 40)

            Image(systemName: "radio")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
                .frame(width: 96, height: 96)
                .background(homeCardSurface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))

            Text("radio_empty_title")
                .font(.title3.weight(.semibold))

            Text("radio_empty_description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            NavigationLink {
                HomeRadioStationsPage()
            } label: {
                Text("radio_manage")
                    .fontWeight(.medium)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .prominentLabelOnAccent()
            .clipShape(Capsule())
            .padding(.top, 4)

            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func toggleHomeRadio(_ station: RadioStation) {
        if let url = station.url,
           TrustedHTTPTransport.requiresPlainSocket(for: url),
           let trustTarget = TrustedHTTPTransport.trustTarget(for: url),
           !SSLTrustStore.allowsInsecureHTTPHostSync(domain: trustTarget) {
            pendingInsecureHomeStation = station
            return
        }
        performHomeRadioToggle(station)
    }

    private func performHomeRadioToggle(_ station: RadioStation) {
        if player.currentRadioStation?.id == station.id,
           player.isPlaying || player.isLoading {
            player.pause()
        } else {
            SiriMediaInteractionDonor.donate(station: station)
            let stations = visibleHomeRadioStations
            Task { await player.play(station: station, within: stations) }
        }
    }

    /// Coalesce `searchRevision` storms (scan batches) into a single
    /// recompute. Each call cancels the pending one and restarts the
    /// timer, so only the last revision in a burst actually rebuilds the
    /// snapshot. Recheck the signature after the delay so a foreground event
    /// or returning to this page does not repeat an already completed refresh.
    private func scheduleDebouncedHomeRefresh() {
        guard isSceneActive, isHomeVisible, !playerCoversContent else {
            needsHomeRefreshWhenActive = true
            refreshCoordinator.cancelAll()
            return
        }
        // 尾部去抖只能合并"密集到达"的版本变化。回填的发布间隔本身就比去抖
        // 窗口长, 所以单靠去抖, 每一次发布都会在窗口末尾换来一次完整重算 ——
        // 实测主线程 10~16 ms 加后台 0.8~2.1 s, 而发布间隔并不由用户选的档位
        // 决定。去抖之外再加一道最小重算间隔, 让连续发布只重算一次。用户自己
        // 的改动 (歌单/设置/场景切换) 走 refreshHomeSnapshot(), 不受这道闸门约束。
        let elapsed = refreshCoordinator.lastRefreshAt.map { Date().timeIntervalSince($0) }
        let delay = LibraryDerivedRefreshPolicy.delay(
            sinceLastRefresh: elapsed,
            libraryIsScanning: isLibraryScanning
        )
        refreshCoordinator.debounceTask?.cancel()
        refreshCoordinator.debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            refreshHomeSnapshot()
        }
    }

    private func updateLibraryScanning(_ scanning: Bool) {
        guard isLibraryScanning != scanning else { return }
        isLibraryScanning = scanning
        // 扫描刚结束: 排着的那次还按扫描档在等, 按正常档重排, 最终结果尽快上首页。
        if !scanning, refreshCoordinator.debounceTask != nil {
            scheduleDebouncedHomeRefresh()
        }
    }

    /// Playlist mutations don't go through the scan debounce, otherwise a batch
    /// add leaves the home card stale. They are not rare during a sync though:
    /// server playlists land one at a time at the end of a scan, and refreshing
    /// the whole page for each of them meant dozens of full recomputes in a few
    /// seconds. Throttle to one short trailing refresh that reads the latest state.
    private func refreshHomeSnapshotForPlaylistChange() {
        guard model.isPrepared else { return }
        guard isSceneActive, isHomeVisible, !playerCoversContent else {
            needsHomeRefreshWhenActive = true
            refreshCoordinator.cancelAll()
            return
        }
        // 已经排着一次就不重排: 它醒来时读的是当下的歌单, 一串变化只算一次。
        guard refreshCoordinator.playlistRefreshTask == nil else { return }
        let elapsed = refreshCoordinator.lastRefreshAt.map { Date().timeIntervalSince($0) }
        let delay = LibraryDerivedRefreshPolicy.playlistDelay(sinceLastRefresh: elapsed)
        refreshCoordinator.playlistRefreshTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            refreshCoordinator.playlistRefreshTask = nil
            refreshHomeSnapshot()
        }
    }

    private var homeSnapshotSignature: HomeSnapshotSignature {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        let dayStamp = (components.year ?? 0) * 10_000
            + (components.month ?? 0) * 100
            + (components.day ?? 0)
        return HomeSnapshotSignature(
            libraryRevision: library.searchRevision,
            playlistRevision: library.playlistCollectionRevision,
            historyRevision: PlayHistoryStore.shared.revision,
            visibleSongCount: PlaybackSurfaceCountsModel.visibleSongCount(in: library),
            visibleAlbumCount: PlaybackSurfaceCountsModel.visibleAlbumCount(in: library),
            visibleArtistCount: PlaybackSurfaceCountsModel.visibleArtistCount(in: library),
            recentSongIDs: Array(library.recentPlaybackSongIDsForSync.prefix(30)),
            dayStamp: dayStamp,
            localeIdentifier: Locale.current.identifier,
            timeZoneIdentifier: TimeZone.current.identifier,
            quickAccess: quickAccessRawValue,
            favoritesRevision: LibraryFavoritesStore.shared.revision,
            showsRecommendations: showForYou,
            showsExternalAlbums: showsExternalAlbums
        )
    }

    /// 先把已有快照交给 SwiftUI 画出首帧，再检查资料库是否需要刷新。
    /// `.task` 在 tab 切入时会先同步执行到第一个 suspension point；旧实现
    /// 直接在这里做全库计算，导致导航动画必须等计算结束才显示首页。
    private func refreshHomeSnapshotAfterPresentationIfNeeded() async {
        isHomeVisible = true
        guard showsMusicHomeSnapshot else { return }
        // 6c: 歌曲模型放掉之后(目录读得到)与装着时一样刷新,只是改从曲库目录读;只有第一次发布之前走启动快照。
        let refreshesFully = library.isReady || Self.refreshesFromTheCatalog(library)
        if refreshesFully {
            await Task.yield()
        } else if let prewarm = model.startupPrewarm {
            await prewarm.value
        }
        guard !Task.isCancelled else { return }
        guard canPresentInitialHome else {
            needsHomeRefreshWhenActive = true
            return
        }

        if !refreshesFully || !model.isPrepared || model.signature == nil {
            if !refreshesFully, model.isPrepared, model.startupScope != nil, validStartupScope { return }
            if !refreshesFully { model.isPrepared = false }
            await prepareInitialHomeSnapshot()
            return
        }

        try? await Task.sleep(for: .milliseconds(180))
        // 刚收起播放页、切页转场还在走、正在滑时先等停稳（最多几秒），首页露出来之后再重算。
        await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 5)
        guard !Task.isCancelled else { return }
        refreshHomeSnapshot()
    }

    private var canPresentInitialHome: Bool {
        isHomeVisible && !playerCoversContent && (isSceneActive || (!library.isReady && scenePhase == .inactive))
    }

    @ViewBuilder
    private func libraryPageWhenReady<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        #if os(iOS)
        LibraryReadyContent(content: content)
        #else
        content()
        #endif
    }

    /// The first frame should never claim the library is empty while the home
    /// snapshot is still being assembled. Rehydrate the last complete page
    /// from current library models when possible, then refresh the expensive
    /// highlights and recommendations off the main actor.
    private func prepareInitialHomeSnapshot() async {
        let persistedSnapshot = await initialSnapshotCache.load()
        guard !Task.isCancelled, showsMusicHomeSnapshot else { return }
        guard canPresentInitialHome else {
            needsHomeRefreshWhenActive = true
            return
        }
        let signature = homeSnapshotSignature
        if model.heroSeeds == nil {
            // 存下的那一组就是按这个种子挑的,沿用它,首帧画的封面后台重算完不会整组换掉。
            model.heroSeeds = HomeHeroCarouselSeeds(
                prepared: persistedSnapshot?.heroSeed,
                dayStamp: signature.dayStamp
            )
        }
        if !library.isReady && !Self.refreshesFromTheCatalog(library) {
            await prepareStartupHomeSnapshot(persistedSnapshot)
            return
        }
        // 6c: 模型放掉了:不读整库数组,顶部封面、最近添加、最近播放改从曲库目录算,推荐沿用存下的那一份。
        let released = !library.isReady
        let visibleSongs = released ? [] : library.visibleSongs
        let payload = Self.rehydrateInitialHomePayload(
            persistedSnapshot,
            showsExternalAlbums: showsExternalAlbums,
            albumForTile: { library.visibleAlbum(id: $0.albumID) },
            songForID: { library.unobservedVisibleSong(id: $0) }
        )
        let snapshot = makeHomeSnapshot(
            forYouResults: showForYou ? (payload?.forYouResults ?? []) : [],
            heroCoverSongs: payload?.heroCoverSongs
                ?? (released ? [] : Self.provisionalHeroCoverSongs(from: library.musicSongs)),
            recentlyAddedAlbums: payload?.recentlyAddedAlbums ?? [],
            recentlyAddedSongs: payload?.recentlyAddedSongs ?? []
        )
        publishInitialHomeSnapshot(snapshot, signature: signature)

        await Task.yield()
        guard !Task.isCancelled else { return }
        scheduleLibraryHighlightsRefresh(
            songs: visibleSongs,
            musicSongs: released ? [] : library.musicSongs,
            albums: released ? [] : library.visibleAlbums,
            recentSongs: released ? snapshot.recentSongs : library.recentlyPlayedSongs(limit: 30),
            playedAlbumKeys: recentlyPlayedAlbumKeys(),
            signature: signature,
            readsTheCatalogOnly: released
        )
        if showForYou {
            // 模型放掉了:推荐在曲库目录建的特征表上算(R1,`input` 为 nil),答不了时沿用存下的那一份。
            scheduleRecommendationRefresh(input: released ? nil : MusicDiscoveryEngine.recommendationSnapshot(in: library),
                                          signature: signature)
        }
        if homeSnapshotSignature != signature {
            scheduleDebouncedHomeRefresh()
        }
    }

    private var startupSourceIDs: Set<String> {
        Set(sourcesStore.sources.filter(\.isEnabled).map(\.id))
    }

    private var validStartupScope: Bool {
        guard let scope = model.startupScope else { return true }
        return scope.sources == startupSourceIDs && scope.showsExternalAlbums == showsExternalAlbums
            && scope.showForYou == showForYou && scope.generation == library.songMutationGenerationForMaintenance
            && scope.classification == SpokenWordStore.shared.classificationSnapshot
    }

    static func startupSongIDs(in snapshot: PersistedHomeSnapshot?) -> [String] {
        guard let snapshot, snapshot.version == PersistedHomeSnapshot.currentVersion else { return [] }
        var seen: Set<String> = []
        let selected = Array(snapshot.recentSongIDs.prefix(30)) + Array(snapshot.heroSongIDs.prefix(20))
            + snapshot.recommendations.prefix(30).map(\.songID)
        return (selected + snapshot.recentlyAddedAlbums.prefix(recentlyAddedAlbumPoolLimit).compactMap(\.artworkSongID)
            + (snapshot.recentlyAddedSongIDs ?? []).prefix(recentlyAddedSongPoolLimit))
            .filter { seen.insert($0).inserted }
    }

    private func prepareStartupHomeSnapshot(_ persisted: PersistedHomeSnapshot?) async {
        let sources = startupSourceIDs
        guard let music = await library.prepareStartupSongs(
            ids: Self.startupSongIDs(in: persisted), sourceIDs: sources, fallbackToFirstPage: true, musicOnly: true
        ), !Task.isCancelled, !library.isReady, sources == startupSourceIDs else { return }
        guard canPresentInitialHome else {
            needsHomeRefreshWhenActive = true
            return
        }
        let snapshot = Self.startupSnapshot(persisted, music: music, showsExternalAlbums: showsExternalAlbums,
                                            showForYou: showForYou)
        // This is a read-only projection. Full publication will rebuild the
        // remaining sections and signatures from the canonical library.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.startupScope = nil
            model.snapshot = snapshot
            model.signature = nil
            model.isPrepared = true
        }
        if isSceneActive { tintProvider.prepare(Array(music.prefix(20))) }
    }

    private static func startupSnapshot(_ persisted: PersistedHomeSnapshot?, music: [Song],
                                        showsExternalAlbums: Bool, showForYou: Bool) -> HomeSnapshot {
        guard !music.isEmpty else { return HomeSnapshot() }
        let byID = Dictionary(music.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let payload = rehydrateInitialHomePayload(persisted, showsExternalAlbums: showsExternalAlbums, albumForTile: {
            $0.startupAlbum(representedBy: $0.artworkSongID.flatMap { byID[$0] }, showsExternal: showsExternalAlbums)
        }, songForID: { byID[$0] })
        let savedHero = payload?.heroCoverSongs ?? []
        return HomeSnapshot(
            hasContent: true,
            forYouResults: showForYou ? Array((payload?.forYouResults ?? []).prefix(30)) : [],
            recentSongs: (persisted?.recentSongIDs.prefix(30) ?? []).compactMap { byID[$0] },
            heroCoverSongs: savedHero.isEmpty ? provisionalHeroCoverSongs(from: music) : Array(savedHero.prefix(20)),
            recentlyAddedAlbums: payload?.recentlyAddedAlbums ?? [],
            recentlyAddedSongs: payload?.recentlyAddedSongs ?? []
        )
    }

    private func publishInitialHomeSnapshot(
        _ snapshot: HomeSnapshot,
        signature: HomeSnapshotSignature
    ) {
        model.snapshot = snapshot
        model.startupScope = nil
        model.signature = signature
        refreshCoordinator.pendingSignature = signature
        tintProvider.prepare(snapshot.forYouResults.map(\.song))
        tintProvider.prepare(Array(snapshot.recentSongs.prefix(15)))
        model.isPrepared = true
    }

    static func rehydrateInitialHomePayload(
        _ persisted: PersistedHomeSnapshot?,
        showsExternalAlbums: Bool = false,
        albumForTile: (PersistedHomeAlbumTile) -> Album?,
        songForID: (String) -> Song?
    ) -> InitialHomeSnapshotPayload? {
        guard let persisted,
              persisted.version == PersistedHomeSnapshot.currentVersion else { return nil }

        // A stale projection can still fill the first frame. Resolve every ID
        // against the current visible library so removed sources stay hidden.
        let heroCoverSongs = persisted.heroSongIDs.compactMap {
            songForID($0)
        }
        let cachedAlbums = (persisted.showsExternalAlbums ?? false) == showsExternalAlbums
            ? persisted.recentlyAddedAlbums : []
        let recentlyAddedAlbums = cachedAlbums.prefix(recentlyAddedAlbumPoolLimit).compactMap { tile in
            albumForTile(tile).map { album in
                HomeAlbumTile(
                    album: album,
                    artworkSong: tile.artworkSongID.flatMap {
                        songForID($0)
                    }
                )
            }
        }

        let recommendations = persisted.recommendations.compactMap { recommendation in
            songForID(recommendation.songID).map { song in
                MusicDiscoveryResult(
                    song: song,
                    score: recommendation.score,
                    reasons: recommendation.reasons.compactMap(MusicDiscoveryReason.init(rawValue:))
                )
            }
        }

        return InitialHomeSnapshotPayload(
            heroCoverSongs: heroCoverSongs,
            recentlyAddedAlbums: recentlyAddedAlbums,
            forYouResults: recommendations,
            recentlyAddedSongs: (persisted.recentlyAddedSongIDs ?? []).prefix(recentlyAddedSongPoolLimit).compactMap {
                songForID($0)
            }
        )
    }

    private func persistInitialHomeSnapshotCache(signature: HomeSnapshotSignature) {
        // 计数不知道(nil)时不写:写进去的是给下次启动对的数。
        guard model.highlightsSignature == signature,
              let nextHero = model.preparedNextHero,
              let visibleSongCount = signature.visibleSongCount,
              let visibleAlbumCount = signature.visibleAlbumCount,
              let visibleArtistCount = signature.visibleArtistCount else { return }
        let persisted = PersistedHomeSnapshot(
            version: PersistedHomeSnapshot.currentVersion,
            dayStamp: signature.dayStamp,
            visibleSongCount: visibleSongCount,
            visibleAlbumCount: visibleAlbumCount,
            visibleArtistCount: visibleArtistCount,
            recentSongIDs: signature.recentSongIDs,
            heroSongIDs: nextHero.songIDs,
            recentlyAddedAlbums: model.snapshot.recentlyAddedAlbums.map {
                PersistedHomeAlbumTile(
                    albumID: $0.album.id,
                    artworkSongID: $0.artworkSong?.id, preview: $0.album
                )
            },
            recommendations: model.snapshot.forYouResults.map {
                PersistedHomeRecommendation(
                    songID: $0.song.id,
                    score: $0.score,
                    reasons: $0.reasons.map(\.rawValue)
                )
            },
            heroSeed: nextHero.seed,
            showsExternalAlbums: signature.showsExternalAlbums,
            recentlyAddedSongIDs: model.snapshot.recentlyAddedSongs.map(\.id)
        )
        let capturedAt = ContinuousClock.now
        Task(priority: .utility) {
            await initialSnapshotCache.save(persisted, capturedAt: capturedAt)
        }
    }

    /// 冷启动的加载骨架,照用户自己的版面画:顶部封面关了就不画,区块按首页编辑里的顺序、
    /// 开关与排布(横排几行、网格、列表)画个大概,只画到填满一屏。读的只有界面设置和几个
    /// 现成的计数,不碰曲库内容,和原来的固定骨架一样轻。
    ///
    /// 顶部封面那块自己管呼吸:它的两颗按钮可能是真的(曲库装好前就能点),不能跟着整组
    /// 半透明、也不能被整组挡住点按。
    private var initialLoadingView: some View {
        let width = loadingSkeletonContentWidth
        let placeholders = loadingSkeletonSections
        let hasResume = showStartListening && ListeningIntentService.shared.resumeSongCount(player: player) != nil
        let hasSavedQueue = showContinueSpaces && (player.hasPlayableRememberedMusicSession || !player.queueBookmarkStore.bookmarks.isEmpty)
        let sections = homeSectionOrder.filter {
            placeholders.contains($0) || ($0 == .startListening && hasResume) || ($0 == .continueSpaces && hasSavedQueue)
        }
        let layout = usesTwoColumnHome
            ? AnyLayout(HomeTwoColumnSectionsLayout(spacing: 24))
            : AnyLayout(HomeSingleColumnSectionsLayout(spacing: 24))
        return VStack(alignment: .leading, spacing: 24) {
            if showHero {
                heroLoadingPlaceholder
            }
            layout {
                ForEach(sections) { section in
                    if section == .startListening && hasResume {
                        StartListeningShelf(arrangement: startListeningArrangement(homeLayout.style(for: section)))
                    } else if section == .continueSpaces && hasSavedQueue {
                        if activeHomeFilter == nil {
                            HomeContinueSpacesRow(books: [], openSpace: openSpace)
                        }
                        QueueBookmarksSection()
                    } else {
                        LoadingSkeletonGroup {
                            HomeLoadingSkeletonSection(
                                block: loadingSkeletonBlock(for: section, contentWidth: width),
                                surface: homeCardSurface
                            )
                        }
                    }
                }
            }
        }
    }

    /// 骨架里一块区块的内容宽度:单栏是整个画布减去两边留白,两栏是半个。
    private var loadingSkeletonContentWidth: CGFloat {
        // 还没量到画布时按常见手机的宽度估。
        let canvasWidth = homeCanvas.width > 0 ? homeCanvas.width : 393
        return max((usesTwoColumnHome ? canvasWidth / 2 : canvasWidth) - 40, 120)
    }

    private var loadingSkeletonSections: [HomeSectionKind] {
        let viewport = homeCanvas.height > 0
            ? Double(homeCanvas.height)
            : HomeLoadingSkeletonPolicy.unmeasuredViewportHeight
        let heroHeight = showHero ? Double(heroLoadingPlaceholderHeight) + 24 : 0
        let width = loadingSkeletonContentWidth
        return HomeLoadingSkeletonPolicy.sections(
            in: homeSectionOrder,
            isShown: showsSectionInLoadingSkeleton,
            estimatedHeight: { Double(loadingSkeletonBlock(for: $0, contentWidth: width).estimatedHeight(contentWidth: width)) },
            spacing: 24,
            // 封面占掉大半屏时也至少画下面一块;两栏时两栏各有一屏高。
            availableHeight: max(viewport - heroHeight, 1) * (usesTwoColumnHome ? 2 : 1)
        )
    }

    /// 骨架画不画这一块:开关、筛选与 `homeSectionContent` 一致;要看内容才知道有没有的区块,
    /// 只用几个现成的计数估一下(没听过歌就没有「继续听」和统计,没有有声内容就没有书)。
    private func showsSectionInLoadingSkeleton(_ section: HomeSectionKind) -> Bool {
        guard isSectionVisible(section) else { return false }
        if section.isCrossSpace, activeHomeFilter != nil { return false }
        switch section {
        case .continueListening, .stats:
            return !library.recentPlaybackSongIDsForSync.isEmpty
        case .booksInProgress, .audiobooks:
            return library.hasSpokenWordContent
        case .musicVideos:
            return library.hasMusicVideoContent
        case .recentlyAddedSongs:
            return PlaybackSurfaceCountsModel.musicSongCount(in: library) != 0
        default:
            return true
        }
    }

    /// 各区块真实排布的大概形状,尺寸取自各区块自己的取值。
    private func loadingSkeletonBlock(for section: HomeSectionKind, contentWidth: CGFloat) -> HomeLoadingSkeletonBlock {
        let style = homeLayout.style(for: section)
        let rows = HomeSectionLayoutPolicy.renderedRowCount(
            configured: homeLayout.rowCount(for: section),
            isCompactHeight: heightClass.isCompact
        )
        let album = coverCardWidth(for: section)
        let albumRow = HomeLoadingSkeletonBlock.Body.row(
            card: CGSize(width: album, height: Self.coverCardHeight(width: album)),
            artwork: album, circular: false, rows: rows, spacing: 14, inset: 20
        )
        // 网格的列数:按各区块自己的最小列宽在这一栏里排得下几列,手机上通常两列。
        func columns(minimum: CGFloat, spacing: CGFloat) -> Int {
            max(2, Int((contentWidth + spacing) / (minimum + spacing)))
        }
        func gridRows(_ section: HomeSectionKind, fallback: Int, columns: Int) -> Int {
            let count = sectionItemCount(section, fallback)
            return min(3, max(1, (count + columns - 1) / columns))
        }
        switch section {
        case .continueSpaces:
            return .init(.row(card: CGSize(width: album, height: album + 48), artwork: album, circular: false, rows: 1, spacing: 12, inset: 20))
        case .startListening:
            if style == .carousel {
                return .init(.row(card: CGSize(width: 120, height: 88), artwork: nil, circular: false, rows: rows, spacing: 10, inset: 20))
            }
            // 列数、首卡摆法和收起的张数都和真网格同一套算法,换上真卡片时高度不跳。
            let columns = ListeningIntentShelfPolicy.gridColumns(
                width: Double(contentWidth),
                spacing: Double(StartListeningShelf.gridSpacing),
                narrowColumns: homeLayout.columnCount(for: .startListening)
            )
            let lead = ListeningIntentShelfPolicy.leadPlacement(columns: columns, otherTiles: .max)
            let tiles = ListeningIntentShelfPolicy.collapsedGridCount(
                limit: sectionItemCount(.startListening, HomeSectionLayoutPolicy.defaultItemCount(for: .startListening)),
                columns: columns,
                available: .max,
                lead: lead
            )
            return .init(.tiles(columns: columns, lead: lead, count: tiles))
        case .albumPick:
            return .init(.card(height: 152))
        case .continueListening:
            if style == .list {
                let count = min(sectionItemCount(.continueListening, usesPadMetrics ? 8 : 5), 8)
                return .init(.list(rows: count, rowHeight: 60, artwork: 48, spacing: 8, filled: true))
            }
            let width: CGFloat = usesPadMetrics ? 300 : 250
            return .init(.row(card: CGSize(width: width, height: 60), artwork: nil, circular: false, rows: rows, spacing: 10, inset: 20))
        case .radio:
            // 一个电台都没有时这一块是一张添加卡片,没有标题。
            if radioStationsStore.stations.isEmpty {
                return .init(.card(height: 130), hasHeader: false)
            }
            return .init(.row(card: CGSize(width: album, height: album + 22), artwork: album, circular: false, rows: 1, spacing: 12, inset: 20))
        case .booksInProgress:
            switch homeLayout.booksInProgressStyle {
            case .carousel:
                return .init(.row(card: CGSize(width: album, height: album + 80), artwork: album, circular: false, rows: 1, spacing: 12, inset: 20))
            case .featured:
                return .init(.card(height: album + 220))
            case .list:
                return .init(.list(rows: min(sectionItemCount(section, 12), 3), rowHeight: 108, artwork: 64, spacing: 12, filled: false))
            }
        case .audiobooks:
            return .init(.row(card: CGSize(width: album, height: album + 46), artwork: album, circular: false, rows: 1, spacing: 12, inset: 20))
        case .podcasts:
            return .init(.row(card: CGSize(width: album, height: album + 67), artwork: album, circular: false, rows: 1, spacing: 12, inset: 20))
        case .quickAccess:
            if style == .carousel {
                return .init(.row(card: CGSize(width: 64, height: 76), artwork: 52, circular: false, rows: rows, spacing: 16, inset: 20))
            }
            return .init(.iconGrid(rows: gridRows(.quickAccess, fallback: 9, columns: 3)))
        case .forYou:
            if style == .list {
                let count = min(sectionItemCount(.forYou, usesPadMetrics ? 8 : 5), 8)
                return .init(.list(rows: count, rowHeight: 74, artwork: 54, spacing: 8, filled: true))
            }
            let card = usesPadMetrics ? CGSize(width: 372, height: 176) : CGSize(width: 316, height: 164)
            return .init(.row(card: card, artwork: nil, circular: false, rows: 1, spacing: 14, inset: 20))
        case .playlists:
            switch style {
            case .carousel: return .init(albumRow)
            case .grid:
                let count = columns(minimum: album, spacing: 16)
                return .init(.grid(columns: count, rows: gridRows(.playlists, fallback: usesPadMetrics ? 12 : 6, columns: count), circular: false))
            case .list:
                let count = min(sectionItemCount(.playlists, usesPadMetrics ? 5 : 4), 8)
                return .init(.list(rows: count, rowHeight: 68, artwork: 54, spacing: 0, filled: false))
            }
        case .folders:
            switch style {
            case .carousel: return .init(albumRow)
            case .grid: return .init(.grid(columns: columns(minimum: album, spacing: 16), rows: 2, circular: false))
            case .list: return .init(.list(rows: 3, rowHeight: 54, artwork: 54, spacing: 29, filled: false))
            }
        case .listeningRanking:
            if style == .carousel {
                return .init(.row(card: CGSize(width: 149, height: 161), artwork: 108, circular: false, rows: 1, spacing: 16, inset: 20))
            }
            // 名次榜:分类胶囊、领奖台与第四名以后的卡片。
            return .init(.card(height: 480))
        case .topArtists:
            if style == .grid {
                let count = columns(minimum: 92, spacing: 16)
                return .init(.grid(columns: count, rows: gridRows(.topArtists, fallback: usesPadMetrics ? 16 : 8, columns: count), circular: true))
            }
            return .init(.row(card: CGSize(width: 80, height: 102), artwork: 80, circular: true, rows: rows, spacing: 14, inset: 20))
        case .recentlyAdded:
            switch style {
            case .carousel: return .init(albumRow)
            case .grid:
                // 同 `recentlyAddedGridColumns`:iPad 最窄 150、手机横屏最窄 120,手机竖屏固定两列。
                let count = usesPadMetrics
                    ? columns(minimum: 150, spacing: 16)
                    : heightClass.isCompact ? columns(minimum: 120, spacing: 16) : 2
                return .init(.grid(columns: count, rows: gridRows(.recentlyAdded, fallback: usesPadMetrics ? 12 : 6, columns: count), circular: false))
            case .list:
                let count = min(sectionItemCount(.recentlyAdded, usesPadMetrics ? 8 : 6), 8)
                return .init(.list(rows: count, rowHeight: 68, artwork: 54, spacing: 0, filled: false))
            }
        case .stats:
            return .init(.card(height: 66), hasHeader: false)
        case .musicVideos:
            let count = sectionItemCount(.musicVideos, HomeSectionLayoutPolicy.defaultItemCount(for: .musicVideos))
            switch style {
            case .grid:
                // 两列 16:9 画面加两行字,估成整宽卡片一行行叠下来。
                let cardHeight = (contentWidth - 40 - 12) / 2 * 9 / 16 + 46
                let rows = min(3, max(1, (count + 1) / 2))
                return .init(.card(height: CGFloat(rows) * cardHeight + CGFloat(rows - 1) * 18))
            case .list:
                return .init(.list(rows: min(count, 6), rowHeight: 88, artwork: 72, spacing: 0, filled: false))
            case .carousel:
                let width = HomeMusicVideoMetrics.cardWidth(usesPadMetrics: usesPadMetrics)
                return .init(.row(card: CGSize(width: width, height: width * 9 / 16 + 46), artwork: nil, circular: false, rows: 1, spacing: 14, inset: 20))
            }
        case .recentlyAddedSongs:
            switch style {
            case .carousel:
                let width: CGFloat = usesPadMetrics ? 300 : 250
                return .init(.row(card: CGSize(width: width, height: 60), artwork: nil, circular: false, rows: rows, spacing: 10, inset: 20))
            case .list:
                let count = min(sectionItemCount(.recentlyAddedSongs, recentlyAddedSongsFallbackCount(.list)), 8)
                return .init(.list(rows: count, rowHeight: 61, artwork: 48, spacing: 0, filled: false))
            case .grid:
                // 同 `HomeRecentlyAddedSongsSection.gridColumns`:手机竖屏固定三列。
                let count = usesPadMetrics
                    ? columns(minimum: 130, spacing: 14)
                    : heightClass.isCompact ? columns(minimum: 110, spacing: 14) : 3
                return .init(.grid(columns: count, rows: gridRows(.recentlyAddedSongs, fallback: recentlyAddedSongsFallbackCount(.grid), columns: count), circular: false))
            }
        }
    }

    /// 顶部封面占位有多高,用来估下面还剩多少屏幕。
    private var heroLoadingPlaceholderHeight: CGFloat {
        #if os(iOS)
        if heroStyle == .wall {
            return heroCoverWallMetrics.cardHeight + 12
        }
        if heroStyle != .carousel {
            return heroFeaturedMetrics.cardHeight(captionHeight: 84) + 52
        }
        if compactCarouselPreview { return heightClass.value(154, compact: 96) }
        let metrics = heroCarouselMetrics
        return metrics.isCompactHeight ? metrics.carouselHeight : metrics.carouselHeight + 114
        #else
        return heightClass.value(154, compact: 96)
        #endif
    }

    /// 顶部那一块的占位,和换上来的内容同样高:封面轮播的形状(卡片叠放、转角、歌名与
    /// 两个按钮的位置都和轮播一样,换成真内容时只是封面在原位淡进来);手机横屏也是,
    /// 按横屏那种左边一栏、右边轮播的摆法画。
    ///
    /// 轮播的两颗按钮在有可放的源时就是真的:曲库没装好时点了先记下,装好再放,和换上来的
    /// 轮播里那两颗是同一个动作。大、中卡片与关掉顶部封面的版面本来没有这两颗,骨架也不画。
    @ViewBuilder
    private var heroLoadingPlaceholder: some View {
        #if os(iOS)
        if heroStyle == .wall {
            LoadingSkeletonGroup {
                HomeHeroCoverWallSkeleton(metrics: heroCoverWallMetrics)
                    .padding(.bottom, 12)
            }
        } else if heroStyle != .carousel {
            LoadingSkeletonGroup {
                VStack(alignment: .leading, spacing: 12) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(HomeHeroCarouselSkeletonCards.fill)
                        .frame(width: 120, height: 28)
                        .padding(.horizontal, 20)
                    HomeHeroFeaturedSkeleton(metrics: heroFeaturedMetrics)
                }
            }
        } else if compactCarouselPreview {
            libraryMixHeroFallback
                .disabled(startupSourceIDs.isEmpty)
        } else {
            HomeHeroCarouselSkeleton(
                metrics: heroCarouselMetrics,
                playback: startupSourceIDs.isEmpty ? nil : HomeHeroCarouselSkeleton.Playback(
                    shuffleAll: { playLibrary(shuffled: true) },
                    playAll: { playLibrary(shuffled: false) }
                )
            )
        }
        #else
        LoadingSkeletonGroup {
            heroCardLoadingPlaceholder
        }
        #endif
    }

    #if os(iOS)
    /// 紧凑高度时首页画布有多高,轮播按它定封面大小;竖屏、iPad 为 nil。
    private var heroCompactCanvasHeight: CGFloat? {
        heightClass.isCompact ? homeCanvas.height : nil
    }

    private var heroCarouselMetrics: HomeHeroCarouselMetrics {
        HomeHeroCarouselMetrics(viewportWidth: homeCanvas.width, compactCanvasHeight: heroCompactCanvasHeight)
    }

    private var heroFeaturedMetrics: HomeHeroFeaturedMetrics {
        HomeHeroFeaturedMetrics(viewportWidth: homeCanvas.width, compactCanvasHeight: heroCompactCanvasHeight, medium: heroStyle == .medium)
    }

    private var heroCoverWallMetrics: HomeHeroCoverWallMetrics {
        HomeHeroCoverWallMetrics(viewportWidth: homeCanvas.width, compactCanvasHeight: heroCompactCanvasHeight)
    }
    #endif

    private var heroCardLoadingPlaceholder: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(homeCardSurface)
            .frame(height: heightClass.value(154, compact: 96))
            .padding(.horizontal, 16)
    }

    private func refreshHomeSnapshot() {
        // 6c: 模型放掉了而目录读得到时照样刷新,只是不读整库数组(见 `scheduleLibraryHighlightsRefresh`)。
        guard library.isReady || Self.refreshesFromTheCatalog(library), showsMusicHomeSnapshot else { return }
        let released = !library.isReady
        guard isSceneActive, isHomeVisible, !playerCoversContent else {
            needsHomeRefreshWhenActive = true
            refreshCoordinator.cancelAll()
            return
        }
        guard model.isPrepared else { return }
        let signature = homeSnapshotSignature
        guard model.needsRefresh(for: signature) else { return }
        guard refreshCoordinator.pendingSignature != signature else { return }
        refreshCoordinator.pendingSignature = signature
        refreshCoordinator.lastRefreshAt = Date()

        let retainedRecommendations = model.snapshot.forYouResults.filter {
            library.unobservedVisibleSong(id: $0.song.id) != nil
        }
        let retainedHeroCovers = model.snapshot.heroCoverSongs.filter {
            library.unobservedVisibleSong(id: $0.id) != nil
        }
        let retainedRecentlyAddedAlbums = model.snapshot.recentlyAddedAlbums.filter {
            library.visibleAlbum(id: $0.id) != nil
        }
        let retainedRecentlyAddedSongs = model.snapshot.recentlyAddedSongs.filter {
            library.unobservedVisibleSong(id: $0.id) != nil
        }
        // 推荐要整份音乐的特征:模型不在内存里时在曲库目录建的特征表上算(R1),目录答不了时沿用手上的(15c 的 Q1)。
        let recommendationInput = showForYou && !released
            ? MusicDiscoveryEngine.recommendationSnapshot(in: library)
            : nil
        // Array copies are copy-on-write and therefore cheap on the main actor.
        // The detached worker below is the only place that traverses them.
        let visibleSongs = released ? [] : library.visibleSongs
        let visibleAlbums = released ? [] : library.visibleAlbums

        let startedAt = Date()
        let snapshot = makeHomeSnapshot(
            forYouResults: retainedRecommendations,
            heroCoverSongs: retainedHeroCovers,
            recentlyAddedAlbums: retainedRecentlyAddedAlbums,
            recentlyAddedSongs: retainedRecentlyAddedSongs
        )
        model.snapshot = snapshot
        model.signature = signature

        // Kick off background tint extraction for the visible cards.
        // Idempotent — cached songs are skipped.
        tintProvider.prepare(snapshot.forYouResults.map(\.song))
        tintProvider.prepare(Array(snapshot.recentSongs.prefix(15)))

        scheduleLibraryHighlightsRefresh(
            songs: visibleSongs,
            musicSongs: released ? [] : library.musicSongs,
            albums: visibleAlbums,
            recentSongs: released ? snapshot.recentSongs : library.recentlyPlayedSongs(limit: 30),
            playedAlbumKeys: recentlyPlayedAlbumKeys(),
            signature: signature,
            readsTheCatalogOnly: released
        )

        if showForYou {
            scheduleRecommendationRefresh(input: recommendationInput, signature: signature)
        } else {
            refreshCoordinator.recommendationTask?.cancel()
            refreshCoordinator.recommendationTask = nil
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        #if DEBUG
        plog(String(format: "🏠 home snapshot main %.0fms songs=%d albums=%d artists=%d",
                    elapsed * 1000,
                    signature.visibleSongCount ?? -1,
                    signature.visibleAlbumCount ?? -1,
                    signature.visibleArtistCount ?? -1))
        #else
        if elapsed > 0.08 {
            plog(String(format: "🏠 home snapshot refresh %.0fms songs=%d albums=%d artists=%d",
                        elapsed * 1000,
                        signature.visibleSongCount ?? -1,
                        signature.visibleAlbumCount ?? -1,
                        signature.visibleArtistCount ?? -1))
        }
        #endif
    }

    /// Hero 封面和最近专辑都需要遍历整库；它们与推荐一样不应该参与
    /// Tab 切换首帧。保留旧快照，后台算完后再一次性发布。
    /// `musicSongs` 给顶部封面与「最近添加的歌」用 —— 有声内容不该出现在顶部封面里;
    /// 最近添加的专辑仍按全部可见歌曲算。
    private func scheduleLibraryHighlightsRefresh(
        songs: [Song],
        musicSongs: [Song],
        albums: [Album],
        recentSongs: [Song],
        playedAlbumKeys: Set<String>,
        signature: HomeSnapshotSignature,
        readsTheCatalogOnly: Bool = false
    ) {
        guard showsMusicHomeSnapshot, isHomeVisible, isSceneActive, !playerCoversContent else { return }
        refreshCoordinator.libraryHighlightsTask?.cancel()
        let heroSeeds = currentHeroSeeds(for: signature)
        let baseKey = HomeHighlightsBase.LibraryKey(
            searchRevision: library.searchRevision,
            replacementToken: library.songReplacementToken,
            collectionRevision: library.visibleSongCollectionRevision,
            musicSongsRevision: library.musicSongsRevision,
            visibleSongs: library.visibleSongsVersion,
            albumCount: albums.count,
            includesExternalAlbums: signature.showsExternalAlbums
        )
        let reusableBase = refreshCoordinator.highlightsBase.flatMap { $0.key == baseKey ? $0 : nil }
        let cachedLatestAdded = reusableBase?.latestAdded
        let cachedAlbumTiles = reusableBase?.albumTiles
        // P2:目录可读时在目录上流式地算(结果相同、有界),读失败或目录不能读时照旧遍历内存里的整库数组。
        let catalogReader = PlaybackCatalogAccess.reader(for: library)
        refreshCoordinator.libraryHighlightsTask = Task { @MainActor in
            // 6c: 模型放掉了(`readsTheCatalogOnly`):最近播放按 id 从曲库目录取(S6),答不了就留着手上的。
            let recentSongs = readsTheCatalogOnly
                ? (await Self.recentMusicSongs(limit: 30, library: library) ?? recentSongs)
                : recentSongs
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .utility) { () -> ([Song], [HomeAlbumTile], TimeInterval, [Song], [String], [Song])? in
                let startedAt = Date()
                if let catalogReader {
                    do {
                        let highlights = try await Self.catalogLibraryHighlights(
                            reader: catalogReader,
                            cachedLatestAdded: cachedLatestAdded,
                            cachedAlbumTiles: cachedAlbumTiles,
                            recentSongs: recentSongs,
                            playedAlbumKeys: playedAlbumKeys,
                            seeds: heroSeeds,
                            albumLimit: Self.recentlyAddedAlbumPoolLimit,
                            includingExternalSongs: signature.showsExternalAlbums
                        )
                        let resolvedRecentSongs = recentSongs.isEmpty
                            ? Array(highlights.latestAdded.prefix(30))
                            : recentSongs
                        return (
                            highlights.heroCurrent,
                            highlights.albumTiles,
                            Date().timeIntervalSince(startedAt),
                            resolvedRecentSongs,
                            highlights.heroNext.map(\.id),
                            highlights.latestAdded
                        )
                    } catch {
                        plog("🏠 library highlights catalog read failed (\(error)); using the in-memory library")
                    }
                }
                // 模型不在内存里时手上没有整库数组:目录读不了就不算,留着上一次的(不发一份空的)。
                if readsTheCatalogOnly { return nil }
                // 两处都只要最近加入的头几十首: 有界选择一次, 不为它把整库复制、
                // 排序两遍(百万首各要几百 MB)。与 `sorted(by:).prefix` 结果相同。
                let latestAdded = cachedLatestAdded
                    ?? CarPlayListSelection.firstSorted(musicSongs.indices, limit: 60) {
                        musicSongs[$0].dateAdded > musicSongs[$1].dateAdded
                    }.map { musicSongs[$0] }
                let heroCovers = Self.makeHeroCoverSongs(
                    musicSongs: musicSongs,
                    latestAdded: latestAdded,
                    recentSongs: recentSongs,
                    playedAlbumKeys: playedAlbumKeys,
                    seeds: heroSeeds
                )
                let albumTiles = cachedAlbumTiles ?? Self.makeRecentlyAddedAlbumTiles(
                    songs: songs,
                    albums: albums,
                    limit: Self.recentlyAddedAlbumPoolLimit,
                    includingExternalSongs: signature.showsExternalAlbums
                )
                let resolvedRecentSongs = recentSongs.isEmpty
                    ? Array(latestAdded.prefix(30))
                    : recentSongs
                return (
                    heroCovers.current,
                    albumTiles,
                    Date().timeIntervalSince(startedAt),
                    resolvedRecentSongs,
                    heroCovers.next.map(\.id),
                    latestAdded
                )
            }
            let computed = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled, let payload = computed else { return }
            refreshCoordinator.highlightsBase = HomeHighlightsBase(
                key: baseKey, latestAdded: payload.5, albumTiles: payload.1
            )
            guard homeSnapshotSignature == signature else { return }
            // 首页正文都读同一个 snapshot，写一次整页重新描述。冷启动时先画的是上次
            // 存下的样子，后台算完多半一模一样，这时不写，免得刚开始滚动就整页重算。
            let recentlyAddedSongs = Array(payload.5.lazy.filter(\.isPlayable).prefix(Self.recentlyAddedSongPoolLimit))
            if model.snapshot.heroCoverSongs != payload.0
                || model.snapshot.recentlyAddedAlbums != payload.1
                || model.snapshot.recentSongs != payload.3
                || model.snapshot.recentlyAddedSongs.map(\.id) != recentlyAddedSongs.map(\.id) {
                var snapshot = model.snapshot
                snapshot.heroCoverSongs = payload.0
                snapshot.recentlyAddedAlbums = payload.1
                snapshot.recentSongs = payload.3
                snapshot.recentlyAddedSongs = recentlyAddedSongs
                model.snapshot = snapshot
            }
            model.preparedNextHero = (heroSeeds.next, payload.4)
            model.highlightsSignature = signature
            persistInitialHomeSnapshotCache(signature: signature)

            #if DEBUG
            if payload.2 > 0.02 {
                plog(String(
                    format: "🏠 library highlights background %.0fms songs=%d",
                    payload.2 * 1000,
                    songs.count
                ))
            }
            #endif
        }
    }

    /// 顶部封面轮播这一次与下一次打开的种子。一直开着跨了天,换成给下次准备的那组。
    private func currentHeroSeeds(for signature: HomeSnapshotSignature) -> HomeHeroCarouselSeeds {
        var seeds = model.heroSeeds ?? HomeHeroCarouselSeeds(prepared: nil, dayStamp: signature.dayStamp)
        seeds.advance(toDay: signature.dayStamp)
        model.heroSeeds = seeds
        return seeds
    }

    /// Capture array references on the main actor; prepare and score the
    /// recommendation input in the worker while the current page stays visible.
    /// `input` 为 nil:歌曲模型不在内存里,在曲库目录建的特征表上算(R1);目录答不了时不发布,沿用手上的那一份。
    private func scheduleRecommendationRefresh(
        input: MusicDiscoveryEngine.RecommendationSnapshot?,
        signature: HomeSnapshotSignature
    ) {
        guard showsMusicHomeSnapshot, isHomeVisible, isSceneActive, !playerCoversContent else { return }
        refreshCoordinator.recommendationTask?.cancel()
        refreshCoordinator.recommendationTask = Task { @MainActor in
            let fromCatalog = input == nil ? await MusicDiscoveryEngine.catalogDailyRecommendations(in: library, limit: 12) : nil
            let worker = Task.detached(priority: .utility) {
                let startedAt = Date()
                let results = input.map { MusicDiscoveryEngine.dailyRecommendations(from: $0.makeInput(), limit: 12, isCancelled: { Task.isCancelled }) }
                return (results ?? fromCatalog, Date().timeIntervalSince(startedAt))
            }
            let payload = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled, homeSnapshotSignature == signature, let results = payload.0 else { return }
            if model.snapshot.forYouResults != results {
                model.snapshot.forYouResults = results
            }
            model.recommendationSignature = signature
            tintProvider.prepare(results.map(\.song))
            persistInitialHomeSnapshotCache(signature: signature)

            #if DEBUG
            if payload.1 > 0.05 {
                plog(String(
                    format: "🏠 recommendations background %.0fms songs=%d",
                    payload.1 * 1000,
                    input?.songs.count ?? 0
                ))
            }
            #endif
        }
    }

    private func makeHomeSnapshot(
        forYouResults: [MusicDiscoveryResult],
        heroCoverSongs: [Song],
        recentlyAddedAlbums: [HomeAlbumTile],
        recentlyAddedSongs: [Song]
    ) -> HomeSnapshot {
        let snapshotStartedAt = Date()
        let recentSongs = makeRecentSongs()
        let summary = PlayHistoryStore.shared.statisticsSummary(in: .week)
        let topArtistHistory = PlayHistoryStore.shared.topArtists(in: .month, limit: Self.topArtistPoolLimit)
        let allPlaylists = library.playlists
        let likedPlaylist = allPlaylists.first {
            $0.id == MusicLibrary.likedSongsPlaylistID
        }
        let regularPlaylists = allPlaylists
            .filter { $0.id != MusicLibrary.likedSongsPlaylistID }
            .sorted { $0.updatedAt > $1.updatedAt }
        let playlistTiles = regularPlaylists.prefix(Self.playlistPoolLimit).map(makeHomePlaylistTile)
        let baseFinishedAt = Date()

        let heroFinishedAt = Date()
        let albumsFinishedAt = Date()
        // 曲库目录可读时常听艺人在后台从目录取(算好后换上),这一份先沿用上次的。
        let topArtistsReader = PlaybackCatalogAccess.reader(for: library)
        let topArtists = topArtistsReader == nil ? topArtistsForHome(history: topArtistHistory) : model.snapshot.topArtists
        if let topArtistsReader { refreshTopArtistsFromCatalog(reader: topArtistsReader, history: topArtistHistory) }
        let artistsFinishedAt = Date()
        let quickItems = makeHomeQuickItems(allPlaylists: allPlaylists)
        let quickFinishedAt = Date()

        let snapshot = HomeSnapshot(
            hasContent: PlaybackSurfaceCountsModel.visibleSongCount(in: library) != 0,
            statsGlimpse: summary.totalPlays > 0 ? summary : nil,
            forYouResults: forYouResults,
            recentSongs: recentSongs,
            heroCoverSongs: heroCoverSongs,
            recentlyAddedAlbums: recentlyAddedAlbums,
            recentlyAddedSongs: recentlyAddedSongs,
            topArtists: topArtists,
            topArtistsHasHistory: !topArtistHistory.isEmpty,
            playlists: playlistTiles,
            quickItems: quickItems,
            likedPlaylist: likedPlaylist
        )

        #if DEBUG
        let total = quickFinishedAt.timeIntervalSince(snapshotStartedAt)
        plog(String(
            format: "🏠 snapshot parts total=%.0fms base=%.0f hero=%.0f albums=%.0f artists=%.0f quick=%.0f",
            total * 1000,
            baseFinishedAt.timeIntervalSince(snapshotStartedAt) * 1000,
            heroFinishedAt.timeIntervalSince(baseFinishedAt) * 1000,
            albumsFinishedAt.timeIntervalSince(heroFinishedAt) * 1000,
            artistsFinishedAt.timeIntervalSince(albumsFinishedAt) * 1000,
            quickFinishedAt.timeIntervalSince(artistsFinishedAt) * 1000
        ))
        #endif

        return snapshot
    }

    private func makeHomePlaylistTile(_ playlist: Playlist) -> HomePlaylistTile {
        HomePlaylistTile(
            playlist: playlist,
            songCount: library.songCount(forPlaylist: playlist.id)
        )
    }

    /// 首页收藏区：收藏的顺序，目录除外（首页有自己的「目录」区块）。有声书和收藏页里一样摆进来，
    /// 只是这里先记下书的 id，见 `HomeQuickItem.book`。
    private func makeHomeQuickItems(
        allPlaylists: [Playlist]
    ) -> [HomeQuickItem] {
        let playlistsByID = Dictionary(
            allPlaylists.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return FavoriteCollectionStore.shared.references(library: library).compactMap { pin in
            switch pin.kind {
            case .album:
                return library.visibleAlbum(id: pin.itemID).map(HomeQuickItem.album)
            case .artist:
                return library.favoriteArtist(id: pin.itemID).map(HomeQuickItem.artist)
            case .playlist:
                if pin.itemID == MusicLibrary.likedSongsPlaylistID {
                    return .liked(
                        playlistsByID[MusicLibrary.likedSongsPlaylistID]
                            ?? Playlist(
                                id: MusicLibrary.likedSongsPlaylistID,
                                name: String(localized: "playlist_liked_name")
                            )
                    )
                }
                return playlistsByID[pin.itemID]
                    .map(makeHomePlaylistTile)
                    .map(HomeQuickItem.playlist)
            case .book:
                return .book(id: pin.itemID)
            case .folder:
                return nil
            }
        }
    }

    nonisolated static func makeRecentlyAddedAlbumTiles(
        songs: [Song],
        albums: [Album],
        limit: Int,
        includingExternalSongs: Bool
    ) -> [HomeAlbumTile] {
        // 旧实现先在 MusicLibrary 内把全库按专辑分组一次，再回到这里二次
        // 分组并逐专辑排序。万首库上仅这一段就会占用主线程约 40ms。
        // 单次遍历同时收集最近日期、第一首歌和第一首带封面的歌，避免
        // 创建两套包含所有歌曲的临时数组。
        var accumulators: [String: HomeAlbumAccumulator] = [:]
        accumulators.reserveCapacity(albums.count)
        var recentIndex = RecentlyAddedAlbumPolicy.Index(includingExternalSongs: includingExternalSongs)

        for song in songs {
            recentIndex.add(song)
            guard includingExternalSongs || song.isExternal != true,
                  let albumID = song.albumID, !albumID.isEmpty else { continue }
            let hasCover = song.coverArtFileName?.isEmpty == false

            if var accumulator = accumulators[albumID] {
                if Self.homeAlbumSongPrecedes(song, accumulator.firstSong) {
                    accumulator.firstSong = song
                }
                if hasCover {
                    if let firstCoveredSong = accumulator.firstCoveredSong {
                        if Self.homeAlbumSongPrecedes(song, firstCoveredSong) {
                            accumulator.firstCoveredSong = song
                        }
                    } else {
                        accumulator.firstCoveredSong = song
                    }
                }
                accumulators[albumID] = accumulator
            } else {
                accumulators[albumID] = HomeAlbumAccumulator(
                    firstSong: song,
                    firstCoveredSong: hasCover ? song : nil
                )
            }
        }

        return recentIndex.sorted(albums: albums, limit: limit)
            .map { album in
                let accumulator = accumulators[album.id]
                return HomeAlbumTile(
                    album: album,
                    artworkSong: accumulator?.firstCoveredSong ?? accumulator?.firstSong
                )
            }
    }

    nonisolated private static func homeAlbumSongPrecedes(_ lhs: Song, _ rhs: Song) -> Bool {
        let leftTrack = lhs.trackNumber ?? Int.max
        let rightTrack = rhs.trackNumber ?? Int.max
        if leftTrack != rightTrack { return leftTrack < rightTrack }
        return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
    }

    // MARK: - Stats Glimpse

    @ViewBuilder
    private func statsGlimpseSection(_ summary: PlayHistoryStore.Summary) -> some View {
        NavigationLink {
            ListeningStatsScreen(initialRange: .week, initiallyShowsLocalHistory: true)
                #if os(iOS)
                .minimalNavigationDetail()
                #endif
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("stats_title")
                        .font(.subheadline.weight(.semibold))
                    Text(String(
                        format: String(localized: "home_stats_glimpse_format"),
                        summary.totalPlays,
                        formattedDuration(summary.totalSec),
                        summary.activeDays
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(homeCardSurface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(.primary.opacity(0.06), lineWidth: 0.5)
                    }
            }
            .padding(.horizontal, 16)
        }
        .buttonStyle(.pmPressable)
    }

    /// Compact "Xh Ym" / "Ym" formatter for the stats glimpse line.
    /// Uses DateComponentsFormatter so locale-correct strings come
    /// out for Chinese / English without extra plumbing.
    private func formattedDuration(_ totalSec: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = totalSec >= 3600 ? [.hour, .minute] : [.minute]
        formatter.maximumUnitCount = 2
        return formatter.string(from: max(60, totalSec)) ?? "—"
    }

    /// Soft gradient tinted background pulled from a song's cover.
    /// Falls back to ultra-thin material when the tint hasn't been
    /// extracted yet (or the cover failed to load) — gives every
    /// card a consistent shape without blocking on extraction.
    @ViewBuilder
    private func tintedCardBackground(for song: Song) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        if let tint = tintProvider.tint(forSongID: song.id) {
            shape.fill(LinearGradient(
                colors: [tint.opacity(0.22), tint.opacity(0.06)],
                startPoint: .top,
                endPoint: .bottom
            ))
        } else {
            shape.fill(homeCardSurface)
        }
    }

    // MARK: - Library Hero / Today's Pick

    /// 用户库里随机抽 4 首带封面的歌, 在 hero 右侧错落拼贴。每次进入页面
    /// 重新洗一组, 让 hero 有「在看自己音乐」的存在感。挑过封面的, 没封面
    /// 的歌跳过 (放占位太单调)。 Used as cold-start fallback when no
    /// `todaysPick` can be derived (e.g. zero playback history AND no
    /// covered library songs at all).
    /// Daily-stable pick — yyyymmdd hash mod available pool. Stays
    /// the same all day so the user gets a "today's hero" feel
    /// without it shuffling on every refresh. Computed lazily from
    /// the cached home snapshot; recent songs are the cold-start
    /// fallback when forYou is empty.
    private var todaysPick: Song? {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day], from: Date())
        let stamp = (comps.year ?? 0) * 10000 + (comps.month ?? 0) * 100 + (comps.day ?? 0)
        let pool: [Song] = !forYouPicks.isEmpty ? forYouPicks
            : Array(model.snapshot.recentSongs.filter { $0.coverArtFileName?.isEmpty == false }.prefix(20))
        guard !pool.isEmpty else { return nil }
        let idx = abs(stamp) % pool.count
        return pool[idx]
    }

    /// 立体轮播保留全库播放，大、中卡片与封面墙进入每日推荐集合。
    @ViewBuilder
    private var libraryHeroSection: some View {
        #if os(iOS)
        if heroStyle == .wall {
            HomeHeroCoverWallSection(
                metrics: heroCoverWallMetrics,
                previewSongs: model.snapshot.heroCoverSongs,
                isInteractive: !editorMode,
                catalog: heroRecommendations
            )
        } else if heroStyle != .carousel {
            HomeHeroRecommendationSection(
                metrics: heroFeaturedMetrics,
                previewSongs: model.snapshot.heroCoverSongs,
                isInteractive: !editorMode,
                catalog: heroRecommendations
            )
        } else if model.snapshot.heroCoverSongs.count >= HomeHeroCarouselSelection.minimumCardCount {
            HomeHeroCarousel(
                songs: model.snapshot.heroCoverSongs,
                compactCanvasHeight: heroCompactCanvasHeight,
                isInteractive: !editorMode,
                playFromSong: playLibraryShuffled(startingWith:),
                shuffleAll: { playLibrary(shuffled: true) },
                playAll: { playLibrary(shuffled: false) }
            )
        } else {
            libraryMixHeroFallback
        }
        #else
        libraryMixHeroFallback
        #endif
    }

    @ViewBuilder
    private func todaysPickHero(pick: Song) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                CachedArtworkView(
                    coverRef: pick.coverArtFileName,
                    songID: pick.id,
                    size: 96, cornerRadius: 12,
                    sourceID: pick.sourceID,
                    filePath: pick.filePath,
                    fileFormat: pick.fileFormat
                )
                .shadow(color: .black.opacity(0.18), radius: 6, y: 3)

                VStack(alignment: .leading, spacing: 4) {
                    Text(greeting)
                        .font(.caption).fontWeight(.medium)
                        .foregroundStyle(.secondary)
                    Text("home_todays_pick_title")
                        .font(.title3).fontWeight(.bold)
                        .lineLimit(1)
                    Text(pick.title)
                        .font(.subheadline).fontWeight(.medium)
                        .lineLimit(1)
                    Text(library.artistDisplayName(for: pick) ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 两颗平分一行:窄屏或长文案的语言里字略缩一点,不折成两行把按钮撑高。
            HStack(spacing: 10) {
                Button {
                    playSong(pick)
                } label: {
                    Label("play", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.borderedProminent)
                .prominentLabelOnAccent()
                .clipShape(Capsule())

                Button {
                    playLibrary(shuffled: true)
                } label: {
                    Label("shuffle", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
            }
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(heroTintGradient(for: pick))
        }
        .padding(.horizontal, 16)
        .task(id: pick.id) {
            // Make sure the hero's tint gets extracted right away
            // even if it isn't part of the forYou row.
            tintProvider.prepare([pick])
        }
    }

    /// Hero background gradient: same per-song tint pattern as the
    /// list cards but stronger (Hero's bigger surface = bigger
    /// visual presence, can carry more saturation). Falls back to
    /// thinMaterial while extraction is pending.
    /// 返回 ShapeStyle 而不是 View, 让 RoundedRectangle.fill(_:) 能直接接住。
    /// (View 不能传给 fill, fill 要 ShapeStyle。)
    private func heroTintGradient(for song: Song) -> AnyShapeStyle {
        if let tint = tintProvider.tint(forSongID: song.id) {
            return AnyShapeStyle(LinearGradient(
                colors: [tint.opacity(0.32), tint.opacity(0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        } else {
            return AnyShapeStyle(Material.thin)
        }
    }

    /// Cold-start: no songs eligible for the today's pick. Keep the
    /// old library-mix CTA so the user always has something to tap.
    private var libraryMixHeroFallback: some View {
        VStack(spacing: heightClass.value(14, compact: 10)) {
            HStack(alignment: .center, spacing: 16) {
                Text("home_library_mix_title")
                    .font(.title3)
                    .fontWeight(.bold)
                    .lineLimit(heightClass.pick(2, compact: 1))
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)

                heroCoverCollage
            }

            // 同上:两颗平分一行,字不折行。
            HStack(spacing: 10) {
                Button {
                    playLibrary(shuffled: true)
                } label: {
                    Label("shuffle", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.borderedProminent)
                .prominentLabelOnAccent()
                .clipShape(Capsule())

                Button {
                    playLibrary(shuffled: false)
                } label: {
                    Label("play_all", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.bordered)
                .clipShape(Capsule())
            }
        }
        .padding(heroPadding)
        .background {
            Button(action: openLibrarySongs) {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(homeCardSurface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(.primary.opacity(0.06), lineWidth: 0.5)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("tab_songs"))
            .accessibilityHint(Text("library_browse"))
            .accessibilityIdentifier("homeLibraryHeroOpenSongs")
        }
        .padding(.horizontal, 16)
    }

    /// Hero 的内边距。手机横屏整块要控制在视口的四成以内,四周先收一档。
    private var heroPadding: CGFloat {
        heightClass.value(16, compact: 10)
    }

    /// 4 张封面错落叠放 — 用 ZStack 加旋转 + 偏移, 跟 Spotify Mix /
    /// Apple Music「For You」拼贴风格一致。封面与轮播是同一组(取前 4 张),
    /// 按日期稳定挑选, 同一天不换人。
    @ViewBuilder
    private var heroCoverCollage: some View {
        // 手机横屏整块 hero 要压到视口四成以内,拼贴跟着等比缩一档:
        // 封面、错开的距离、外框三处必须一起缩,只改外框会让封面溢出去压到文字。
        let size = heightClass.value(50, compact: 38)
        let radius = heightClass.value(8, compact: 6)
        let spread = heightClass.value(1, compact: 0.75)
        ZStack {
            // 4 张依次叠, 角度 + 偏移让它们看起来散开
            ForEach(Array(model.snapshot.heroCoverSongs.prefix(4).enumerated()), id: \.element.id) { index, song in
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: size,
                    cornerRadius: radius,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                .rotationEffect(.degrees(coverRotation(for: index)))
                .offset(coverOffset(for: index, spread: spread))
                .zIndex(Double(4 - index))
            }
            if model.snapshot.heroCoverSongs.isEmpty {
                Image(systemName: "music.note.list")
                    .font(.title)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(
            width: heightClass.value(110, compact: 90),
            height: heightClass.value(80, compact: 56)
        )
    }

    private func coverRotation(for index: Int) -> Double {
        switch index {
        case 0: return -10
        case 1: return -3
        case 2: return 5
        case 3: return 12
        default: return 0
        }
    }

    private func coverOffset(for index: Int, spread: CGFloat) -> CGSize {
        let base: CGSize
        switch index {
        case 0: base = CGSize(width: -28, height: 0)
        case 1: base = CGSize(width: -10, height: -4)
        case 2: base = CGSize(width: 10, height: 2)
        case 3: base = CGSize(width: 28, height: 0)
        default: base = .zero
        }
        return CGSize(width: base.width * spread, height: base.height * spread)
    }

    /// 顶部封面轮播的一组歌,规则见 `HomeHeroCarouselSelection`(最近听过 / 好久没听 / 最近添加,
    /// 一张专辑一张卡)。只从音乐里取:`musicSongs` 与 `recentSongs` 都已去掉有声内容,
    /// 电台和播客单集本来就不在曲库里。这一次的一组之外,顺手按下次打开的种子也挑好一组。
    ///
    /// `latestAdded`: 按加入时间从新到旧的前 60 首。`playedAlbumKeys`: 近 30 天放过的专辑,
    /// 「好久没听」那一组跳过它们。
    nonisolated static func makeHeroCoverSongs(
        musicSongs: [Song],
        latestAdded: [Song],
        recentSongs: [Song],
        playedAlbumKeys: Set<String>,
        seeds: HomeHeroCarouselSeeds
    ) -> (current: [Song], next: [Song]) {
        func candidate(_ song: Song) -> HomeHeroCarouselSelection.Candidate? {
            guard let key = heroAlbumKey(song) else { return nil }
            return HomeHeroCarouselSelection.Candidate(songID: song.id, albumKey: key)
        }

        // 整库只扫一遍,两个种子各一张候选表:只留排名靠前的几十张专辑,进表的那首歌
        // 顺手记下来,挑完按 id 取回。
        let seedOrder = [seeds.current, seeds.next]
        var pools = seedOrder.map {
            HomeHeroCarouselSelection.RediscoveryPool(seed: $0, playedAlbumKeys: playedAlbumKeys)
        }
        var byID: [String: Song] = [:]
        for (offset, song) in musicSongs.enumerated() {
            if offset & 0x1FFF == 0, Task.isCancelled { return ([], []) }
            guard let key = heroAlbumKey(song) else { continue }
            for index in pools.indices {
                if pools[index].consider(songID: song.id, albumKey: key, trackNumber: song.trackNumber) {
                    byID[song.id] = song
                }
            }
        }

        let recent = recentSongs.compactMap(candidate)
        let added = latestAdded.compactMap(candidate)
        for song in recentSongs + latestAdded { byID[song.id] = byID[song.id] ?? song }
        let picked = zip(seedOrder, pools).map { seed, pool in
            HomeHeroCarouselSelection.pick(
                recent: recent,
                added: added,
                rediscovery: pool.candidates(),
                seed: seed
            ).compactMap { byID[$0] }
        }
        return (picked[0], picked[1])
    }

    /// 没封面的歌不进顶部封面;有封面的按专辑(没有专辑按封面文件)去重。
    nonisolated private static func heroAlbumKey(_ song: Song) -> String? {
        guard let cover = song.coverArtFileName, !cover.isEmpty else { return nil }
        return HomeHeroCarouselSelection.albumKey(albumID: song.albumID, coverRef: cover)
    }

    /// 第一次打开、还没有上次存下的首页时先顶上的封面:从曲库开头找几张不同专辑的。
    /// 最多看两千首,不在主线程上扫整库;后台挑好的那一组随后换上。
    private static func provisionalHeroCoverSongs(from songs: [Song]) -> [Song] {
        var picked: [Song] = []
        var albums = Set<String>()
        for song in songs.prefix(2_000) {
            guard let key = heroAlbumKey(song), albums.insert(key).inserted else { continue }
            picked.append(song)
            if picked.count == HomeHeroCarouselSelection.cardCount { break }
        }
        return picked
    }

    /// 近 30 天放过的专辑键,给「好久没听」那一组排除用。播放记录最多几千条,按 id 查歌是 O(1)。
    private func recentlyPlayedAlbumKeys(now: Date = Date()) -> Set<String> {
        let cutoff = now.addingTimeInterval(-Double(HomeHeroCarouselSelection.rediscoveryWindowDays) * 86_400)
        var keys = Set<String>()
        var seenSongIDs = Set<String>()
        for entry in PlayHistoryStore.shared.entries where entry.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate {
            guard seenSongIDs.insert(entry.songID).inserted,
                  let song = library.unobservedVisibleSong(id: entry.songID),
                  let key = Self.heroAlbumKey(song) else { continue }
            keys.insert(key)
        }
        return keys
    }

    // MARK: - Quick Access

    /// 收藏区真正摆出来的条目:收藏的书要在首页的书架快照里找得到才摆(书还没分好、
    /// 书已经不在了都先跳过),摆几个照样按设置的条目数数。筛到音乐时书不摆,和别的跨类区块一样。
    private func visibleQuickItems(_ books: SpokenWordLibrarySnapshot) -> [HomeQuickItem] {
        let showsBooks = activeHomeFilter == nil
        return model.snapshot.quickItems.filter { item in
            guard case .book(let id) = item else { return true }
            return showsBooks && books.entriesByID[id] != nil
        }
    }

    @ViewBuilder
    private func quickAccessSection(_ style: HomeSectionLayoutStyle, books: SpokenWordLibrarySnapshot) -> some View {
        let items = Array(visibleQuickItems(books).prefix(
            sectionItemCount(.quickAccess, HomeSectionLayoutPolicy.defaultItemCount(for: .quickAccess))
        ))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("home_section_quick_access")
                    .font(.title3.weight(.bold))
                Spacer()
                // value 式:页里的卡片要压在这一页上面,见 `HomeSeeAllPage`。
                // plain:默认按钮样式会把字染成 App 主题色(主题跟随封面时就是封面色),
                // 和首页别的区块一样留灰。
                NavigationLink(value: HomeLibraryPage.quickAccess) {
                    HStack(spacing: 5) {
                        Text("see_all")
                        Image(systemName: "chevron.right").font(.caption)
                    }
                    .font(.subheadline)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("home.allFavorites")
            }
            .padding(.horizontal, 20)

            if style == .carousel {
                // 横排档去掉整块底卡:一行图标本来就不高,再包一层圆角面板
                // 会让它看着比内容重。
                HomeQuickAccessCarousel(
                    items: items,
                    rowCount: carouselRowCount(.quickAccess, itemCount: items.count)
                ) { item in
                    homeQuickDockItem(item, books: books)
                }
            } else {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: 10),
                        count: 3
                    ),
                    spacing: 14
                ) {
                    ForEach(items) { item in
                        homeQuickDockItem(item, books: books)
                    }
                }
                .padding(14)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(homeCardSurface)
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(.primary.opacity(0.06), lineWidth: 0.5)
                        }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    @ViewBuilder
    private func homeQuickDockItem(_ item: HomeQuickItem, books: SpokenWordLibrarySnapshot) -> some View {
        switch item {
        case .liked(let playlist):
            NavigationLink(value: playlist) {
                quickAccessDockLabel(title: String(localized: "sidebar_liked_songs")) {
                    QuickAccessArtworkView(item: .playlist(playlist), size: 52, cornerRadius: 9) {
                        likedSongsArtwork(size: 52)
                    }
                }
            }
            .buttonStyle(.pmPressable)
            .mediaZoomSource(.playlist, id: playlist.id)
        case .album(let album):
            NavigationLink(value: album) {
                quickAccessDockLabel(title: album.title) {
                    QuickAccessArtworkView(item: .album(album), size: 52, cornerRadius: 9) {
                        AlbumArtworkView(album: album, size: 52, cornerRadius: 9)
                    }
                }
            }
            .buttonStyle(.pmPressable)
            .mediaZoomSource(.album, id: album.id)
        case .artist(let artist):
            NavigationLink(value: artist) {
                quickAccessDockLabel(title: artist.name) {
                    QuickAccessArtworkView(item: .artist(artist), size: 52, cornerRadius: 9) {
                        ArtistArtworkView(artist: artist, size: 52, cornerRadius: 26)
                    }
                }
            }
            .buttonStyle(.pmPressable)
            .mediaZoomSource(.artist, id: artist.id)
        case .playlist(let tile):
            NavigationLink(value: tile.playlist) {
                quickAccessDockLabel(title: tile.playlist.name) {
                    QuickAccessArtworkView(item: .playlist(tile.playlist), size: 52, cornerRadius: 9) {
                        homePlaylistArtwork(tile, size: 52, cornerRadius: 9)
                    }
                }
            }
            .buttonStyle(.pmPressable)
            .mediaZoomSource(.playlist, id: tile.playlist.id)
        case .book(let id):
            // 和收藏页一样:点开是这本书,从那里接着听。
            if let entry = books.entriesByID[id] {
                NavigationLink {
                    SpokenWordBookDetailView(bookID: entry.id)
                } label: {
                    quickAccessDockLabel(title: entry.book.title) {
                        FavoriteBookArtwork(song: entry.songs.first, size: 52, cornerRadius: 9)
                    }
                }
                .buttonStyle(.pmPressable)
            }
        }
    }

    private func quickAccessDockLabel<Artwork: View>(
        title: String,
        @ViewBuilder artwork: () -> Artwork
    ) -> some View {
        VStack(spacing: 7) {
            artwork()
                .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .top)
        .contentShape(Rectangle())
    }

    private func likedSongsArtwork(size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.pink, Color.accentColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Image(systemName: "heart.fill")
                .font(.system(size: size * 0.32, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }

    // MARK: - Playlists

    @ViewBuilder
    private func playlistsSection(_ style: HomeSectionLayoutStyle) -> some View {
        let tiles = model.snapshot.playlists
        let cardWidth = coverCardWidth(for: .playlists)

        VStack(alignment: .leading, spacing: 10) {
            Text("home_section_playlists")
                .font(.title3.weight(.bold))
                .padding(.horizontal, 20)

            switch style {
            case .carousel:
                let shownTiles = tiles.prefix(sectionItemCount(.playlists, usesPadMetrics ? 16 : 12))
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: carouselRows(.playlists, height: Self.coverCardHeight(width: cardWidth), itemCount: shownTiles.count), spacing: 14) {
                        ForEach(shownTiles) { tile in
                            NavigationLink(value: tile.playlist) {
                                playlistCard(tile, width: cardWidth)
                            }
                            .buttonStyle(.pmPressable)
                            .mediaZoomSource(.playlist, id: tile.playlist.id)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .pmStopsAtVerticalBar()
            case .grid:
                // 歌单封面是固定尺寸视图,撑不满自适应列宽,所以列宽直接按卡片宽
                // 来定 —— 否则窄屏两列会在卡片之间裂开一道空隙。
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: cardWidth), spacing: 16, alignment: .top)],
                    spacing: 20
                ) {
                    ForEach(tiles.prefix(sectionItemCount(.playlists, usesPadMetrics ? 12 : 6))) { tile in
                        NavigationLink(value: tile.playlist) {
                            playlistCard(tile, width: cardWidth)
                        }
                        .buttonStyle(.pmPressable)
                        .mediaZoomSource(.playlist, id: tile.playlist.id)
                    }
                }
                .padding(.horizontal, 20)
                // iPhone Duo 竖栏:最右一列封面伸进竖栏,系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            case .list:
                VStack(spacing: 0) {
                    let displayed = Array(tiles.prefix(sectionItemCount(.playlists, usesPadMetrics ? 5 : 4)))
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { index, tile in
                        NavigationLink(value: tile.playlist) {
                            playlistListRow(tile)
                        }
                        .buttonStyle(.plain)
                        .mediaZoomSource(.playlist, id: tile.playlist.id)

                        if index < displayed.count - 1 {
                            Divider()
                                .padding(.leading, 66)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    /// 横排与网格共用一张卡,宽度固定 —— 否则 LazyHStack 会按内容自适应,
    /// 长短不一的歌单名把这一行撑得参差不齐。
    private func playlistCard(_ tile: HomePlaylistTile, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            homePlaylistArtwork(tile, size: width, cornerRadius: HomeCoverCardMetrics.cornerRadius)

            VStack(alignment: .leading, spacing: 2) {
                Text(tile.playlist.name)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(tile.songCount) " + String(localized: "songs_count"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private func homePlaylistArtwork(
        _ tile: HomePlaylistTile,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        PlaylistArtworkView(
            playlist: tile.playlist,
            size: size,
            cornerRadius: cornerRadius
        )
    }

    private func playlistListRow(_ tile: HomePlaylistTile) -> some View {
        let playlist = tile.playlist
        return HStack(spacing: 12) {
            homePlaylistArtwork(tile, size: 54, cornerRadius: 9)

            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(
                    "\(tile.songCount) "
                        + String(localized: "songs_count")
                        + " · "
                        + playlist.updatedAt.formatted(.relative(presentation: .named))
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    // MARK: - For You

    /// 本地每日推荐快照(与资料库推荐页同源)。智能服务可用时由 `HomeForYouSection`
    /// 重排并写理由;这里的原始顺序仍是主卡兜底挑歌用的那一份。
    private var displayedForYouResults: [MusicDiscoveryResult] {
        model.snapshot.forYouResults
    }

    private var forYouPicks: [Song] { displayedForYouResults.map(\.song) }

    private func forYouSection(_ style: HomeSectionLayoutStyle) -> some View {
        HomeForYouSection(
            results: displayedForYouResults,
            style: style,
            listLimit: sectionItemCount(.forYou, usesPadMetrics ? 8 : 5),
            usesPadMetrics: usesPadMetrics,
            editorMode: editorMode,
            cardSurface: homeCardSurface
        )
    }

    // MARK: - Continue Listening (formerly Recently Played)

    @ViewBuilder
    private func continueListeningSection(_ style: HomeSectionLayoutStyle) -> some View {
        RecentPlaybackSection(
            style: style,
            limit: sectionItemCount(.continueListening, style == .list ? (usesPadMetrics ? 8 : 5) : 12),
            rows: carouselRows(.continueListening, height: 60, spacing: 10, itemCount: 12).count,
            startupSongs: model.snapshot.recentSongs
        )
    }

    /// 纵向列表里要铺满一行 —— 沿用横排的固定宽度会在右侧留一条空白。
    private func continueListeningRow(_ song: Song, ordinal: Int, fillsWidth: Bool = false) -> some View {
        HStack(spacing: 10) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 48,
                cornerRadius: 8,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat
            )

            VStack(alignment: .leading, spacing: 2) {
                SongRowNumberedTitle(number: ordinal, title: song.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(
                    library.artistDisplayName(for: song)
                        ?? String(localized: "unknown_artist")
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Image(systemName: "play.circle.fill")
                .font(.title3)
                .foregroundStyle(.tint)
        }
        .padding(.horizontal, 6)
        .frame(
            width: fillsWidth ? nil : (usesPadMetrics ? 300 : 250),
            height: 60
        )
        .frame(maxWidth: fillsWidth ? .infinity : nil)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(homeCardSurface)
        }
        .contentShape(Rectangle())
    }

    private var homeCardSurface: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    private func makeRecentSongs() -> [Song] {
        let recent = library.recentlyPlayedSongs(limit: 30)
        if !recent.isEmpty { return recent }
        return model.snapshot.recentSongs.compactMap { library.unobservedVisibleSong(id: $0.id) }
    }

    // MARK: - Recently Added Albums

    /// 这块的封面大小:首页编辑里单独调过的照它,没调过的跟着老版本的全局大小。
    private func coverSize(for section: HomeSectionKind, in layout: HomeSectionLayoutConfiguration? = nil) -> HomeCoverSize {
        (layout ?? homeLayout).coverSize(for: section, following: legacyCoverSize)
    }

    /// 这块封面卡的边长,取值见 `HomeCoverCardMetrics`。经环境下发给接着听、书、播客、电台、文件夹几个区块,
    /// 专辑、歌单两块在这里直接用。大小相同的几块,封面照样对得齐。
    /// 一次排好几块时把解好的 `layout` 传进来,不必每块都重新解一遍存档。
    private func coverCardWidth(for section: HomeSectionKind, in layout: HomeSectionLayoutConfiguration? = nil) -> CGFloat {
        HomeCoverCardMetrics.width(
            usesPadMetrics: usesPadMetrics,
            isCompactHeight: heightClass.isCompact,
            size: coverSize(for: section, in: layout)
        )
    }

    /// 封面 + 两行说明文字。多行横排要用 LazyHGrid,而它要求行高固定。
    private static func coverCardHeight(width: CGFloat) -> CGFloat { width + 42 }

    /// 横排的行数由用户配置,1 行时等价于原来的 LazyHStack。
    /// 手机横屏只渲染一行 —— 存档里的行数不动,设置页仍显示用户选的值。
    /// 条目比行数少时只排条目那么多行:横排按列从上往下填,多出来的行是空的,
    /// 「继续听」只有一首时下面会白空一整行。
    private func carouselRows(
        _ section: HomeSectionKind,
        height: CGFloat,
        spacing: CGFloat = 14,
        itemCount: Int
    ) -> [GridItem] {
        Array(
            repeating: GridItem(.fixed(height), spacing: spacing, alignment: .top),
            count: carouselRowCount(section, itemCount: itemCount)
        )
    }

    private func carouselRowCount(_ section: HomeSectionKind, itemCount: Int) -> Int {
        let rows = HomeSectionLayoutPolicy.renderedRowCount(
            configured: homeLayout.rowCount(for: section),
            isCompactHeight: heightClass.isCompact
        )
        return min(rows, max(itemCount, 1))
    }

    @ViewBuilder
    private func recentlyAddedAlbumsSection(_ style: HomeSectionLayoutStyle) -> some View {
        let albums = model.snapshot.recentlyAddedAlbums

        VStack(alignment: .leading, spacing: style == .grid ? 14 : 10) {
            HStack(alignment: .firstTextBaseline) {
                Menu {
                    Toggle("home_show_preview_albums", isOn: $showsExternalAlbums)
                } label: {
                    HStack(spacing: 5) {
                        Text(HomeDiscoveryText.string("recent_albums"))
                            .font(.title3).fontWeight(.bold)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.recentAlbums.options")
                Spacer()
                HomeRecentlyAddedPlayButton(albumIDs: albums.map(\.album.id), includesExternalSongs: showsExternalAlbums)
                // value 式:页里的专辑卡要压在这一页上面,见 `HomeSeeAllPage`。
                NavigationLink(value: HomeLibraryPage.recentlyAddedAlbums) {
                    HStack(spacing: 5) {
                        Text("home_section_view_all")
                        Image(systemName: "chevron.right").font(.caption)
                    }
                    .font(.subheadline)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("home.recentAlbums.viewAll")
            }
            .padding(.horizontal, 20)

            switch style {
            case .carousel:
                // 横排一次只占一张卡的高度,这正是 issue #106 想要的:同样的内容
                // 不再吃掉整屏,后面的「继续听」还留在首屏里。
                let shownAlbums = albums.prefix(sectionItemCount(.recentlyAdded, usesPadMetrics ? 16 : 12))
                let cardWidth = coverCardWidth(for: .recentlyAdded)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: carouselRows(.recentlyAdded, height: Self.coverCardHeight(width: cardWidth), itemCount: shownAlbums.count), spacing: 14) {
                        ForEach(shownAlbums) { tile in
                            NavigationLink(value: HomeLibraryPage.recentAlbum(tile.id)) {
                                AlbumCardView(album: tile.album, showsSongCount: true)
                                    .frame(width: cardWidth)
                            }
                            .buttonStyle(.pmPressable)
                            .mediaZoomSource(.album, id: tile.album.id)
                            .contextMenu { Toggle("home_show_preview_albums", isOn: $showsExternalAlbums) }
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .pmStopsAtVerticalBar()
            case .list:
                VStack(spacing: 0) {
                    let displayed = Array(albums.prefix(sectionItemCount(.recentlyAdded, usesPadMetrics ? 8 : 6)))
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { index, tile in
                        NavigationLink(value: HomeLibraryPage.recentAlbum(tile.id)) {
                            albumListRow(tile.album)
                        }
                        .buttonStyle(.plain)
                        .mediaZoomSource(.album, id: tile.album.id)
                        .contextMenu { Toggle("home_show_preview_albums", isOn: $showsExternalAlbums) }

                        if index < displayed.count - 1 {
                            Divider().padding(.leading, 66)
                        }
                    }
                }
                .padding(.horizontal, 20)
            case .grid:
                LazyVGrid(columns: recentlyAddedGridColumns, spacing: 20) {
                    ForEach(albums.prefix(sectionItemCount(.recentlyAdded, usesPadMetrics ? 12 : 6))) { tile in
                        NavigationLink(value: HomeLibraryPage.recentAlbum(tile.id)) {
                            AlbumCardView(album: tile.album, showsSongCount: true)
                        }
                        .buttonStyle(.pmPressable)
                        .mediaZoomSource(.album, id: tile.album.id)
                        .contextMenu { Toggle("home_show_preview_albums", isOn: $showsExternalAlbums) }
                    }
                }
                .padding(.horizontal, 20)
                // iPhone Duo 竖栏:最右一列封面伸进竖栏,系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            }
        }
    }

    /// 「最近添加的歌曲」:摆出来几首按排布给默认值(列表六首、横排两行十二首、网格三列三行),
    /// 界面编辑里调过就照调的;播放键与点歌排进队列的是整份(最多 30 首)。
    private func recentlyAddedSongsSection(_ style: HomeSectionLayoutStyle) -> some View {
        let pool = model.snapshot.recentlyAddedSongs
        let shown = Array(pool.prefix(sectionItemCount(.recentlyAddedSongs, recentlyAddedSongsFallbackCount(style))))
        return HomeRecentlyAddedSongsSection(
            songs: shown,
            queue: pool,
            style: style,
            rows: carouselRowCount(.recentlyAddedSongs, itemCount: shown.count),
            usesPadMetrics: usesPadMetrics,
            isCompactHeight: heightClass.isCompact,
            isInteractive: !editorMode
        )
    }

    private func recentlyAddedSongsFallbackCount(_ style: HomeSectionLayoutStyle) -> Int {
        switch style {
        case .list: usesPadMetrics ? 8 : 6
        case .carousel: HomeSectionLayoutPolicy.defaultItemCount(for: .recentlyAddedSongs)
        case .grid: usesPadMetrics ? 12 : 9
        }
    }

    /// 「最近添加」网格的列方案。
    ///
    /// 手机竖屏照旧钉死两列 —— 换成按最小宽自适应的话，开了显示放大的小屏
    /// (逻辑宽 320) 会掉成一列。手机横屏反过来:一行只有两列时每列三百多点，
    /// 一张方形封面就占满整屏，所以按最小宽自适应铺成四五列。
    private var recentlyAddedGridColumns: [GridItem] {
        if usesPadMetrics {
            return [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .top)]
        }
        if heightClass.isCompact {
            return [GridItem(.adaptive(minimum: 120), spacing: 16, alignment: .top)]
        }
        return [
            GridItem(.flexible(), spacing: 16, alignment: .top),
            GridItem(.flexible(), spacing: 16, alignment: .top),
        ]
    }

    private func albumListRow(_ album: Album) -> some View {
        HStack(spacing: 12) {
            AlbumArtworkView(album: album, size: 54, cornerRadius: 9)

            VStack(alignment: .leading, spacing: 3) {
                Text(album.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(
                    (album.artistName ?? String(localized: "unknown_artist"))
                        + " · \(album.songCount) "
                        + String(localized: "songs_count")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    // MARK: - Top Artists

    /// Eight artists, ranked by recent listening — falls back to
    /// alphabetical library order when the user has no playback
    /// history yet (fresh install / no songs cleared the 30s
    /// scrobble threshold). Section title swaps between
    /// "frequently listened" and the generic "artists" depending
    /// which path produced the data.
    @ViewBuilder
    private func artistsSection(_ style: HomeSectionLayoutStyle) -> some View {
        let displayed = model.snapshot.topArtists
        let titleKey: LocalizedStringKey = model.snapshot.topArtistsHasHistory ? "home_top_artists_title" : "tab_artists"

        VStack(alignment: .leading, spacing: 10) {
            Text(titleKey)
                .font(.title3)
                .fontWeight(.bold)
                .padding(.horizontal, 20)

            if style == .grid {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 92), spacing: 14, alignment: .top)],
                    spacing: 16
                ) {
                    ForEach(displayed.prefix(sectionItemCount(.topArtists, usesPadMetrics ? 16 : 8))) { artist in
                        NavigationLink(value: artist) { artistBubble(artist) }
                            .buttonStyle(.pmPressable)
                            .mediaZoomSource(.artist, id: artist.id)
                    }
                }
                .padding(.horizontal, 20)
                // iPhone Duo 竖栏:最右一列头像伸进竖栏,系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            } else {
                let shownArtists = displayed.prefix(sectionItemCount(.topArtists, usesPadMetrics ? 16 : 8))
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: carouselRows(.topArtists, height: 104, itemCount: shownArtists.count), spacing: 14) {
                        ForEach(shownArtists) { artist in
                            NavigationLink(value: artist) { artistBubble(artist) }
                                .buttonStyle(.pmPressable)
                                .mediaZoomSource(.artist, id: artist.id)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .pmStopsAtVerticalBar()
            }
        }
    }

    private func artistBubble(_ artist: Artist) -> some View {
        VStack(spacing: 6) {
            ArtistArtworkView(artist: artist, size: 80, cornerRadius: 40)
            Text(artist.name).font(.caption).lineLimit(1).frame(width: 80)
        }
    }

    /// Map RankedItem (history) to the actual library Artist objects
    /// (NavigationLink needs the Artist value, not the ranked stub).
    /// Match by artist name. Top up with alphabetical leftovers when
    /// history doesn't fill the row.
    /// `topArtistsForHome` 在曲库目录上算:听过的艺人按名字对上可见艺人,不够的按艺人列表的顺序补,
    /// 算好后换进首页快照。
    private func refreshTopArtistsFromCatalog(reader: LibraryCatalogReader, history: [PlayHistoryStore.RankedItem]) {
        let names = history.map(\.title)
        let limit = Self.topArtistPoolLimit
        Task { @MainActor [model] in
            do {
                let artists = try await Self.catalogTopArtists(reader: reader, historyNames: names, limit: limit)
                guard model.snapshot.topArtists != artists else { return }
                model.snapshot.topArtists = artists
            } catch {
                plog("🏠 top artists catalog read failed (\(error)); using the in-memory library")
                let artists = topArtistsForHome(history: history)
                if model.snapshot.topArtists != artists { model.snapshot.topArtists = artists }
            }
        }
    }

    /// 同 `topArtistsForHome`:可见艺人里名字与听过的艺人一字不差的那位(按听的先后、去重),
    /// 不到 `limit` 位时按艺人列表的顺序补上没出现过的。
    nonisolated static func catalogTopArtists(
        reader: LibraryCatalogReader,
        historyNames: [String],
        limit: Int
    ) async throws -> [Artist] {
        try await reader.read { catalog in
            let keys = try catalog.artistKeys(visibleOnly: true).keys
            var result: [Artist] = []
            var seen = Set<String>()
            if !historyNames.isEmpty {
                let visibleKeys = Set(keys)
                var byName: [String: Artist?] = [:]
                for name in historyNames {
                    if byName[name] == nil {
                        let id = LibraryCatalogReader.artistIDs(forNames: [name]).first
                        let artist = try id.flatMap { try catalog.artistKey(id: $0) }
                            .flatMap { visibleKeys.contains($0) ? $0 : nil }
                            .flatMap { try catalog.artists(keys: [$0], visibleCounts: true).first }
                        byName[name] = .some(artist?.name == name ? artist : nil)
                    }
                    if let artist = byName[name] ?? nil, seen.insert(artist.id).inserted {
                        result.append(artist)
                    }
                }
            }
            var start = 0
            while result.count < limit, start < keys.count {
                let end = min(keys.count, start + max(limit, 64))
                for artist in try catalog.artists(keys: keys[start..<end], visibleCounts: true)
                where seen.insert(artist.id).inserted {
                    result.append(artist)
                    if result.count >= limit { break }
                }
                start = end
            }
            return result
        }
    }

    private func topArtistsForHome(history: [PlayHistoryStore.RankedItem]) -> [Artist] {
        // 6c: 目录读不了而模型也不在内存里:留着上一次的,不拿空数组排一份空的。
        guard library.isReady else { return model.snapshot.topArtists }
        guard !history.isEmpty else {
            return Array(library.visibleArtists.prefix(Self.topArtistPoolLimit))
        }
        let byName = Dictionary(library.visibleArtists.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var result: [Artist] = []
        var seen = Set<String>()
        for item in history {
            if let a = byName[item.title], !seen.contains(a.id) {
                result.append(a)
                seen.insert(a.id)
            }
        }
        if result.count < Self.topArtistPoolLimit {
            for a in library.visibleArtists where !seen.contains(a.id) {
                result.append(a)
                seen.insert(a.id)
                if result.count >= Self.topArtistPoolLimit { break }
            }
        }
        return result
    }



    // MARK: - Empty

    private var emptyView: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 24)
            EmptyStateView(
                titleKey: "welcome_title",
                descriptionKey: "home_empty_desc",
                systemImage: "externaldrive.badge.plus",
                actionLabel: "manage_sources",
                action: { openSourcesManagement() }
            )
            .padding(.horizontal, 24)
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    /// 直达「设置 › 音乐源」。以前只切到设置页的首屏，新用户还得自己在列表里找
    /// 「音乐源」这一行；资料库空状态上的同名按钮走的也是这一处，两个入口落点一致。
    private func openSourcesManagement() {
        #if os(iOS)
        SettingsNavigation.shared.open(SettingsPage.sources.id)
        #else
        switchToSettingsTab?()
        #endif
    }

    private func playSong(_ song: Song) {
        if !library.isReady && !Self.refreshesFromTheCatalog(library) {
            guard song.isPlayable, startupSourceIDs.contains(song.sourceID) else { return }
            Task { await player.play(queue: [song], startingAt: 0) }
            return
        }
        plog("🏠 playSong TAPPED: '\(song.title)' id=\(song.id.prefix(12)) path=\(song.filePath)")

        // Build queue from recently played songs, supplemented by library.
        // Those are songs only; a chapter found by search plays on its own
        // rather than running on into music. 环境音同样单独放(循环着)。
        if !library.isReady {
            // 6c: 模型放掉了:这一首是什么、最近放过的歌都从曲库目录问(S6),不装模型。
            Task {
                let isSpokenWord = await Self.isNonMusic(song.id, library: library) ?? false
                let recent = isSpokenWord ? [song] : (await Self.recentMusicSongs(limit: 50, library: library) ?? [])
                playSong(song, isSpokenWord: isSpokenWord, queueSongs: recent)
            }
            return
        }
        let isSpokenWord = library.nonMusicSongIDs.contains(song.id)
        playSong(song, isSpokenWord: isSpokenWord, queueSongs: isSpokenWord ? [song] : library.recentlyPlayedSongs(limit: 50))
    }

    private func playSong(_ song: Song, isSpokenWord: Bool, queueSongs recentQueue: [Song]) {
        var queueSongs = recentQueue
        plog("🏠 recentlyPlayed queue: \(queueSongs.count) songs, first3=\(queueSongs.prefix(3).map(\.title))")

        // If tapped song isn't in recent list, prepend it
        if !queueSongs.contains(where: { $0.id == song.id }) {
            queueSongs.insert(song, at: 0)
            plog("🏠 song not in recent, prepended")
        }

        // Supplement with library songs if queue is too small. As IDs: the
        // rest of the library is resolved off the main actor, one window at
        // a time, instead of being copied here song by song.
        if queueSongs.count < 20, !isSpokenWord {
            let existingIDs = Set(queueSongs.map(\.id))
            let leading = queueSongs.filteredPlayable().map(\.id)
            guard let startIndex = leading.firstIndex(of: song.id) else {
                plog("🏠 tapped song dropped by playable filter — skipping")
                return
            }
            player.shuffleEnabled = false
            SiriMediaInteractionDonor.donate(song: song)
            // 目录可读时整库那一段在目录里拼(同一张列表),否则照旧从内存模型拼。
            let request = CatalogLibraryQueueRequest(
                leadingIDs: leading, startIndex: startIndex, kinds: [.music], excludedIDs: existingIDs
            )
            Task {
                if await player.playLibraryFromCatalog(request) { return }
                // 目录拼不出来时照旧从整份音乐拼;模型不在内存里时先占用装回来(6c)。
                let music = await library.withSongModel(.legacyPage) { library.musicSongs }
                var ids = leading
                ids.reserveCapacity(leading.count + music.count)
                for candidate in music where !existingIDs.contains(candidate.id) {
                    ids.append(candidate.id)
                }
                plog("🏠 setQueue: \(ids.count) songs, startIndex=\(startIndex)")
                await player.play(queueIDs: ids, startingAt: startIndex)
            }
            return
        }

        // Drop non-playable entries so auto-advance can't land on a Phase A
        // bare song. The tapped song itself was already filtered to
        // playable by SongRowView's tap intercept; if it slipped through
        // (recently-played list with stale data) bail rather than crash
        // on an empty queue or play a song that isn't in the queue.
        queueSongs = queueSongs.filteredPlayable()
        guard let startIndex = queueSongs.firstIndex(where: { $0.id == song.id }) else {
            plog("🏠 tapped song dropped by playable filter — skipping")
            return
        }
        plog("🏠 setQueue: \(queueSongs.count) songs, startIndex=\(startIndex), songAtIndex='\(queueSongs[startIndex].title)'")
        player.shuffleEnabled = false
        let resolved = queueSongs[startIndex]
        plog("🏠 calling player.play(song: '\(resolved.title)')")
        SiriMediaInteractionDonor.donate(song: resolved)
        Task { await player.play(queue: queueSongs, startingAt: startIndex) }
    }

    /// 先放这一首,其余音乐随机接在后面(顶部封面轮播)。同 `playLibrary`,只把 id 交出去,
    /// 过滤与打乱在后台做;这一首在整库里还会再出现一次,排队时只留开头那次。
    private func playLibraryShuffled(startingWith song: Song) {
        guard library.isReady || Self.refreshesFromTheCatalog(library) else {
            SiriMediaInteractionDonor.donate(song: song)
            startupPlayback.start(shuffled: true, library: library, player: player,
                sourceIDs: startupSourceIDs, startingWith: song.id, currentSourceIDs: { startupSourceIDs })
            return
        }
        // 点的这一首照放; 后面整库接上的不含不喜欢的歌(#193)。
        // 目录可读时整库那一段在目录里拼;关随机、捐交互放在确定有歌可放之后(同原来的空库判断)。
        let request = CatalogLibraryQueueRequest(
            leadingIDs: [song.id], order: .shuffledAfterStart, kinds: [.music], excludedIDs: library.dislikedSongIDs
        )
        Task {
            let handled = await player.playLibraryFromCatalog(request) {
                player.shuffleEnabled = false
                SiriMediaInteractionDonor.donate(song: song)
            }
            guard !handled else { return }
            // 目录拼不出来时照旧从整份音乐拼;模型不在内存里时先占用装回来(6c)。
            let ids = await library.withSongModel(.legacyPage) { library.musicSongIDsExcludingDisliked }
            guard !ids.isEmpty else { return }
            player.shuffleEnabled = false
            SiriMediaInteractionDonor.donate(song: song)
            await player.play(queueIDs: [song.id] + ids, startingAt: 0, order: .shuffledAfterStart)
        }
    }

    private func playLibrary(shuffled: Bool) {
        guard library.isReady || Self.refreshesFromTheCatalog(library) else {
            startupPlayback.start(shuffled: shuffled, library: library, player: player,
                sourceIDs: startupSourceIDs, currentSourceIDs: { startupSourceIDs })
            return
        }
        // Skip cloud songs that haven't been backfilled yet — they have no
        // duration / cover / metadata and would land in the queue with a
        // blank progress bar. Once backfill catches up they become eligible.
        // Only IDs leave the main actor's hands here: the whole library is
        // filtered and shuffled off it, and only the first window is resolved.
        // Disliked songs (#193) are left out of a whole-library play.
        // 目录可读时 id 列表在目录里拼(同一张列表),否则照旧从内存模型拼。
        let order: LargeQueueRequestOrder = shuffled ? .shuffled : .asGiven
        let request = CatalogLibraryQueueRequest(order: order, kinds: [.music], excludedIDs: library.dislikedSongIDs)
        Task {
            let handled = await player.playLibraryFromCatalog(request) { player.shuffleEnabled = false }
            guard !handled else { return }
            // 目录拼不出来时照旧从整份音乐拼;模型不在内存里时先占用装回来(6c)。
            let ids = await library.withSongModel(.legacyPage) { library.musicSongIDsExcludingDisliked }
            guard !ids.isEmpty else { return }
            player.shuffleEnabled = false
            await player.play(queueIDs: ids, order: order)
        }
    }
}

/// 首页「最近添加」标题右边那颗播放键(#390):从最新的专辑起,把最近加进来的歌连着放;长按可以随机放。
/// 队列怎么取见 `MusicLibrary.recentlyAddedPlaybackQueue`。
private struct HomeRecentlyAddedPlayButton: View {
    let albumIDs: [String]
    let includesExternalSongs: Bool
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        Button { play(shuffled: false) } label: {
            Label("home_play_recently_added", systemImage: "play.fill")
                .labelStyle(.iconOnly)
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .disabled(albumIDs.isEmpty)
        .contextMenu {
            Button("play", systemImage: "play.fill") { play(shuffled: false) }
            Button("shuffle", systemImage: "shuffle") { play(shuffled: true) }
        }
        .accessibilityIdentifier("home.recentAlbums.playLatest")
    }

    private func play(shuffled: Bool) {
        HomeDiscoveryPlayback.playRecentlyAdded(
            albumIDs: albumIDs, includingExternalSongs: includesExternalSongs, shuffled: shuffled,
            library: library, player: player
        )
    }
}

// MARK: - Library highlights from the catalog (P2)

extension HomeView {
    /// `scheduleLibraryHighlightsRefresh` 在目录上算的那一份:最近加入的前 60 首、顶部封面两组、
    /// 最近添加的专辑卡。与内存路径同一套规则,结果有界;遍历是流式的,内存只占一批。
    struct CatalogLibraryHighlights: Sendable {
        let latestAdded: [Song]
        let heroCurrent: [Song]
        let heroNext: [Song]
        let albumTiles: [HomeAlbumTile]
    }

    /// - 最近加入:音乐按库内顺序走一遍,稳定地留加入时间最新的 60 首(同 `firstSorted(... > ...)`)。
    /// - 顶部封面:同一趟里喂两个种子的候选池(同 `makeHeroCoverSongs`)。
    /// - 最近添加的专辑:全部可见内容(音乐那一趟 + 非音乐一趟)按专辑记最新加入时间
    ///   (`RecentlyAddedAlbumPolicy.Index` 的规则),排好后只把前几张按 id 物化成可见专辑;
    ///   封面歌按库内顺序在这几张专辑的歌里挑(同 `makeRecentlyAddedAlbumTiles`)。
    nonisolated static func catalogLibraryHighlights(
        reader: LibraryCatalogReader,
        cachedLatestAdded: [Song]?,
        cachedAlbumTiles: [HomeAlbumTile]?,
        recentSongs: [Song],
        playedAlbumKeys: Set<String>,
        seeds: HomeHeroCarouselSeeds,
        albumLimit: Int,
        includingExternalSongs: Bool
    ) async throws -> CatalogLibraryHighlights {
        try await reader.read { catalog in
            let latestLimit = 60
            let tracksAlbums = cachedAlbumTiles == nil
            var latest: [Song] = []
            let seedOrder = [seeds.current, seeds.next]
            var pools = seedOrder.map {
                HomeHeroCarouselSelection.RediscoveryPool(seed: $0, playedAlbumKeys: playedAlbumKeys)
            }
            var byID: [String: Song] = [:]
            var latestDates: [String: Date] = [:]
            var externalAlbumIDs = Set<String>()

            func noteAlbumDate(_ song: Song) {
                guard let albumID = song.albumID, !albumID.isEmpty else { return }
                if !includingExternalSongs, song.isExternal == true {
                    externalAlbumIDs.insert(albumID)
                } else {
                    latestDates[albumID] = max(latestDates[albumID] ?? .distantPast, RecentlyAddedAlbumPolicy.date(for: song))
                }
            }

            try catalog.forEachSong(.visibleMusic) { _, song in
                if cachedLatestAdded == nil,
                   latest.count < latestLimit || song.dateAdded > latest[latest.count - 1].dateAdded {
                    // 相同加入时间的排在先出现的后面(稳定)。
                    var low = 0
                    var high = latest.count
                    while low < high {
                        let middle = (low + high) / 2
                        if latest[middle].dateAdded >= song.dateAdded { low = middle + 1 } else { high = middle }
                    }
                    latest.insert(song, at: low)
                    if latest.count > latestLimit { latest.removeLast() }
                }
                if let key = Self.heroAlbumKey(song) {
                    for index in pools.indices {
                        if pools[index].consider(songID: song.id, albumKey: key, trackNumber: song.trackNumber) {
                            byID[song.id] = song
                        }
                    }
                }
                if tracksAlbums { noteAlbumDate(song) }
                return true
            }
            let latestAdded = cachedLatestAdded ?? latest

            // 顶部封面:同 `makeHeroCoverSongs` 的收尾。
            func candidate(_ song: Song) -> HomeHeroCarouselSelection.Candidate? {
                guard let key = Self.heroAlbumKey(song) else { return nil }
                return HomeHeroCarouselSelection.Candidate(songID: song.id, albumKey: key)
            }
            let recent = recentSongs.compactMap(candidate)
            let added = latestAdded.compactMap(candidate)
            for song in recentSongs + latestAdded { byID[song.id] = byID[song.id] ?? song }
            let picked = zip(seedOrder, pools).map { seed, pool in
                HomeHeroCarouselSelection.pick(
                    recent: recent,
                    added: added,
                    rediscovery: pool.candidates(),
                    seed: seed
                ).compactMap { byID[$0] }
            }

            let albumTiles: [HomeAlbumTile]
            if let cachedAlbumTiles {
                albumTiles = cachedAlbumTiles
            } else {
                // 非音乐的可见内容(有声、播客、环境音、只在歌单里的)也算专辑的加入时间,同内存路径用 `visibleSongs`。
                let otherKinds = Set(LibraryCatalogContentKind.allCases).subtracting([.music])
                try catalog.forEachSong(LibrarySongScope(kinds: otherKinds)) { _, song in
                    noteAlbumDate(song)
                    return true
                }
                albumTiles = try Self.catalogRecentlyAddedAlbumTiles(
                    latestDates: latestDates,
                    externalAlbumIDs: externalAlbumIDs,
                    limit: albumLimit,
                    includingExternalSongs: includingExternalSongs,
                    in: catalog
                )
            }
            return CatalogLibraryHighlights(
                latestAdded: latestAdded,
                heroCurrent: picked[0],
                heroNext: picked[1],
                albumTiles: albumTiles
            )
        }
    }

    /// 最近添加的专辑卡:按专辑最新加入时间从新到旧、同时间按 id(`RecentlyAddedAlbumPolicy.sorted`),
    /// 只要可见专辑(全是外部歌曲的专辑在不含外部时不要);前几张按 id 物化。
    nonisolated private static func catalogRecentlyAddedAlbumTiles(
        latestDates: [String: Date],
        externalAlbumIDs: Set<String>,
        limit: Int,
        includingExternalSongs: Bool,
        in catalog: LibraryCatalog
    ) throws -> [HomeAlbumTile] {
        guard limit > 0, !latestDates.isEmpty else { return [] }
        // 有日期的专辑都满足「不全是外部歌曲」;没有日期的可见专辑排在最后,前 `limit` 张里轮不到它们
        // (可见专辑都有可见音乐,音乐那一趟已经记过日期)。
        let ordered = latestDates.keys.sorted { lhs, rhs in
            let left = latestDates[lhs] ?? .distantPast
            let right = latestDates[rhs] ?? .distantPast
            return left == right ? lhs < rhs : left > right
        }
        // 排在前面的可能是有声书、播客这类不算可见专辑的;取不够就多看一段。
        var prefixCount = min(ordered.count, max(limit * 2, limit + 16))
        var albums: [Album] = []
        while true {
            let wanted = Set(ordered.prefix(prefixCount))
            let byID = try Self.visibleAlbumsByID(wanted, in: catalog)
            albums = ordered.prefix(prefixCount).compactMap { byID[$0] }
            if albums.count >= limit || prefixCount >= ordered.count { break }
            prefixCount = min(ordered.count, prefixCount * 4)
        }
        albums = Array(albums.prefix(limit))

        // 封面歌:这张专辑可见的歌里按库内顺序看,先有封面的、再任意一首,按曲号、标题挑最前的。
        return try albums.map { album in
            let rowids = try catalog.albumSongRowList(albumID: album.id).rowids.sorted()
            var firstSong: Song?
            var firstCoveredSong: Song?
            for song in try catalog.songs(rowids: rowids.prefix(LibraryScale.maxMaterializedRows)) {
                guard includingExternalSongs || song.isExternal != true, song.albumID == album.id else { continue }
                if let current = firstSong {
                    if Self.homeAlbumSongPrecedes(song, current) { firstSong = song }
                } else {
                    firstSong = song
                }
                if song.coverArtFileName?.isEmpty == false {
                    if let covered = firstCoveredSong {
                        if Self.homeAlbumSongPrecedes(song, covered) { firstCoveredSong = song }
                    } else {
                        firstCoveredSong = song
                    }
                }
            }
            return HomeAlbumTile(album: album, artworkSong: firstCoveredSong ?? firstSong)
        }
    }

    /// 按 id 找可见专辑(目录按专辑键分批物化,找齐就停)。
    nonisolated private static func visibleAlbumsByID(_ wanted: Set<String>, in catalog: LibraryCatalog) throws -> [String: Album] {
        guard !wanted.isEmpty else { return [:] }
        let keys = try catalog.albumKeys(visibleOnly: true).keys
        var byID: [String: Album] = [:]
        var start = 0
        while start < keys.count, byID.count < wanted.count {
            let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
            for album in try catalog.albums(keys: keys[start..<end], visibleCounts: true)
            where wanted.contains(album.id) && byID[album.id] == nil {
                byID[album.id] = album
            }
            start = end
        }
        return byID
    }
}
