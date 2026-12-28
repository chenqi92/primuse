import Foundation

#if os(iOS)
public enum PlaybackPreferenceControl: String, Sendable {
    case appVolume
    case mixWithOthers
}
#endif

public enum PrimuseRadioIntentOutcome: Sendable, Equatable {
    case playing(name: String)
    /// Accepted, but the stream was still being resolved when Siri's time ran
    /// out. Playback carries on and reports its own errors in the app.
    case connecting(name: String)
    /// Waiting on a confirmation only the app can show (a cleartext stream or
    /// certificate that was never approved). Siri should send the listener to
    /// the app rather than wait for an answer that cannot come.
    case needsApp(name: String)
    case notFound
    case sourceDisabled
    case unavailable
}

/// Siri and App Intents give the app roughly ten seconds to answer. Work that
/// may outlast that — opening a radio stream behind a playlist wrapper, a
/// server login, a prompt that needs the app on screen — runs to completion
/// on its own, but the answer is given at the deadline with `onTimeout`.
@MainActor
public enum IntentResponseDeadline {
    public static func race<T: Sendable>(
        within budget: Duration,
        _ operation: @escaping @MainActor () async -> T,
        onTimeout: @escaping @MainActor () -> T
    ) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            let gate = FirstAnswerGate(continuation)
            let timer = Task { @MainActor in
                try? await Task.sleep(for: budget)
                guard !Task.isCancelled else { return }
                gate.answer(onTimeout())
            }
            Task { @MainActor in
                let value = await operation()
                timer.cancel()
                gate.answer(value)
            }
        }
    }
}

/// Resumes a continuation with whichever answer arrives first.
@MainActor
private final class FirstAnswerGate<T: Sendable> {
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func answer(_ value: T) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// 按名字点歌的结果。区分这几种情况是有意的:原先它们全都回同一句
/// "No matching song in your library.",用户空着歌名跑一次快捷指令、或者在
/// 资料库还没装载完时被 Siri 唤起,都会被告知"库里没有这首歌",无从下手。
public enum PrimuseSongIntentOutcome: Sendable, Equatable {
    /// 已开播,描述用于 Siri 回话。
    case playing(description: String)
    /// 没给歌名(参数留空或只有空白)。
    case missingTitle
    /// 资料库还在装载 —— 不能断言库里没有。
    case libraryNotReady
    /// 资料库是空的。
    case libraryEmpty
    /// 库里确实没有匹配的歌。
    case notFound
    /// 没有注入实现:app 还没完成接线,或 intent 落在了拿不到播放器的进程里。
    case unavailable
}

/// Intent <-> 主 app 服务的解耦层。
///
/// 为什么需要这层:
/// - App Intents (Siri / Shortcuts / Lock Screen / Control Center) 在调用方
///   (Widget Extension / Shortcuts.app) 进程里需要拿到 intent 类型,所以 intent
///   声明要放在两个 target 都能 link 的位置。
/// - 实际播放器 (`AudioPlayerService`) / 库 (`MusicLibrary`) 都在主 app target,
///   widget extension 拿不到。
/// - 解法: intent 文件放在 PrimuseKit (主 app + widget 都依赖), `perform()` 里
///   只调本桥的闭包; 主 app 启动时把真正的实现注入进来。
/// - 用户在 widget / Control Center 触发 intent 时,凡是 conform 了
///   `AudioPlaybackIntent` 的,系统会把 `perform()` 路由到主 app 进程跑
///   (必要时唤醒 app),那时闭包已经被注入,行为正确。
@MainActor
public final class PrimuseIntentBridge {
    public static let shared = PrimuseIntentBridge()

    public var togglePlayPause: @MainActor () -> Void = {}
    /// A song or station is loaded (playing or paused), so "play" can resume
    /// it. Woken in the background before the phone UI ever appeared, the last
    /// queue is not restored yet: this restores it first. Returns at once when
    /// something is already loaded.
    public var restorePlaybackSession: @MainActor () async -> Bool = { false }
    /// 有歌或电台装在播放器里(在放或暂停都算)。为 false 时说明这次唤起之前 App
    /// 没在运行, 小组件上显示的播放状态是上次留下的。
    public var hasLoadedPlayback: @MainActor () -> Bool = { false }
    /// 装着歌但既没在放也没在加载时开始放; 已经在放或正在加载就不动。
    public var playIfStopped: @MainActor () -> Void = {}
    /// Control Widget 的 toggle 走这个: 系统把"用户想要的下一帧状态"直接
    /// 给我们 (true = 想播放, false = 想暂停), 我们对齐到实际播放器即可。
    public var setPlaying: @MainActor (Bool) -> Void = { _ in }
    #if os(iOS)
    public var adjustApplicationVolume: @MainActor (_ increase: Bool) -> Void = { _ in }
    public var setPlaybackPreference: @MainActor (PlaybackPreferenceControl, Bool) -> Void = { _, _ in }
    #endif
    /// `source` 是发起的 intent 名字, 播放器日志里据此分清是小组件、控制中心、
    /// 快捷指令还是 Siri 切的歌(#100 查「下一首又被跳回去」)。
    public var next: @MainActor (_ source: String) async -> Void = { _ in }
    public var previous: @MainActor (_ source: String) async -> Void = { _ in }
    /// Spoken word's replacements for previous / next: back and forward by
    /// the listener's skip intervals.
    public var skipBackward: @MainActor () -> Void = {}
    public var skipForward: @MainActor () -> Void = {}
    /// Continues a book (`SpokenWordBook.id`) from where it was left off.
    /// False when the book is no longer in the library.
    public var resumeSpokenWordBook: @MainActor (_ bookID: String) async -> Bool = { _ in false }
    /// Resumes the retained song or live station. Returns false when no
    /// resumable playback session exists.
    public var resumePlayback: @MainActor () async -> Bool = { false }
    /// 按歌名(可选艺术家)点歌。结果区分"没给歌名""库还没装载""确实没有",
    /// 未注入时是 `.unavailable` —— 不能把这些都说成"库里没有这首歌"。
    public var playSong: @MainActor (_ title: String, _ artist: String?) async -> PrimuseSongIntentOutcome = { _, _ in .unavailable }
    public var playAlbum: @MainActor (_ title: String, _ artist: String?) async -> String? = { _, _ in nil }
    /// Plays what a widget's recently played album stands for, by its
    /// `RecentAlbumEntry.id`: the album in track order, a book from where it
    /// was left, a podcast episode. False when it no longer resolves.
    public var playRecentAlbum: @MainActor (_ albumKey: String) async -> Bool = { _ in false }
    /// `shuffled`: 打乱后从抽到的第一首放起, 并打开播放器的随机。
    public var playArtist: @MainActor (_ name: String, _ shuffled: Bool) async -> String? = { _, _ in nil }
    public var playGenre: @MainActor (_ name: String) async -> String? = { _ in nil }
    /// 返回播单名(用于回话),没找到 / 空播单返回 nil。`shuffled` 同 `playArtist`, 普通歌单和智能歌单都一样。
    public var playPlaylist: @MainActor (_ name: String, _ shuffled: Bool) async -> String? = { _, _ in nil }
    public var playRadio: @MainActor (_ name: String) async -> String? = { _ in nil }
    /// App Entity 已解析出稳定电台 ID 后走这里；结果区分来源停用与流不可用，
    /// 避免 App Shortcut 在冷启动或来源状态变化后仍返回虚假的成功。
    public var playRadioStation: @MainActor (_ id: String) async -> PrimuseRadioIntentOutcome = {
        _ in .notFound
    }
    /// A widget tap on the station that is playing stops it, as on the app's
    /// radio page. Decided against the player, not the widget's snapshot, so
    /// a stale snapshot cannot turn the tap into nothing: true only when that
    /// station was playing and is now stopped.
    public var stopRadioStationIfPlaying: @MainActor (_ id: String) -> Bool = { _ in false }
    public var playPodcastEpisode: @MainActor (_ id: String) async -> Bool = { _ in false }
    /// A widget tap on the episode the player already holds works as its
    /// play/pause key: pauses it while it plays, resumes it in place when
    /// paused. False when the player holds another item, so the tap starts it.
    public var togglePlaybackIfCurrentItem: @MainActor (_ id: String) -> Bool = { _ in false }
    /// The same for a book, by `SpokenWordBook.id`.
    public var togglePlaybackIfCurrentBook: @MainActor (_ bookID: String) -> Bool = { _ in false }
    public var playSongRadio: @MainActor () async -> String? = { nil }
    public var shuffleLibrary: @MainActor () async -> Void = {}
    public var setRepeatMode: @MainActor (RepeatMode) -> Void = { _ in }
    /// Applies a clamped playback speed — the book's own while a book plays —
    /// and returns the effective value; nil when the output path cannot
    /// change speed (high-fidelity passthrough).
    public var setPlaybackSpeed: @MainActor (Double) -> Double? = { _ in nil }
    /// Scrapes the current song after the App Intent has obtained explicit
    /// confirmation. Returns a user-facing result, or nil when no song exists.
    public var scrapeCurrentSong: @MainActor () async -> String? = { nil }
    /// 把当前曲目切换到目标喜欢状态。`desired` 是用户想要的结果 (跟
    /// `setPlaying` 同一套语义) —— 锁屏 `Toggle` 会乐观地先把心填上再跑
    /// intent, 所以这里必须对齐到目标状态而不是无条件取反, 否则连点两次
    /// 会跟 UI 反相。当前没有曲目时什么都不做。
    public var setLiked: @MainActor (Bool) async -> Void = { _ in }

    private init() {}
}
