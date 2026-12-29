#if DEBUG && os(iOS)
import AVFAudio
import PrimuseKit
import SwiftUI

/// 调试构建的取证页，`PRIMUSE_VISUAL_EVIDENCE=libraryDetail` 启动时替换根视图。
///
/// 手头没有 iPhone Duo 内屏（iOS 27.1 模拟器只有 Duo，内屏要人在 Device Hub 里拖铰链展开），
/// 就在 Duo 外屏上按固定尺寸的框渲染真实的播放页、首页与各详情页：框里按那台设备的尺寸等级、
/// 安全区与「是不是 iPhone」渲染，看宽画布上的版式。
///
/// - `PRIMUSE_EVIDENCE_SET`：`inner`（默认，Duo 内屏两种推算尺寸下的各页，含分栏的「接下来播放」与桌面半折）/
///   `phone`（手机横屏的沉浸歌词与播放页）/ `details`（五种详情页在内屏两种尺寸下的两栏）/
///   `player`（播放页在 Duo 上的各种情况：分栏展开与收起、竖握、两种半折、分屏半幅、外屏）。
/// - `PRIMUSE_EVIDENCE_ONLY=<n>`：只画这一组里的第 n 个框（从 0 数），放到整屏那么大。
/// - `PRIMUSE_EVIDENCE_ALBUM` / `PRIMUSE_EVIDENCE_ARTIST` / `PRIMUSE_EVIDENCE_PLAYLIST`：标题片段，默认取第一张 / 第一位 / 第一张。
/// 播放页的几个框配合 `PRIMUSE_AUTOPLAY_SONG`（`PRIMUSE_AUTOPLAY_PAUSE=1` 定住进度）。
/// - `PRIMUSE_EVIDENCE_MORPH=<页面>`：只画这一页的一个框，每隔 `PRIMUSE_EVIDENCE_MORPH_INTERVAL` 秒（默认 3）在
///   `PRIMUSE_EVIDENCE_MORPH_VIEWPORTS`（默认 `outer,inner`；可选 `outer` `inner` `innerSmall` `innerPortrait`
///   `phone` `phoneLandscape` `innerHalf`）之间换一次尺寸，模拟开合、转屏，录屏看换构图的过渡；框在外屏与内屏
///   之间换（常规宽高翻转）时按根上同一个判定做整屏归位（`ScreenChangeTransitionPolicy`）。
/// 有竖栏的视口（内屏横握、外屏竖握）框里按有竖栏排：内容铺到竖栏底下，播放页的次要操作排进竖栏那一列。
struct LibraryDetailEvidenceHost: View {
    @Environment(MusicLibrary.self) private var library
    @State private var homeModel = HomeView.Model()
    /// 首页晚两秒再挂上：取证页在启动那一刻就替换了根视图，首页若在场景还没进入前台时出现，
    /// 它等「回到前台」的那次刷新永远等不到，一直停在加载占位。
    @State private var mountsHome = false

    private enum Page: String {
        case player, lyrics, immersive, queue, tabletop, home, album, artist, genre, playlist, smart
        /// 分栏收起右栏之后 / 书本半折(折痕竖在中间)。
        case collapsed, bookfold
    }

    fileprivate struct Viewport {
        let name: String
        let size: CGSize
        let top: CGFloat
        let leading: CGFloat
        let trailing: CGFloat
        let bottom: CGFloat
        var isCompactHeight = false
        var isRegularWidth = false
        /// 这个视口有系统竖栏（在尾侧那条安全区里）：框里按有竖栏排，内容铺到竖栏底下。
        var hasVerticalBar = false

        /// 换屏过渡按同一个判定比较前后两个视口（框总是铺满「屏幕」）。
        var canvas: ScreenChangeTransitionPolicy.Canvas {
            ScreenChangeTransitionPolicy.Canvas(
                screenID: nil,
                width: Double(size.width),
                height: Double(size.height),
                screenWidth: Double(size.width),
                screenHeight: Double(size.height),
                isRegularWidth: isRegularWidth,
                isRegularHeight: !isCompactHeight,
                isPhone: true
            )
        }
    }

    private struct Frame: Identifiable {
        let page: Page
        let viewport: Viewport
        var id: String { "\(page.rawValue)-\(viewport.name)" }
        var label: String {
            "\(page.rawValue) · \(viewport.name) \(Int(viewport.size.width))×\(Int(viewport.size.height))"
        }

        /// 交给播放页的调试模式(见 `pmDebugPlayerMode`)。
        var debugPlayerMode: String {
            page == .bookfold ? "player" : page.rawValue
        }
    }

    /// 内屏：官方像素推算的 890×626 与模拟器画面缓冲推算的 951×669 两种都摆上。
    /// 横握时系统竖栏在尾侧（与外屏竖握同侧），顶部没有状态栏那一条；安全区是按实拍截图估的。
    fileprivate static let inner = Viewport(name: "Duo inner sim", size: CGSize(width: 951, height: 669),
                                            top: 0, leading: 0, trailing: 84, bottom: 20, isRegularWidth: true,
                                            hasVerticalBar: true)
    fileprivate static let innerSmall = Viewport(name: "Duo inner", size: CGSize(width: 890, height: 626),
                                                 top: 0, leading: 0, trailing: 84, bottom: 20, isRegularWidth: true,
                                                 hasVerticalBar: true)
    fileprivate static let innerPortrait = Viewport(name: "Duo inner port", size: CGSize(width: 669, height: 951),
                                                    top: 24, leading: 0, trailing: 0, bottom: 20, isRegularWidth: true)
    fileprivate static let outerPortrait = Viewport(name: "Duo outer", size: CGSize(width: 466, height: 678),
                                                    top: 0, leading: 0, trailing: 84, bottom: 34,
                                                    hasVerticalBar: true)
    fileprivate static let phonePortrait = Viewport(name: "phone", size: CGSize(width: 393, height: 852),
                                                    top: 59, leading: 0, trailing: 0, bottom: 34)
    fileprivate static let phoneLandscape = Viewport(name: "landscape", size: CGSize(width: 852, height: 393),
                                                     top: 0, leading: 59, trailing: 59, bottom: 21, isCompactHeight: true)
    /// 内屏分屏多任务的半幅窗口:紧凑宽度,不带竖栏(竖栏在另一个 App 那一侧)。
    fileprivate static let innerHalf = Viewport(name: "Duo inner half", size: CGSize(width: 470, height: 669),
                                                top: 0, leading: 0, trailing: 0, bottom: 20)
    fileprivate static let seLandscape = Viewport(name: "SE land", size: CGSize(width: 667, height: 375),
                                                  top: 0, leading: 0, trailing: 0, bottom: 0, isCompactHeight: true)
    fileprivate static let proMaxLandscape = Viewport(name: "Pro Max land", size: CGSize(width: 956, height: 440),
                                                      top: 0, leading: 62, trailing: 62, bottom: 21,
                                                      isCompactHeight: true, isRegularWidth: true)

    private let set: String
    private let onlyIndex: Int?
    private let albumNeedle: String
    private let artistNeedle: String
    private let playlistNeedle: String
    private let morphPage: Page?
    private let morphViewports: [Viewport]
    private let morphInterval: Double
    @State private var morphStep = 0
    /// 模拟换屏：框在「常规宽 + 常规高」与其它之间翻转时（外屏 ⇄ 内屏），按根上同一个判定触发整屏归位。
    @State private var screenChangeGeneration = 0
    @State private var screenChangeAxis: ScreenChangeTransitionPolicy.Axis = .horizontal

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        morphPage = environment["PRIMUSE_EVIDENCE_MORPH"].flatMap(Page.init(rawValue:))
        morphViewports = (environment["PRIMUSE_EVIDENCE_MORPH_VIEWPORTS"] ?? "outer,inner")
            .split(separator: ",")
            .compactMap { Self.viewport(named: String($0)) }
        morphInterval = environment["PRIMUSE_EVIDENCE_MORPH_INTERVAL"].flatMap(Double.init) ?? 3
        set = environment["PRIMUSE_EVIDENCE_SET"]?.lowercased() ?? "inner"
        onlyIndex = environment["PRIMUSE_EVIDENCE_ONLY"].flatMap(Int.init)
        albumNeedle = environment["PRIMUSE_EVIDENCE_ALBUM"]?.lowercased() ?? ""
        artistNeedle = environment["PRIMUSE_EVIDENCE_ARTIST"]?.lowercased() ?? ""
        playlistNeedle = environment["PRIMUSE_EVIDENCE_PLAYLIST"]?.lowercased() ?? ""
    }

    private var frames: [Frame] {
        var result: [Frame] = []
        switch set {
        case "details":
            result = [Page.album, .artist, .genre, .playlist, .smart].flatMap { page in
                [Frame(page: page, viewport: Self.inner), Frame(page: page, viewport: Self.innerSmall)]
            }
        case "player":
            // 播放页在 Duo 上的各种情况(功能 C):分栏展开 / 收起、歌词 / 接下来播放、竖握、两种半折、分屏半幅、外屏。
            result = [
                Frame(page: .player, viewport: Self.inner),
                Frame(page: .queue, viewport: Self.inner),
                Frame(page: .collapsed, viewport: Self.inner),
                Frame(page: .collapsed, viewport: Self.innerSmall),
                Frame(page: .player, viewport: Self.innerPortrait),
                Frame(page: .tabletop, viewport: Self.innerPortrait),
                Frame(page: .bookfold, viewport: Self.inner),
                Frame(page: .player, viewport: Self.innerHalf),
                Frame(page: .player, viewport: Self.outerPortrait),
                Frame(page: .lyrics, viewport: Self.outerPortrait),
            ]
        case "phone":
            result = [
                Frame(page: .immersive, viewport: Self.phoneLandscape),
                Frame(page: .immersive, viewport: Self.seLandscape),
                Frame(page: .immersive, viewport: Self.proMaxLandscape),
                Frame(page: .player, viewport: Self.phoneLandscape),
                Frame(page: .lyrics, viewport: Self.phoneLandscape),
            ]
        default:
            result = [
                Frame(page: .player, viewport: Self.inner),
                Frame(page: .player, viewport: Self.innerSmall),
                Frame(page: .lyrics, viewport: Self.inner),
                Frame(page: .immersive, viewport: Self.inner),
                Frame(page: .immersive, viewport: Self.innerSmall),
                Frame(page: .player, viewport: Self.innerPortrait),
                Frame(page: .home, viewport: Self.inner),
                Frame(page: .album, viewport: Self.inner),
                Frame(page: .album, viewport: Self.innerSmall),
                Frame(page: .artist, viewport: Self.inner),
                Frame(page: .playlist, viewport: Self.inner),
                Frame(page: .smart, viewport: Self.inner),
                Frame(page: .album, viewport: Self.innerPortrait),
                Frame(page: .queue, viewport: Self.inner),
                Frame(page: .tabletop, viewport: Self.innerPortrait),
            ]
        }
        if let onlyIndex {
            return result.indices.contains(onlyIndex) ? [result[onlyIndex]] : []
        }
        return result
    }

    private static func viewport(named name: String) -> Viewport? {
        switch name {
        case "outer": return outerPortrait
        case "inner": return inner
        case "innerSmall": return innerSmall
        case "innerPortrait": return innerPortrait
        case "phone": return phonePortrait
        case "phoneLandscape": return phoneLandscape
        case "innerHalf": return innerHalf
        default: return nil
        }
    }

    var body: some View {
        if set == "radio" {
            RadioHomeEvidenceHost()
        } else {
            libraryFrames
        }
    }

    private var libraryFrames: some View {
        let album = library.catalogAlbums().first { albumNeedle.isEmpty || $0.title.lowercased().contains(albumNeedle) }
        let artist = library.catalogArtists().first { artistNeedle.isEmpty || $0.name.lowercased().contains(artistNeedle) }
        return GeometryReader { geometry in
            if let album, let artist, let morphPage, morphViewports.count > 1 {
                // 同一个页面、同一个框，只换尺寸：页面自己的视图身份不变，和真机开合、转屏一样。
                let widest = morphViewports.map(\.size.width).max() ?? 1
                let tallest = morphViewports.map(\.size.height).max() ?? 1
                let scale = min(
                    (geometry.size.width - Self.margin * 2) / widest,
                    (geometry.size.height - Self.margin * 2 - Self.labelHeight - 2) / tallest
                )
                let viewport = morphViewports[morphStep % morphViewports.count]
                framed(Frame(page: morphPage, viewport: viewport), scale: scale, album: album, artist: artist)
                    .padding(Self.margin)
                    .task {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(morphInterval))
                            let previous = morphViewports[morphStep % morphViewports.count]
                            let next = morphViewports[(morphStep + 1) % morphViewports.count]
                            if let change = ScreenChangeTransitionPolicy.change(from: previous.canvas, to: next.canvas) {
                                screenChangeGeneration += 1
                                screenChangeAxis = change.axis
                            }
                            morphStep += 1
                        }
                    }
            } else if let album, let artist {
                let frames = frames
                let rows = Self.rows(for: frames, in: geometry.size)
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(rows.indices, id: \.self) { index in
                        HStack(alignment: .top, spacing: Self.columnSpacing) {
                            ForEach(rows[index].frames) { frame in
                                framed(frame, scale: rows[index].scale, album: album, artist: artist)
                            }
                        }
                    }
                }
                .padding(Self.margin)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 整页不吃模拟器自己的安全区：框里的页面只能看到下面按视口补上的那一份。
        .ignoresSafeArea()
        .background(Color(white: 0.08).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func framed(_ frame: Frame, scale: CGFloat, album: Album, artist: Artist) -> some View {
        let viewport = frame.viewport
        let size = viewport.size
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: frame.label)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
                .frame(width: size.width * scale, alignment: .leading)
            page(frame, album: album, artist: artist)
                .environment(\.pmIsPhoneIdiom, true)
                // 取证页跑在 Duo 外屏上：框里模拟的是别的视口，不带外屏自己的系统竖栏；
                // 视口本身有竖栏（内屏横握）时按它自己的那一条排。
                .environment(\.pmDebugSuppressesVerticalBar, true)
                .environment(\.pmDebugSimulatedVerticalBarEdge, viewport.hasVerticalBar ? .trailing : nil)
                .environment(\.verticalSizeClass, viewport.isCompactHeight ? .compact : .regular)
                .environment(\.horizontalSizeClass, viewport.isRegularWidth ? .regular : .compact)
                // 框就是模拟的那扇窗：和尺寸等级同一次更新换尺寸（真机上由根视图按窗口写入）。
                .environment(\.pmWindowCanvasSize, size)
                .safeAreaPadding(EdgeInsets(
                    top: viewport.top,
                    leading: viewport.leading,
                    bottom: viewport.bottom,
                    trailing: viewport.trailing
                ))
                .frame(width: size.width, height: size.height)
                // 模拟换屏（外屏 ⇄ 内屏）时和真机根上同一个整屏归位。
                .pmScreenChangeSettle(trigger: screenChangeGeneration, axis: screenChangeAxis)
                .overlay(alignment: .trailing) {
                    // 系统竖栏的位置（按钮本身由系统画，这里只标出那一条）。
                    if viewport.trailing > 0 {
                        Color.cyan.opacity(0.12)
                            .frame(width: viewport.trailing)
                            .allowsHitTesting(false)
                    }
                }
                .clipped()
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: size.width * scale, height: size.height * scale, alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: 6 * scale))
        }
    }

    @ViewBuilder
    private func page(_ frame: Frame, album: Album, artist: Artist) -> some View {
        switch frame.page {
        case .album:
            NavigationStack { AlbumDetailView(album: album) }
        case .artist:
            NavigationStack { ArtistDetailView(artist: artist) }
        case .genre:
            if let genre = library.catalogGenres().first {
                NavigationStack { DebugGenreDetailEvidencePage(genre: genre) }
            } else {
                Text(verbatim: "no genre")
            }
        case .playlist:
            if let playlist = library.playlists.first(where: {
                playlistNeedle.isEmpty || $0.name.lowercased().contains(playlistNeedle)
            }) {
                NavigationStack { PlaylistDetailView(playlist: playlist) }
            } else {
                Text(verbatim: "no playlist")
            }
        case .smart:
            if let smart = library.smartPlaylists.first {
                NavigationStack { SmartPlaylistDetailView(smartPlaylistID: smart.id) }
            } else {
                Text(verbatim: "no smart playlist")
            }
        case .player, .lyrics, .immersive, .queue, .tabletop, .collapsed, .bookfold:
            // 播放页在外壳里是整屏铺开、自己读窗口安全区的一层，这里照样不吃框的安全区。
            // 桌面半折那一框模拟一道横在屏幕中间的折痕。
            NowPlayingView()
                .environment(\.pmDebugPlayerMode, frame.debugPlayerMode)
                .environment(\.pmDebugViewportSafeArea, UIEdgeInsets(
                    top: frame.viewport.top,
                    left: frame.viewport.leading,
                    bottom: frame.viewport.bottom,
                    right: frame.viewport.trailing
                ))
                .environment(
                    \.pmDebugFoldAxis,
                    frame.page == .tabletop ? .horizontal : (frame.page == .bookfold ? .vertical : nil)
                )
                .ignoresSafeArea()
        case .home:
            if mountsHome {
                HomeView(model: homeModel, openLibrarySongs: {})
                    .environment(homeModel)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task {
                        try? await Task.sleep(for: .seconds(2))
                        mountsHome = true
                    }
            }
        }
    }

    // MARK: - 排版：所有框一屏放下

    private static let margin: CGFloat = 10
    private static let rowSpacing: CGFloat = 8
    private static let columnSpacing: CGFloat = 8
    private static let labelHeight: CGFloat = 13

    private struct Row {
        var frames: [Frame]
        var scale: CGFloat
    }

    /// 所有框用同一个缩放比例（看得出各视口的真实大小关系），按宽度折行；
    /// 从大往小试比例，取第一个整页放得下的。
    private static func rows(for frames: [Frame], in container: CGSize) -> [Row] {
        let width = container.width - margin * 2
        let height = container.height - margin * 2
        var scale: CGFloat = 1
        while scale > 0.05 {
            let rows = flow(frames, scale: scale, width: width)
            let total = rows.reduce(CGFloat(0)) { sum, row in
                sum + (row.frames.map(\.viewport.size.height).max() ?? 0) * scale + labelHeight + 2
            } + CGFloat(max(0, rows.count - 1)) * rowSpacing
            if total <= height, !rows.contains(where: { row in
                row.frames.contains { $0.viewport.size.width * scale > width }
            }) {
                return rows
            }
            scale -= 0.005
        }
        return flow(frames, scale: 0.05, width: width)
    }

    private static func flow(_ frames: [Frame], scale: CGFloat, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current: [Frame] = []
        var used: CGFloat = 0
        for frame in frames {
            let frameWidth = frame.viewport.size.width * scale
            if !current.isEmpty, used + columnSpacing + frameWidth > width {
                rows.append(Row(frames: current, scale: scale))
                current = []
                used = 0
            }
            used += (current.isEmpty ? 0 : columnSpacing) + frameWidth
            current.append(frame)
        }
        if !current.isEmpty { rows.append(Row(frames: current, scale: scale)) }
        return rows
    }
}

private struct PMDebugPlayerModeKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct PMDebugViewportSafeAreaKey: EnvironmentKey {
    static let defaultValue: UIEdgeInsets? = nil
}

extension EnvironmentValues {
    /// 取证页让播放页一出现就进入某种模式：`lyrics`（歌词）/ `immersive`（全屏歌词）。
    var pmDebugPlayerMode: String? {
        get { self[PMDebugPlayerModeKey.self] }
        set { self[PMDebugPlayerModeKey.self] = newValue }
    }

    /// 取证框模拟的视口的安全区:播放页按它当作窗口安全区(框里读到的窗口是外屏自己的)。
    var pmDebugViewportSafeArea: UIEdgeInsets? {
        get { self[PMDebugViewportSafeAreaKey.self] }
        set { self[PMDebugViewportSafeAreaKey.self] = newValue }
    }
}
#endif

#if DEBUG && os(iOS)
/// 用独立电台清单和播放会话检查首页切台与管理页滚动，不把测试电台写入本机收藏。
private struct RadioHomeEvidenceHost: View {
    @State private var model = HomeView.Model()
    @State private var fixture = SongLocationEvidenceFixture()
    private static let stations: RadioStationsStore = {
        let port = UInt16(ProcessInfo.processInfo.environment["PRIMUSE_RADIO_TEST_PORT"] ?? "") ?? 1
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("radio-home-test.json")
        let store = RadioStationsStore(storeURL: url)
        for index in 1...42 {
            store.upsertFromRemote(RadioStation(
                id: "test-radio-\(index)", name: "Station \(index)",
                streamURL: "http://127.0.0.1:\(port)/\(index).mp3",
                sortOrder: index, folderName: index <= 30 ? "East" : "West",
                tagNames: index <= 30 ? ["Pop"] : ["Talk"]
            ))
        }
        for (rank, index) in [3, 5, 2].enumerated() {
            store.markPlayed("test-radio-\(index)", at: Date(timeIntervalSince1970: Double(100 - rank)))
        }
        return store
    }()

    var body: some View {
        HomeView(model: model, openLibrarySongs: {})
            .environment(model)
            .environment(fixture.library)
            .environment(fixture.sources)
            .environment(fixture.player)
            .environment(Self.stations)
            .onChange(of: fixture.player.currentRadioStation?.id) { _, id in
                if let id { Self.stations.markPlayed(id) }
            }
            .safeAreaInset(edge: .bottom) {
                let player = fixture.player
                Text(verbatim: player.currentRadioStation?.id ?? "-")
                    .accessibilityIdentifier("radioFixture.transport")
                    .accessibilityValue(Text(verbatim: player.isPlaying ? "playing" : "idle"))
            }
    }
}

@MainActor
private final class SongLocationEvidenceFixture {
    static var showsContentTags: Bool {
        ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_CONTENT_TAGS"] == "1"
    }
    /// `PRIMUSE_LOCATION_PAGE=artistAlbums`：一位艺人自己的几张专辑，加上他在别人专辑里客串的几张。
    static var showsArtistAlbums: Bool {
        ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_PAGE"] == "artistAlbums"
    }
    static let featuredArtistName = "Fixture Soloist"
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        SongLocationEvidenceFixture.showsArtistAlbums ? "artist-albums-fixture"
            : SongLocationEvidenceFixture.showsContentTags ? "song-content-fixture" : "song-location-fixture"
    )
    let library: MusicLibrary
    let player: AudioPlayerService
    let folderModel = HomeDiscoveryModel()
    let sources: SourcesStore
    lazy var offlineFailureSourceManager = SourceManager(sourcesProvider: {
        [MusicSource(id: "location-fixture", name: "Location Source", type: .local)]
    })
    var playlist: Playlist?
    private var testsOfflineFailure: Bool {
        ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_PAGE"] == "artistOfflineFailure"
    }
    var targetID: String {
        let index = ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_TARGET"] ?? "3990"
        return Self.showsContentTags ? "location-0" : "location-\(index)"
    }

    init() {
        library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let defaults = UserDefaults(suiteName: "primuse.song-location.fixture")!
        player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
    }

    /// 自己的六张专辑每张两首；另外四位艺人各一张专辑，每张一首自己唱、一首请他客串（署名写成多值）。
    private static func artistAlbumSongs() -> [Song] {
        func song(_ id: String, _ title: String, album: String, owner: String, artists: [String], track: Int, year: Int) -> Song {
            Song(id: "artist-albums-\(id)-\(track)", title: title, albumTitle: album,
                 artistName: artists.joined(separator: " / "), sourceArtistNames: artists, albumArtistName: owner,
                 trackNumber: track, duration: 180, fileFormat: .flac,
                 filePath: "/artist-albums/\(owner)/\(album)/\(track).flac", sourceID: "location-fixture", year: year,
                 dateAdded: Date(timeIntervalSinceReferenceDate: 800_000_000))
        }
        var songs: [Song] = []
        for index in 1...6 {
            for track in 1...2 {
                songs.append(song("own-\(index)", "Harbor Song \(index)-\(track)", album: "Solo Record \(index)",
                                  owner: featuredArtistName, artists: [featuredArtistName], track: track, year: 2010 + index))
            }
        }
        for index in 1...4 {
            let host = "Fixture Host \(index)"
            songs.append(song("guest-\(index)", "Lantern Song \(index)", album: "Host Record \(index)",
                              owner: host, artists: [host], track: 1, year: 2000 + index))
            songs.append(song("guest-\(index)", "Lantern Duet \(index)", album: "Host Record \(index)",
                              owner: host, artists: [host, featuredArtistName], track: 2, year: 2000 + index))
        }
        return songs
    }

    func prepare() async {
        if Self.showsArtistAlbums {
            library.addSongs(Self.artistAlbumSongs(), affectedSourceIDs: ["location-fixture"])
            await library.waitForPendingIndex()
            return
        }
        let folders = ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_FOLDERS"] == "1"
        if folders, sources.source(id: "location-fixture") == nil {
            sources.add(MusicSource(
                id: "location-fixture", name: "Location Source", type: .local,
                extraConfig: MusicSource.encodeScannedDirectories(["/location-fixture"], into: nil, type: .local)
            ))
        }
        let usesReferenceArtwork = ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_REFERENCE_ARTWORK"] == "1"
        var coverReferences: [String] = []
        if usesReferenceArtwork {
            let covers = FileManager.default.temporaryDirectory.appendingPathComponent("song-list-reference-covers")
            for index in 0..<10 {
                let id = "song-list-reference-\(index)"
                if let data = try? Data(contentsOf: covers.appendingPathComponent("\(index).jpg")),
                   await MetadataAssetStore.shared.cacheCover(data, forSongID: id) {
                    coverReferences.append(MetadataAssetStore.shared.expectedCoverFileName(for: id))
                }
            }
        }
        let titles = ["Crazy Dave (Intro Theme)", "BB’s Theme", "Moss Grotto", "Liyue", "Time Go Fishing",
                      "A Time of Quiet Between the Storms", "Another Love", "Diet Pepsi", "High Fashion", "Kiss"]
        let artists = ["Laura Shigihara", "Ludvig Forssell", "Christopher Larkin", "陈致逸", "Daniel Pemberton",
                       "Hans Zimmer", "Tom Odell", "Addison Rae", "Addison Rae", "天门"]
        var songs = (0..<(Self.showsContentTags ? 3 : 4_000)).map { index in
            Song(id: "location-\(index)", title: String(format: "Track %04d", index),
                 albumTitle: "Location Album", artistName: "Location Artist", trackNumber: index + 1, duration: 180,
                 fileFormat: .flac,
                 filePath: folders
                    ? "/location-fixture/\(index < 20 ? "Other" : "Artist/Album")/\(index).flac"
                    : "/location-fixture/\(index).flac",
                 sourceID: "location-fixture",
                 contentMetadata: Self.showsContentTags ? SongContentMetadata(
                    iTunesAdvisory: index.isMultiple(of: 2) ? 4 : 2,
                    copyright: index < 2 ? "℗ 2026 Example Records" : "© 2026 Guest Artist",
                    isFileInspectionComplete: true
                 ) : nil)
        }
        if usesReferenceArtwork, !coverReferences.isEmpty {
            for index in songs.indices {
                songs[index].coverArtFileName = coverReferences[index % coverReferences.count]
                if index >= 3_990 {
                    songs[index].title = titles[index % titles.count]
                    songs[index].artistName = artists[index % artists.count]
                }
            }
        }
        if ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_COVER_WALL"] == "1",
           let data = UIImage(systemName: "music.note")?.pngData() {
            var references: [String] = []
            for index in 0..<8 {
                let id = "song-location-wall-\(index)"
                if await MetadataAssetStore.shared.cacheCover(data, forSongID: id) {
                    references.append(MetadataAssetStore.shared.expectedCoverFileName(for: id))
                }
            }
            if !references.isEmpty {
                for index in songs.indices {
                    songs[index].coverArtFileName = references[index % references.count]
                    songs[index].albumTitle = "Location Album \(index)"
                    songs[index].albumID = "location-album-\(index)"
                }
            }
        }
        if LibrarySectionSwipeEvidenceHost.isRequested {
            let genres = ["Rock", "Pop", "Jazz", "Classical", "Electronic", "Folk",
                          "Hip-Hop", "Blues", "Metal", "Soul", "Ambient", "Country"]
            for index in songs.indices {
                songs[index].genre = genres[index % genres.count]
            }
        }
        if testsOfflineFailure {
            // 让点歌名后的播放停留在选中曲目，避免缺失的占位文件触发自动跳歌。
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("offline-hint-fixture.wav")
            let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000)!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
            do {
                let audio = try AVAudioFile(forWriting: url, settings: format.settings)
                try audio.write(from: buffer)
            } catch {
                preconditionFailure("Could not create offline hint playback fixture: \(error)")
            }
            songs[0].filePath = url.path
            songs[0].fileFormat = .wav
            songs[0].serverPlayCount = 1
        }
        library.addSongs(songs, affectedSourceIDs: ["location-fixture"])
        await library.waitForPendingIndex()
        playlist = library.playlists.first(where: { $0.name == "Location Playlist" })
            ?? library.createPlaylist(name: "Location Playlist")
        if let playlist { library.add(songIDs: songs.map(\.id), toPlaylist: playlist.id) }
        if ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_PAGE"] == "liked" {
            library.likeSongs(songs.reversed().map(\.id))
        }
        library.saveSmartPlaylist(SmartPlaylist(id: "location-smart", name: "Location Smart",
                                               sortField: .title, sortDirection: .ascending))
        player.currentSong = library.song(id: targetID)
        if testsOfflineFailure, let song = library.song(id: "location-0") {
            await offlineFailureSourceManager.ensureOfflineAudioSnapshot(for: song)
            offlineFailureSourceManager.offlineAudioSnapshotEntry(for: song).update(
                .init(state: .failed, errorMessage: String(localized: "error_connection_timeout"))
            )
        }
        if folders {
            let descriptors = sources.allSources.map(LibraryFolderSourceDescriptor.init(source:))
            folderModel.publish(
                index: LibraryFolderIndexBuilder.build(sources: descriptors, songs: songs),
                songs: Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                covers: [:],
                request: HomeDiscoveryModel.Request(collection: library.visibleSongCollectionRevision,
                    playlists: library.playlistCollectionRevision, hierarchy: 0, names: 0, sources: descriptors),
                metadataToken: library.songReplacementToken, directoryNames: [:]
            )
        }
    }
}

/// 极简导航「音乐」各分类之间横滑翻页的取证页，`PRIMUSE_VISUAL_EVIDENCE=sectionSwipe`：
/// 真实的资料库（收藏、歌曲、流派这些页和换页逻辑），曲库是 4000 首带流派的假歌。当前停在哪个分类
/// 写在右上角 `sectionSwipe.active` 里，界面测试从卡片、歌曲行上起手横滑，看分类换没换。
struct LibrarySectionSwipeEvidenceHost: View {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["PRIMUSE_VISUAL_EVIDENCE"] == "sectionSwipe"
    }

    // 启动参数的优先级高于写回的偏好。分组用独立的可写存储，避免排序影响正常曲库。
    private static let defaults: UserDefaults = {
        guard let groups = UserDefaults.standard.string(forKey: "primuse.fixture.playlistGroups") else { return .standard }
        let defaults = UserDefaults(suiteName: "primuse.playlist-groups.fixture")!
        defaults.set(groups, forKey: PlaylistGrouping.storageKey)
        if let displayMode = UserDefaults.standard.string(forKey: "primuse.fixture.playlistDisplayMode") {
            defaults.set(displayMode, forKey: PlaylistListDisplayMode.storageKey)
        } else {
            defaults.removeObject(forKey: PlaylistListDisplayMode.storageKey)
        }
        return defaults
    }()

    @State private var fixture = SongLocationEvidenceFixture()
    @State private var isReady = false
    @State private var active = ""

    var body: some View {
        Group {
            if isReady {
                LibraryView(onActiveSectionChange: { active = $0?.rawValue ?? "" })
                    .defaultAppStorage(Self.defaults)
                    .environment(\.appNavigationMode, .minimal)
                    .overlay(alignment: .topTrailing) {
                        Text(verbatim: active.isEmpty ? "-" : active)
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 6)
                            .background(.yellow.opacity(0.6))
                            .accessibilityIdentifier("sectionSwipe.active")
                    }
            } else {
                ProgressView()
            }
        }
        .environment(fixture.library)
        .environment(fixture.player)
        .environment(fixture.sources)
        .environment(fixture.folderModel)
        .task {
            guard !isReady else { return }
            await fixture.prepare()
            let extraCount = UserDefaults.standard.integer(forKey: "primuse.fixture.extraPlaylists")
            if extraCount > 0 {
                var references: [String] = []
                for index in 1...extraCount {
                    let name = "Grid Shelf \(index)"
                    let item = fixture.library.playlists.first(where: { $0.name == name })
                        ?? fixture.library.createPlaylist(name: name)
                    references.append(PlaylistGrouping.reference(id: item.id))
                }
                if let groupID = UserDefaults.standard.string(forKey: "primuse.fixture.extraPlaylistsGroupID") {
                    var grouping = PlaylistGrouping.decode(Self.defaults.string(forKey: PlaylistGrouping.storageKey) ?? "")
                    grouping.move(references, to: groupID)
                    Self.defaults.set(grouping.encoded(), forKey: PlaylistGrouping.storageKey)
                }
            }
            isReady = true
        }
    }
}

struct SongLocationEvidenceHost: View {
    @AppStorage(AppThemePreferences.iOSAppearanceKey) private var appearanceRawValue = "system"
    @State private var fixture = SongLocationEvidenceFixture()
    @State private var isReady = false
    @State private var page = ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_PAGE"] ?? "songs"
    @State private var request: SongLibraryLocationRequest?
    @State private var playerPresented = false

    var body: some View {
        Group {
            if isReady {
                NavigationStack {
                    pageContent
                        .safeAreaInset(edge: .bottom) {
                            MiniPlayerView(onTap: { playerPresented = true })
                                .background(.regularMaterial)
                                .accessibilityIdentifier("locationFixture.miniPlayer")
                        }
                }
                .sheet(isPresented: $playerPresented) { NowPlayingView() }
                .environment(fixture.library)
                .environment(fixture.player)
                .environment(fixture.sources)
                .environment(fixture.folderModel)
                .environment(\.manualCatalogCheckAvailable,
                              ProcessInfo.processInfo.environment["PRIMUSE_LOCATION_CHECKABLE_SOURCE"] == "1" ? true : nil)
                .onOpenLibraryDestination { link in
                    guard case .song(let songID) = link else { return }
                    playerPresented = false
                    page = "songs"
                    request = SongLibraryLocationRequest(songID: songID)
                }
            } else {
                ProgressView()
            }
        }
        .preferredColorScheme(IOSAppearancePreference(rawValue: appearanceRawValue)?.colorScheme)
        .task {
            guard !isReady else { return }
            await fixture.prepare()
            isReady = true
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case "progressGestures":
            ProgressScrubGestureEvidence()
        case "folders":
            HomeFolderBrowser()
        case "otherFolder":
            HomeFolderBrowser(nodeID: fixture.folderModel.index?.nodeID(containingSongID: "location-0"))
        case "liked":
            if let playlist = fixture.library.playlists.first(where: { $0.id == MusicLibrary.likedSongsPlaylistID }) {
                PlaylistDetailView(playlist: playlist)
            }
        case "playlist":
            if let playlist = fixture.playlist { PlaylistDetailView(playlist: playlist) }
        case "smart":
            SmartPlaylistDetailView(smartPlaylistID: "location-smart")
        case "album":
            if let album = fixture.library.catalogAlbums().first { AlbumDetailView(album: album) }
        case "artist":
            if let artist = fixture.library.catalogArtists().first { ArtistDetailView(artist: artist) }
        case "artistAlbums":
            ArtistAlbumsNavigationEvidence()
        case "artistOfflineFailure":
            if let artist = fixture.library.catalogArtists().first {
                ArtistDetailView(artist: artist).environment(fixture.offlineFailureSourceManager)
            }
        default:
            SongListView(locationRequest: $request)
        }
    }
}

/// 从一行艺人推进真实的艺人页，再推进真实的专辑页；返回时回到这一行。
private struct ArtistAlbumsNavigationEvidence: View {
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        List(library.catalogArtists().filter { $0.name == SongLocationEvidenceFixture.featuredArtistName }) { artist in
            NavigationLink(artist.name, value: artist)
                .accessibilityIdentifier("locationFixture.artist")
        }
        .navigationDestination(for: Artist.self) { ArtistDetailView(artist: $0) }
        .navigationDestination(for: Album.self) { AlbumDetailView(album: $0) }
    }
}

private struct ProgressScrubGestureEvidence: View {
    @State private var value: TimeInterval = 120
    @State private var seekCount = 0
    @State private var preview: TimeInterval?
    @State private var offset = CGSize.zero

    var body: some View {
        VStack(spacing: 24) {
            ProgressSlider(value: value, total: 200, interactionID: "progress-fixture",
                onPreview: { preview = $0 },
                onSeek: { value = $0; seekCount += 1 })
                .frame(width: 280)
                .accessibilityIdentifier("progressFixture.slider")
                .offset(offset)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12, coordinateSpace: .global)
                        .onChanged { gesture in
                            offset = CGSize(width: -gesture.translation.width / 2,
                                            height: gesture.translation.height / 2)
                        }
                        .onEnded { _ in offset = .zero }
                )
            Text("\(seekCount):\(Int(value.rounded())):\(preview == nil ? "idle" : "preview")")
                .accessibilityIdentifier("progressFixture.result")
        }
    }
}

/// `PRIMUSE_EVIDENCE_VIEWPORT=duoInner` 在折叠态 iPhone Duo 模拟器的横握窗口上提供展开态内屏尺寸等级，
/// 保持同一棵视图身份与 1:1 真实窗口坐标，验证分栏、收起右栏精简歌词与竖握转屏往返。
struct DebugEvidenceViewportModifier: ViewModifier {
    private let enabled = ProcessInfo.processInfo.environment["PRIMUSE_EVIDENCE_VIEWPORT"] == "duoInner"

    func body(content: Content) -> some View {
        if enabled {
            GeometryReader { geometry in
                let isLandscape = geometry.size.width > geometry.size.height
                ZStack(alignment: .bottomLeading) {
                    content
                        .environment(\.horizontalSizeClass, isLandscape ? .regular : .compact)
                        .environment(\.verticalSizeClass, .regular)
                    Button {
                        InterfaceOrientationLock.debugRequest(landscape: !isLandscape)
                    } label: {
                        Color.black.opacity(0.02).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("debug.viewport.rotate")
                }
            }
            .ignoresSafeArea()
        } else {
            content
        }
    }
}
#endif
