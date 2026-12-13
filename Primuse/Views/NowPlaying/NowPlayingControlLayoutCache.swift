import Foundation
import PrimuseKit

// 播放页读按钮配置的缓存,从 NowPlayingView.swift 挪出来单放。

/// 同一份存储串只解一次:播放页每次重画都要读好几遍配置。
@MainActor
enum NowPlayingControlLayoutCache {
    private static var storage = ""
    private static var layout = NowPlayingControlLayout.default
    /// 同一份去掉横竖屏切换的(不能手动转的画布上用),跟着一起解。
    private static var layoutWithoutOrientation = NowPlayingControlLayout.default

    static func layout(for storage: String, hidesOrientation: Bool = false) -> NowPlayingControlLayout {
        if storage != Self.storage {
            Self.storage = storage
            layout = NowPlayingControlLayout.decode(storage)
            layoutWithoutOrientation = layout.removing(.orientation)
        }
        return hidesOrientation ? layoutWithoutOrientation : layout
    }

    private static var lyricsLayoutKey: (cover: String, lyrics: String)?
    private static var lyricsLayout = NowPlayingControlLayout.default
    private static var lyricsLayoutWithoutOrientation = NowPlayingControlLayout.default

    /// 只有单独配置了不同的歌词页按钮时才调用 `isLyricsVisible()`，避免无差异配置在切歌词时建立观察。
    static func layout(
        for storage: String,
        lyricsPageStorage: String,
        hidesOrientation: Bool,
        isLyricsVisible: () -> Bool
    ) -> NowPlayingControlLayout {
        let cover = layout(for: storage)
        let shownCover = hidesOrientation ? layoutWithoutOrientation : cover
        guard !lyricsPageStorage.isEmpty else { return shownCover }
        if lyricsLayoutKey?.cover != storage || lyricsLayoutKey?.lyrics != lyricsPageStorage {
            lyricsLayoutKey = (storage, lyricsPageStorage)
            lyricsLayout = lyricsPageControls(for: lyricsPageStorage).resolvedLayout(cover: cover)
            lyricsLayoutWithoutOrientation = lyricsLayout.removing(.orientation)
        }
        guard lyricsLayout != cover else { return shownCover }
        guard isLyricsVisible() else { return shownCover }
        return hidesOrientation ? lyricsLayoutWithoutOrientation : lyricsLayout
    }

    private static var lyricsPage: (storage: String, controls: NowPlayingLyricsPageControls)?

    static func lyricsPageControls(for storage: String) -> NowPlayingLyricsPageControls {
        if let lyricsPage, lyricsPage.storage == storage { return lyricsPage.controls }
        let controls = NowPlayingLyricsPageControls.decode(storage)
        lyricsPage = (storage, controls)
        return controls
    }

    private static var immersiveLyrics: (storage: String, controls: NowPlayingImmersiveLyricsControls)?

    static func immersiveLyricsControls(for storage: String) -> NowPlayingImmersiveLyricsControls {
        if let immersiveLyrics, immersiveLyrics.storage == storage { return immersiveLyrics.controls }
        let controls = NowPlayingImmersiveLyricsControls.decode(storage)
        immersiveLyrics = (storage, controls)
        return controls
    }

    private static var effectPlayer: (storage: String, controls: NowPlayingEffectPlayerControls)?

    static func effectPlayerControls(for storage: String) -> NowPlayingEffectPlayerControls {
        if let effectPlayer, effectPlayer.storage == storage { return effectPlayer.controls }
        let controls = NowPlayingEffectPlayerControls.decode(storage)
        effectPlayer = (storage, controls)
        return controls
    }

    private static var radio: (storage: String, layout: NowPlayingRadioControlLayout)?

    static func radioLayout(for storage: String) -> NowPlayingRadioControlLayout {
        if let radio, radio.storage == storage { return radio.layout }
        let layout = NowPlayingRadioControlLayout.decode(storage)
        radio = (storage, layout)
        return layout
    }

    private static var spokenWord: [SpokenWordPlayerKind: (storage: String, layout: SpokenWordControlLayout)] = [:]

    static func spokenWordLayout(for storage: String, kind: SpokenWordPlayerKind) -> SpokenWordControlLayout {
        if let cached = spokenWord[kind], cached.storage == storage { return cached.layout }
        let layout = SpokenWordControlLayout.decode(storage, kind: kind)
        spokenWord[kind] = (storage, layout)
        return layout
    }

    private static var toolColumnTitle: (storage: String, controls: NowPlayingToolColumnTitleControls)?

    static func toolColumnTitleControls(for storage: String) -> NowPlayingToolColumnTitleControls {
        if let toolColumnTitle, toolColumnTitle.storage == storage { return toolColumnTitle.controls }
        let controls = NowPlayingToolColumnTitleControls.decode(storage)
        toolColumnTitle = (storage, controls)
        return controls
    }
}
