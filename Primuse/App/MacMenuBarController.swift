#if os(macOS)
import AppKit
import ImageIO
import SwiftUI
import PrimuseKit

/// 识别 SwiftUI 主窗口的单一事实源：排除迷你播放器、桌面歌词、设置、刮削、
/// 更新检查、诊断等同样 `canBecomeMain` 的副窗口以及所有 `NSPanel`。
/// 少认一个的后果: 主窗口关掉以后把那扇副窗口当成它, 「打开主窗口」和快捷键都落空。
@MainActor
enum MainWindowIdentity {
    static let nonMainAutosaveNames: Set<String> = [
        MiniPlayerWindowController.frameAutosaveName,
        DesktopLyricsWindowController.frameAutosaveName,
        SettingsWindowController.frameAutosaveName,
        ScrapeWindowController.frameAutosaveName,
        "PrimuseUpdateCheck",
        MacDiagnosticsWindowController.frameAutosaveName,
    ]

    static func isMainAppWindow(_ window: NSWindow) -> Bool {
        guard window.canBecomeMain,
              !(window is NSPanel),
              !window.styleMask.contains(.utilityWindow) else {
            return false
        }
        // Settings 场景(已弃用的 SwiftUI Settings scene)identifier
        // 形如 "com_apple_SwiftUI_Settings_window"。
        if let id = window.identifier?.rawValue, id.contains("Settings") {
            return false
        }
        return !nonMainAutosaveNames.contains(window.frameAutosaveName)
    }
}

/// Owns the menu bar status item and its popover. Survives for the lifetime
/// of the app — the popover view is rebuilt on demand so SwiftUI sees fresh
/// observable state every time the user opens it.
@MainActor
final class MacMenuBarController: NSObject, NSPopoverDelegate {
    private let defaults: UserDefaults
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?

    override convenience init() {
        self.init(popover: nil)
    }

    init(popover: NSPopover?, defaults: UserDefaults = .standard) {
        self.popover = popover
        self.defaults = defaults
        self.lyricsEnabled = defaults.bool(forKey: MacMenuBarController.lyricsEnabledKey)
        self.lastKnownShowTitle = defaults.object(forKey: "menuBarShowTitle") as? Bool ?? true
        self.lastKnownIslandVisible = defaults.bool(forKey: DesktopLyricsWindowController.islandVisibleKey)
        self.lastKnownCompactWithIsland = defaults.bool(forKey: MacMenuBarController.compactWithIslandKey)
        super.init()
    }

    func ownsKeyboardShortcutWindow(_ window: NSWindow) -> Bool {
        popover?.isShown == true && popover?.contentViewController?.view.window === window
    }

    func closePopover() {
        popover?.performClose(nil)
    }

    func activateMainWindowFromShortcut() {
        activateMainWindow()
        closePopover()
    }

    /// Toggle whether the status item shows the current song title next to
    /// the icon. Stored in UserDefaults so it survives launches; users who
    /// prefer a clean menu bar can turn it off.
    private var showTitle: Bool {
        defaults.object(forKey: "menuBarShowTitle") as? Bool ?? true
    }
    /// Max characters of song title shown in the status bar — Apple's
    /// system bar caps text width and squeezes other items if too long.
    private static let titleLimit = 28
    /// 菜单栏歌词比歌名长，给宽一点，但仍然不能把其他菜单栏图标挤走。
    private static let lyricLimit = 40
    nonisolated static let statusBarThumbnailMaxPixels = 36

    /// 设置里的「菜单栏歌词」开关。默认关：菜单栏宽度随歌词逐行变化，
    /// 不是每个人都想要。
    nonisolated static let lyricsEnabledKey = "menuBarLyricsEnabled"
    nonisolated static let compactWithIslandKey = "menuBarCompactWithLyricsIsland"
    private(set) var lyricsEnabled: Bool
    private var lastKnownShowTitle: Bool
    private var lastKnownIslandVisible: Bool
    private var lastKnownCompactWithIsland: Bool
    /// 只保留带时间戳的行：纯文本歌词没有可跟的播放位置。
    private var lyrics: [LyricLine] = []
    private var lyricsIdentity: CueTrackLyricsTimelinePolicy.PlaybackIdentity?
    private var lyricsSource: MacPlaybackLyricsSource?
    private var lyricsDisplayRevision: UInt = 0
    private let lyricsCacheObserver = LyricsCacheObserver()
    private var lyricsTask: Task<Void, Never>?
    private var activeLyricIndex: Int?
    private(set) var isTrackingLyricTime = false
    private var lyricTimeTrackingGeneration: UInt = 0
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []
    nonisolated(unsafe) private var artworkLoadTask: Task<Void, Never>?
    private struct ArtworkCacheKey: Equatable {
        let songID: String
        let coverFileName: String?
        let coverRevision: Int
    }
    private var cachedArtworkKey: ArtworkCacheKey?
    private var loadingArtworkKey: ArtworkCacheKey?
    private var cachedArtworkImage: NSImage?

    deinit {
        artworkLoadTask?.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = statusBarImage()
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel(PMAppDisplayName())
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        self.statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = NSSize(width: 320, height: 360)
        pop.delegate = self
        self.popover = pop

        observePlayerState()
        observeLyricsNotifications()
        refreshStatusItem()
    }

    func makeMenuBarPlayerView() -> MenuBarPlayerView {
        MenuBarPlayerView(
            onOpenMainWindow: { [weak self] in
                self?.activateMainWindow()
                self?.closePopover()
            },
            onClosePopover: { [weak self] in
                self?.closePopover()
            }
        )
    }

    private func makePopoverContentViewController() -> NSViewController {
        NSHostingController(
            rootView: makeMenuBarPlayerView()
                .applyPrimuseEnvironments()
        )
    }

    /// Re-arms whenever any of the tracked observable values changes.
    /// Each fire re-evaluates the status item text + icon, then re-registers
    /// the tracking closure so we keep listening.
    private func observePlayerState() {
        let player = AppServices.shared.playerService
        let library = AppServices.shared.musicLibrary
        let tracksLyrics = lyricsEnabled
        withObservationTracking {
            _ = player.currentSong?.id
            if tracksLyrics {
                _ = player.currentSong?.lyricsFileName
                _ = LyricsTrackSelectionStore.shared.displayRevision()
            }
            _ = player.currentSong?.title
            _ = player.currentSong?.artistName
            // 有声书、播客写的是章节名和书名:换章、改名、服务器的章节名到了时跟着换。
            _ = (player.currentChapterIndex, player.spokenWordNamesRevision)
            _ = player.currentSong?.sourceArtistNames
            _ = library.artistNameConfiguration
            _ = player.currentSong?.coverArtFileName
            _ = player.coverRevision
            // 电台时不跟歌词(`reloadLyricsIfNeeded`); 台名、电台正在放的标题这里不显示, 不用盯。
            _ = player.isLiveRadio
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshStatusItem()
                self?.observePlayerState()
            }
        }
    }

    func reloadFromDefaults() {
        let enabled = defaults.bool(forKey: Self.lyricsEnabledKey)
        let showsTitle = defaults.object(forKey: "menuBarShowTitle") as? Bool ?? true
        let islandVisible = defaults.bool(forKey: DesktopLyricsWindowController.islandVisibleKey)
        let compactWithIsland = defaults.bool(forKey: Self.compactWithIslandKey)
        let lyricsChanged = enabled != lyricsEnabled
        let displayChanged = lyricsChanged
            || showsTitle != lastKnownShowTitle
            || islandVisible != lastKnownIslandVisible
            || compactWithIsland != lastKnownCompactWithIsland
        guard displayChanged else { return }
        lastKnownShowTitle = showsTitle
        lastKnownIslandVisible = islandVisible
        lastKnownCompactWithIsland = compactWithIsland
        if lyricsChanged {
            lyricsEnabled = enabled
            resetLyrics()
            reloadLyricsIfNeeded(for: AppServices.shared.playerService.currentSong)
        }
        refreshStatusTitle()
    }

    private func observeLyricsNotifications() {
        let center = NotificationCenter.default
        let observedDefaults = defaults
        // 不挂主队列: 写 UserDefaults 的线程会同步等主队列上的回调跑完 (#200)。
        notificationTokens.append(center.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: observedDefaults,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reloadFromDefaults()
            }
        })
        // 用户在编辑器里改了歌词或手动刮削后，菜单栏跟着换成新歌词。
        notificationTokens.append(center.addObserver(
            forName: .primuseLyricsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let songID = note.object as? String
            MainActor.assumeIsolated {
                guard let self,
                      self.lyricsEnabled,
                      songID == AppServices.shared.playerService.currentSong?.id else { return }
                self.resetLyrics()
                self.reloadLyricsIfNeeded(for: AppServices.shared.playerService.currentSong)
                self.refreshStatusTitle()
            }
        })
        // 封面常常在换歌之后才落盘(列表、底栏的封面视图取回来再存)。这时歌、封面引用、封面版本都没变,
        // 上面的观察不会响: 正在放的这首(或整库广播)存下封面时重读一次。
        notificationTokens.append(center.addObserver(
            forName: .primuseArtworkDidCache,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let songID = note.object as? String
            let isForAllSongs = note.userInfo?["all"] as? Bool == true
            MainActor.assumeIsolated {
                guard let self,
                      let currentID = AppServices.shared.playerService.currentSong?.id,
                      isForAllSongs || songID == currentID else { return }
                self.artworkLoadTask?.cancel()
                self.artworkLoadTask = nil
                self.loadingArtworkKey = nil
                self.cachedArtworkKey = nil
                self.cachedArtworkImage = nil
                self.refreshStatusItem()
            }
        })
    }

    /// 没有封面时使用 template image, 交给系统按菜单栏状态自动着色。
    private func statusBarImage() -> NSImage {
        let image = (NSImage(named: "BrandGlyph")?.copy() as? NSImage) ?? NSImage()
        image.size = NSSize(width: 17, height: 17)
        image.isTemplate = true
        image.accessibilityDescription = PMAppDisplayName()
        return image
    }

    nonisolated static func downsampledThumbnailCGImage(
        from data: Data,
        maxPixelSize: Int = statusBarThumbnailMaxPixels
    ) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }

    nonisolated static func makeThumbnailImage(
        from cgImage: CGImage,
        pointSize: NSSize = NSSize(width: 18, height: 18)
    ) -> NSImage {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = pointSize
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    nonisolated static func downsampledThumbnailImage(
        from data: Data,
        maxPixelSize: Int = statusBarThumbnailMaxPixels,
        pointSize: NSSize = NSSize(width: 18, height: 18)
    ) -> NSImage? {
        guard let cgImage = downsampledThumbnailCGImage(from: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return makeThumbnailImage(from: cgImage, pointSize: pointSize)
    }

    nonisolated private static func loadDownsampledCoverCGImage(
        candidates: [String],
        store: MetadataAssetStore
    ) async -> CGImage? {
        for name in candidates {
            if Task.isCancelled { return nil }
            guard let data = store.readCoverData(named: name),
                  let cgImage = downsampledThumbnailCGImage(from: data) else { continue }
            return cgImage
        }
        return nil
    }

    private func scheduleStatusBarArtworkLoad(for song: Song?, coverRevision: Int) -> NSImage? {
        guard let song else {
            artworkLoadTask?.cancel()
            artworkLoadTask = nil
            loadingArtworkKey = nil
            cachedArtworkKey = nil
            cachedArtworkImage = nil
            return nil
        }
        let key = ArtworkCacheKey(songID: song.id, coverFileName: song.coverArtFileName, coverRevision: coverRevision)
        if cachedArtworkKey == key, let cachedArtworkImage {
            return cachedArtworkImage
        }
        if loadingArtworkKey == key, artworkLoadTask != nil {
            return cachedArtworkKey?.songID == song.id ? cachedArtworkImage : nil
        }
        artworkLoadTask?.cancel()
        loadingArtworkKey = key
        let store = MetadataAssetStore.shared
        let candidates = [
            store.expectedCoverFileName(for: song.id),
            song.coverArtFileName,
        ]
        .compactMap { $0 }
        .filter { !$0.isEmpty && !$0.contains("/") && !$0.contains("://") }

        guard !candidates.isEmpty else {
            loadingArtworkKey = nil
            cachedArtworkKey = nil
            cachedArtworkImage = nil
            return nil
        }
        let description = PMAppDisplayName()
        artworkLoadTask = Task { @MainActor [weak self] in
            let cgImage = await Self.loadDownsampledCoverCGImage(candidates: candidates, store: store)
            guard !Task.isCancelled, let self, self.loadingArtworkKey == key else { return }
            self.loadingArtworkKey = nil
            self.artworkLoadTask = nil
            let player = AppServices.shared.playerService
            guard player.currentSong?.id == key.songID,
                  player.coverRevision == key.coverRevision else { return }
            if let cgImage {
                let loaded = Self.makeThumbnailImage(from: cgImage)
                loaded.accessibilityDescription = description
                self.cachedArtworkKey = key
                self.cachedArtworkImage = loaded
                self.statusItem?.button?.image = loaded
            } else {
                // 没读到的不记: 记下来的话, 封面稍后才落盘的这首歌会一直是品牌图标。
                self.cachedArtworkKey = nil
                self.cachedArtworkImage = nil
                self.statusItem?.button?.image = self.statusBarImage()
            }
        }
        return cachedArtworkKey?.songID == song.id ? cachedArtworkImage : nil
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let player = AppServices.shared.playerService

        button.image = scheduleStatusBarArtworkLoad(for: player.currentSong, coverRevision: player.coverRevision) ?? statusBarImage()
        button.imagePosition = .imageLeading

        reloadLyricsIfNeeded(for: player.currentSong)
        refreshStatusTitle()
    }

    /// 歌词换行只走这里，不重读封面。
    private func refreshStatusTitle() {
        guard let button = statusItem?.button else { return }
        let player = AppServices.shared.playerService
        let library = AppServices.shared.musicLibrary
        let songToolTip = [
            player.currentSong.map { _ in player.nowPlayingItemText.title },
            player.spokenWordNames?.itemSubtitle ?? player.currentSong.flatMap { library.artistDisplayName(for: $0) },
        ].compactMap { $0 }.joined(separator: " — ")

        let islandVisible = defaults.bool(forKey: DesktopLyricsWindowController.islandVisibleKey)
        button.title = Self.statusTitle(
            songTitle: player.nowPlayingItemText.title,
            lyric: currentLyricText(),
            showsTitle: showTitle,
            islandVisible: islandVisible,
            defaults: defaults
        )
        let showsSongInfo = !button.title.isEmpty
            || (islandVisible && defaults.bool(forKey: Self.compactWithIslandKey))
        let appName = PMAppDisplayName()
        button.toolTip = showsSongInfo && !songToolTip.isEmpty ? songToolTip : appName
        button.setAccessibilityLabel(
            songToolTip.isEmpty ? appName : "\(appName) — \(songToolTip)"
        )
    }

    static func statusTitle(
        songTitle: String?,
        lyric: String?,
        showsTitle: Bool,
        islandVisible: Bool,
        defaults: UserDefaults = .standard
    ) -> String {
        if islandVisible && defaults.bool(forKey: compactWithIslandKey) { return "" }
        if let lyric { return " " + truncate(lyric, max: lyricLimit) }
        if showsTitle, let songTitle, !songTitle.isEmpty {
            return " " + truncate(songTitle, max: titleLimit)
        }
        return ""
    }

    // MARK: - Menu bar lyrics

    static func synchronizedMenuBarLyrics(from rawLines: [LyricLine], for song: Song?) -> [LyricLine] {
        let offsetApplied = SpokenWordTranscriptOffsetStore.shared.presenting(rawLines, for: song)
        return LyricsTrackSelectionStore.shared
            .presentingDisplayLines(offsetApplied, forSongID: song?.id)
            .filter(\.isSynchronized)
    }

    private func resetLyrics() {
        lyricsTask?.cancel()
        lyricsTask = nil
        lyricTimeTrackingGeneration &+= 1
        isTrackingLyricTime = false
        lyrics = []
        lyricsIdentity = nil
        lyricsSource = nil
        lyricsDisplayRevision = 0
        activeLyricIndex = nil
    }

    private func reloadLyricsIfNeeded(for song: Song?) {
        let player = AppServices.shared.playerService
        guard lyricsEnabled, let song, !player.isLiveRadio else {
            lyricsCacheObserver.select(songID: nil) { _, _ in }
            if lyricsIdentity != nil || lyricsTask != nil || isTrackingLyricTime { resetLyrics() }
            return
        }
        lyricsCacheObserver.select(songID: song.id) { [weak self] songID, lines in
            guard let self, self.lyricsEnabled,
                  let current = AppServices.shared.playerService.currentSong, current.id == songID else { return }
            self.lyricsTask?.cancel()
            self.lyricsTask = nil
            self.lyricsSource = MacPlaybackLyricsSource(song: current, lines: lines)
            self.lyrics = Self.synchronizedMenuBarLyrics(from: lines, for: current)
            self.updateLyricLine()
            self.observeLyricTime()
        }
        let currentDisplayRevision = LyricsTrackSelectionStore.shared.displayRevision()
        let identity = CueTrackLyricsTimelinePolicy.PlaybackIdentity(song)
        guard lyricsIdentity != identity
            || lyricsDisplayRevision != currentDisplayRevision else { return }
        let existing = lyricsSource
        resetLyrics()
        lyricsIdentity = identity
        lyricsDisplayRevision = currentDisplayRevision
        if let projected = existing?.presenting(for: song) {
            lyricsSource = existing
            lyrics = projected.filter(\.isSynchronized)
            updateLyricLine()
            observeLyricTime()
            return
        }
        let services = AppServices.shared
        lyricsTask = Task { @MainActor [weak self] in
            let loaded = await LyricsLoader.load(
                for: song,
                sourceManager: services.sourceManager,
                sourceType: services.sourcesStore.source(id: song.sourceID)?.type
            )
            guard !Task.isCancelled,
                  let self,
                  self.lyricsEnabled,
                  self.lyricsIdentity == identity,
                  services.playerService.currentSong.map(CueTrackLyricsTimelinePolicy.PlaybackIdentity.init) == identity else { return }
            self.lyricsTask = nil
            self.lyricsSource = MacPlaybackLyricsSource(song: song, lines: loaded)
            self.lyrics = Self.synchronizedMenuBarLyrics(from: loaded, for: song)
            self.updateLyricLine()
            self.observeLyricTime()
        }
    }

    /// 只在开着菜单栏歌词、并且真有同步歌词时才跟播放进度；
    /// 每次进度变化只算当前行，行没变就不碰菜单栏。
    private func observeLyricTime() {
        guard !isTrackingLyricTime, lyricsEnabled, !lyrics.isEmpty else { return }
        isTrackingLyricTime = true
        let generation = lyricTimeTrackingGeneration
        let player = AppServices.shared.playerService
        withObservationTracking {
            _ = player.currentTime
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.lyricTimeTrackingGeneration == generation,
                      self.lyricsEnabled else { return }
                self.isTrackingLyricTime = false
                self.updateLyricLine()
                self.observeLyricTime()
            }
        }
    }

    private func updateLyricLine() {
        let player = AppServices.shared.playerService
        guard lyricsEnabled,
              !lyrics.isEmpty,
              lyricsIdentity == player.currentSong.map(CueTrackLyricsTimelinePolicy.PlaybackIdentity.init) else { return }
        let index = LyricPlaybackPositionPolicy.activeLineIndex(
            in: lyrics,
            at: player.currentTime
        )
        guard index != activeLyricIndex else { return }
        activeLyricIndex = index
        refreshStatusTitle()
    }

    /// 当前该显示的歌词行；前奏、间奏的空行和没有歌词时返回 nil，回落到歌名。
    private func currentLyricText() -> String? {
        guard lyricsEnabled,
              let index = activeLyricIndex,
              lyrics.indices.contains(index),
              lyricsIdentity == AppServices.shared.playerService.currentSong.map(CueTrackLyricsTimelinePolicy.PlaybackIdentity.init) else { return nil }
        let text = lyrics[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func truncate(_ s: String, max: Int) -> String {
        guard s.count > max else { return s }
        let idx = s.index(s.startIndex, offsetBy: max - 1)
        return String(s[..<idx]) + "…"
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            if popover.contentViewController == nil {
                popover.contentViewController = makePopoverContentViewController()
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        popover?.contentViewController = nil
    }

    private func activateMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = existingMainWindow() {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        // 主窗口已被用户关掉(红灯), SwiftUI 把 WindowGroup 实例销毁了,
        // NSApp.windows 找不到任何可 makeKey 的内容窗口。走 SwiftUI 的
        // openWindow(id:) 让 WindowGroup 重新建一份;桥接的 action 在
        // MacContentView.task 里已经注册过。
        MainWindowOpener.openMainWindow()
    }

    /// 找到当前 SwiftUI 主窗口。排除规则统一由 `MainWindowIdentity` 维护。
    private func existingMainWindow() -> NSWindow? {
        NSApp.windows.first(where: MainWindowIdentity.isMainAppWindow)
    }
}

/// Helper to mirror the same environment objects PrimuseApp injects into
/// the main scene, so the popover view sees the same services.
extension View {
    func applyPrimuseEnvironments() -> some View {
        PMScrollViewStyle.shared.install()
        let services = AppServices.shared
        // No global tint here: same reasoning as PrimuseApp.injectServices
        // — macOS ships native control colors, the brand purple only
        // belongs on hand-styled brand surfaces.
        return self
            .environment(services.themeService)
            .environment(services.playerService)
            .environment(services.playerService.audioEngine)
            .environment(services.playerService.equalizerService)
            .environment(services.playerService.audioEffectsService)
            .environment(services.musicLibrary)
            .environment(services.sourcesStore)
            .environment(services.radioStationsStore)
            .environment(services.sourceManager)
            .environment(services.scraperSettingsStore)
            .environment(services.scraperService)
            .environment(services.playbackSettingsStore)
            .environment(services.scanService)
            .environment(services.cloudSync)
            .environment(services.metadataBackfill)
            // 下面这些是 MacSettingsView 各 tab 需要的, 菜单栏 popover 用不到也无害。
            .environment(services.updateChecker)
            .environment(services.coverTintProvider)
            .environment(services.appleMusic)
            .environment(services.appleMusicLibrary)
            .environment(services.dlnaRenderer)
            .environment(services.visualizer)
            .environment(services.duplicateCleanup)
            .environment(services.batchRemoval)
            .environment(services.musicIntelligence)
            // 桌面歌词、歌词岛、迷你播放器这些独立窗口的歌词字体也要自己注入。
            .modifier(LyricsTypefaceProvider())
            .modifier(PlayerLyricsArtworkTintProvider(theme: services.themeService))
    }
}
#endif
