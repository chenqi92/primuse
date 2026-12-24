#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

/// Owns the menu bar status item and its popover. Survives for the lifetime
/// of the app — the popover view is rebuilt on demand so SwiftUI sees fresh
/// observable state every time the user opens it.
@MainActor
final class MacMenuBarController: NSObject, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?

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
        UserDefaults.standard.object(forKey: "menuBarShowTitle") as? Bool ?? true
    }
    /// Max characters of song title shown in the status bar — Apple's
    /// system bar caps text width and squeezes other items if too long.
    private static let titleLimit = 28
    /// 菜单栏歌词比歌名长，给宽一点，但仍然不能把其他菜单栏图标挤走。
    private static let lyricLimit = 40

    /// 设置里的「菜单栏歌词」开关。默认关：菜单栏宽度随歌词逐行变化，
    /// 不是每个人都想要。
    nonisolated static let lyricsEnabledKey = "menuBarLyricsEnabled"
    nonisolated static let compactWithIslandKey = "menuBarCompactWithLyricsIsland"
    private var lyricsEnabled = UserDefaults.standard.bool(forKey: MacMenuBarController.lyricsEnabledKey)
    private var lastKnownShowTitle = UserDefaults.standard.object(forKey: "menuBarShowTitle") as? Bool ?? true
    private var lastKnownIslandVisible = UserDefaults.standard.bool(forKey: DesktopLyricsWindowController.islandVisibleKey)
    private var lastKnownCompactWithIsland = UserDefaults.standard.bool(forKey: MacMenuBarController.compactWithIslandKey)
    /// 只保留带时间戳的行：纯文本歌词没有可跟的播放位置。
    private var lyrics: [LyricLine] = []
    private var lyricsSongID: String?
    private var lyricsFileName: String?
    private let lyricsCacheObserver = LyricsCacheObserver()
    private var lyricsTask: Task<Void, Never>?
    private var activeLyricIndex: Int?
    private var isTrackingLyricTime = false
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []
    private struct ArtworkCacheKey: Equatable {
        let songID: String
        let coverFileName: String?
        let coverRevision: Int
    }
    private var cachedArtworkKey: ArtworkCacheKey?
    private var cachedArtworkImage: NSImage?

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = statusBarImage()
            button.imagePosition = .imageLeading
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

    private func makePopoverContentViewController() -> NSViewController {
        NSHostingController(
            rootView: MenuBarPlayerView(onOpenMainWindow: { [weak self] in
                self?.activateMainWindow()
                self?.popover?.performClose(nil)
            })
            .applyPrimuseEnvironments()
        )
    }

    /// Re-arms whenever any of the tracked observable values changes.
    /// Each fire re-evaluates the status item text + icon, then re-registers
    /// the tracking closure so we keep listening.
    private func observePlayerState() {
        let player = AppServices.shared.playerService
        let library = AppServices.shared.musicLibrary
        withObservationTracking {
            _ = player.currentSong?.id
            _ = player.currentSong?.lyricsFileName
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

    private func observeLyricsNotifications() {
        let center = NotificationCenter.default
        // 不挂主队列: 写 UserDefaults 的线程会同步等主队列上的回调跑完 (#200)。
        notificationTokens.append(center.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let defaults = UserDefaults.standard
            let enabled = defaults.bool(forKey: Self.lyricsEnabledKey)
            let showsTitle = defaults.object(forKey: "menuBarShowTitle") as? Bool ?? true
            let islandVisible = defaults.bool(forKey: DesktopLyricsWindowController.islandVisibleKey)
            let compactWithIsland = defaults.bool(forKey: Self.compactWithIslandKey)
            Task { @MainActor in
                guard let self else { return }
                let lyricsChanged = enabled != self.lyricsEnabled
                let displayChanged = lyricsChanged
                    || showsTitle != self.lastKnownShowTitle
                    || islandVisible != self.lastKnownIslandVisible
                    || compactWithIsland != self.lastKnownCompactWithIsland
                guard displayChanged else { return }
                self.lastKnownShowTitle = showsTitle
                self.lastKnownIslandVisible = islandVisible
                self.lastKnownCompactWithIsland = compactWithIsland
                if lyricsChanged {
                    self.lyricsEnabled = enabled
                    self.resetLyrics()
                    self.reloadLyricsIfNeeded(for: AppServices.shared.playerService.currentSong)
                }
                self.refreshStatusTitle()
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
        return image
    }

    private func statusBarArtworkImage(for song: Song?, coverRevision: Int) -> NSImage? {
        guard let song else {
            cachedArtworkKey = nil
            cachedArtworkImage = nil
            return nil
        }
        let key = ArtworkCacheKey(songID: song.id, coverFileName: song.coverArtFileName, coverRevision: coverRevision)
        if cachedArtworkKey == key, let cachedArtworkImage {
            return cachedArtworkImage
        }
        let store = MetadataAssetStore.shared
        let candidates = [
            store.expectedCoverFileName(for: song.id),
            song.coverArtFileName,
        ].compactMap { $0 }

        for name in candidates where !name.isEmpty && !name.contains("/") && !name.contains("://") {
            guard let data = store.readCoverData(named: name),
                  let image = NSImage(data: data) else { continue }
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = false
            cachedArtworkKey = key
            cachedArtworkImage = image
            return image
        }
        // 没读到的不记: 记下来的话, 封面稍后才落盘的这首歌会一直是品牌图标。
        cachedArtworkKey = nil
        cachedArtworkImage = nil
        return nil
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let player = AppServices.shared.playerService

        button.image = statusBarArtworkImage(for: player.currentSong, coverRevision: player.coverRevision) ?? statusBarImage()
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

        let defaults = UserDefaults.standard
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
        button.toolTip = showsSongInfo && !songToolTip.isEmpty ? songToolTip : "Primuse"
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

    private func resetLyrics() {
        lyricsTask?.cancel()
        lyricsTask = nil
        lyrics = []
        lyricsSongID = nil
        lyricsFileName = nil
        activeLyricIndex = nil
    }

    private func reloadLyricsIfNeeded(for song: Song?) {
        let player = AppServices.shared.playerService
        lyricsCacheObserver.select(songID: lyricsEnabled && !player.isLiveRadio ? song?.id : nil) { [weak self] _, lines in
            guard let self else { return }
            self.lyricsTask?.cancel()
            self.lyricsTask = nil
            // 和首次加载(loadForDisplay)同一份显示时间轴:CUE 分轨、按这首的偏移(#426)。
            self.lyrics = SpokenWordTranscriptOffsetStore.shared
                .presenting(lines, for: AppServices.shared.playerService.currentSong)
                .filter { $0.isSynchronized }
            self.updateLyricLine()
            self.observeLyricTime()
        }
        guard lyricsEnabled, let song, !player.isLiveRadio else {
            if lyricsSongID != nil || lyricsTask != nil { resetLyrics() }
            return
        }
        guard lyricsSongID != song.id || lyricsFileName != song.lyricsFileName else { return }
        resetLyrics()
        lyricsSongID = song.id
        lyricsFileName = song.lyricsFileName
        let services = AppServices.shared
        lyricsTask = Task { @MainActor [weak self] in
            let loaded = await LyricsLoader.loadForDisplay(
                for: song,
                sourceManager: services.sourceManager,
                sourceType: services.sourcesStore.source(id: song.sourceID)?.type
            )
            guard !Task.isCancelled,
                  let self,
                  self.lyricsSongID == song.id else { return }
            self.lyricsTask = nil
            self.lyrics = loaded.filter { $0.isSynchronized }
            self.updateLyricLine()
            self.observeLyricTime()
        }
    }

    /// 只在开着菜单栏歌词、并且真有同步歌词时才跟播放进度；
    /// 每次进度变化只算当前行，行没变就不碰菜单栏。
    private func observeLyricTime() {
        guard !isTrackingLyricTime, lyricsEnabled, !lyrics.isEmpty else { return }
        isTrackingLyricTime = true
        let player = AppServices.shared.playerService
        withObservationTracking {
            _ = player.currentTime
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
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
              lyricsSongID == player.currentSong?.id else { return }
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
              lyricsSongID == AppServices.shared.playerService.currentSong?.id else { return nil }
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

    /// 这些 autosaveName 对应的窗口都是 canBecomeMain 的普通 titled
    /// NSWindow(设置 / 刮削)或附属面板(mini player / 桌面歌词),
    /// 不是 SwiftUI 主窗口,必须在主窗口探测里排除掉,否则用户红灯关掉
    /// 主窗口、但设置/刮削窗还开着时,"Open Main Window" 会误命中它们而
    /// 不去重建主窗口。
    private static let nonMainAutosaveNames: Set<String> = [
        "PrimuseMiniPlayer",
        "PrimuseDesktopLyrics_v2",
        "PrimuseSettings",
        ScrapeWindowController.frameAutosaveName,
        "PrimuseUpdateCheck",
        "PrimuseDiagnostics",
    ]

    /// 找到当前 SwiftUI 主窗口。排除 mini player / 桌面歌词 / Settings /
    /// 刮削 / 各种 NSPanel 副窗口。这些副窗口也是 canBecomeMain 的 NSWindow,
    /// 必须用 autosaveName 联合过滤,不能只看 canBecomeMain。
    private func existingMainWindow() -> NSWindow? {
        NSApp.windows.first { window in
            guard window.canBecomeMain,
                  !(window is NSPanel),
                  !window.styleMask.contains(.utilityWindow) else { return false }
            // Settings 场景(已弃用的 SwiftUI Settings scene)identifier
            // 形如 "com_apple_SwiftUI_Settings_window"。
            if let id = window.identifier?.rawValue, id.contains("Settings") {
                return false
            }
            if Self.nonMainAutosaveNames.contains(window.frameAutosaveName) {
                return false
            }
            return true
        }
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
