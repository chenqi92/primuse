import PrimuseKit
import SwiftUI

/// App 里点「歌曲电台」的几处共用的一份：同一时刻只生成一台，同一首歌点两次不问两遍。
/// 等服务器可能要几十秒：等的时候看得见在等什么、随时能取消，正在放的歌照放。
@MainActor
@Observable
final class SongRadioStarter {
    /// 正在生成的那一台的起始歌曲；没有在生成时是 nil。
    private(set) var seedID: String?
    /// 播放页开着时由它自己画的那一句（`SongRadioPlayerNotice`）：正在生成、开始了、没找到。
    private(set) var pageNotice: PMToastItem?

    @ObservationIgnored private let toasts: PMToastPresenter
    @ObservationIgnored private let build: Build
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var attempt: UInt64 = 0
    @ObservationIgnored private var startedAt: TimeInterval = 0
    /// 正在等的那一句；底部提示条晚一点才露面，很快就好的不闪一下。
    @ObservationIgnored private var progress: PMToastItem?
    @ObservationIgnored private var toastIsDue = false
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var pageTask: Task<Void, Never>?
    /// 播放页上能画那一句的地方，和它此刻画不画得出（同一块地方正说着别的就画不出）。换进、换出全屏效果时
    /// 会有两处同时在一下。一处也没有就是播放页收着，改用底部的提示条。
    @ObservationIgnored private var pageSpots: [UUID: Bool] = [:]

    init(
        toasts: PMToastPresenter = .shared,
        build: @escaping Build = { await SongRadioBuilder.answer(from: $0, in: $1, whileOnlyServerIsLeft: $2) }
    ) {
        self.toasts = toasts
        self.build = build
    }
}

extension SongRadioStarter {
    typealias Build = @MainActor (Song, MusicLibrary, @escaping @MainActor () -> Void) async -> SongRadioAnswer

    static let shared = SongRadioStarter()

    private static let toastKey = "songRadio"
    private static let symbol = "dot.radiowaves.left.and.right"
    private static let toastDelay: Duration = .milliseconds(600)
    /// 紧跟着的第二下当成连点，不算取消。
    private static let doubleTapInterval: TimeInterval = 0.8

    var isBuilding: Bool { seedID != nil }

    func isBuilding(from song: Song?) -> Bool { seedID != nil && seedID == song?.id }

    /// 同一颗键：没在生成就开始，正在生成就不等了。
    func toggle(
        from seed: Song, in library: MusicLibrary, on player: AudioPlayerService, fromPlayerPage: Bool = false,
        willPlay: @escaping @MainActor () -> Void = {}, failed: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        guard isBuilding(from: seed) else {
            return start(
                from: seed, in: library, on: player, fromPlayerPage: fromPlayerPage, willPlay: willPlay, failed: failed
            )
        }
        if ProcessInfo.processInfo.systemUptime - startedAt > Self.doubleTapInterval { cancel() }
    }

    /// 从 `seed` 开始一台。已经在为这首歌生成就接着等那一台；正在为别的歌生成就换成这一首。
    /// - Parameters:
    ///   - willPlay: 确实要放了、放之前调用（收起发起的那一页）。
    ///   - failed: 没生成起来，参数是给人看的原因。从弹出的页面里点的，底部的提示条被那一页挡着，由页面自己写出来。
    func start(
        from seed: Song, in library: MusicLibrary, on player: AudioPlayerService, fromPlayerPage: Bool = false,
        willPlay: @escaping @MainActor () -> Void = {}, failed: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        guard !isBuilding(from: seed) else { return }
        cancel()
        let attempt = attempt
        let start = SongRadioStartPoint(seed: seed, on: player)
        seedID = seed.id
        startedAt = ProcessInfo.processInfo.systemUptime
        wait(String(localized: "song_radio_building"))
        work = Task { @MainActor [weak self, build] in
            // 先让提示画出来，再到曲库里算。
            await Task.yield()
            let answer = await build(seed, library) { [weak self] in
                guard let self, self.attempt == attempt else { return }
                self.wait(String(localized: "song_radio_waiting_server"))
            }
            guard let self, !Task.isCancelled, self.attempt == attempt else { return }
            self.stopWaiting()
            switch answer {
            case .ready(let radio):
                guard start.placement(on: player) != .superseded else { return self.clearPageNotice() }
                willPlay()
                await radio.play(on: player, from: start)
                guard self.attempt == attempt else { return }
                // 从列表里点的，歌开始放就是回执，不再多说一句；没有出声、只排好了队的要说。
                let isQueuedQuietly = !player.isPlaying && !player.isLoading && player.lastPlaybackError == nil
                guard fromPlayerPage || isQueuedQuietly else { return self.clearPageNotice() }
                let upNext = max(0, player.queueEntries.count - player.currentIndex - 1)
                self.tell(String(format: String(localized: "song_radio_started_format"), upNext))
            case .nothingSimilar:
                let reason = String(localized: "song_radio_no_matches")
                failed(reason)
                self.tell(reason)
            case .serverDidNotAnswer:
                let reason = String(localized: "song_radio_server_no_answer")
                failed(reason)
                self.tell(
                    reason, for: 6,
                    action: PMToastItem.Action(title: String(localized: "retry")) { [weak self] in
                        self?.start(
                            from: seed, in: library, on: player, fromPlayerPage: fromPlayerPage,
                            willPlay: willPlay, failed: failed
                        )
                    }
                )
            case .cancelled:
                self.clearPageNotice()
            }
        }
    }

    /// 不等了：请求断开，正在放的不受影响。
    func cancel() {
        attempt &+= 1
        work?.cancel()
        stopWaiting()
        clearPageNotice()
    }

    /// 播放页上的一处出现了，或者画不画得出变了；`showsNotice` 是 nil 就是没了（收起、换到另一处）。
    func pageSpot(_ id: UUID, showsNotice: Bool?) {
        pageSpots[id] = showsNotice
        if progress != nil { updateToast() }
    }

    private func wait(_ message: String) {
        let item = PMToastItem(
            key: Self.toastKey, message: message, systemImage: Self.symbol, showsProgress: true, duration: nil,
            action: PMToastItem.Action(title: String(localized: "cancel")) { [weak self] in self?.cancel() }
        )
        progress = item
        pageTask?.cancel()
        pageNotice = item
        guard !toastIsDue else { return updateToast() }
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.toastDelay)
            guard !Task.isCancelled, let self else { return }
            self.toastIsDue = true
            self.updateToast()
        }
    }

    /// 播放页开着时底部不出提示条：它压在播放键上，可能要压一分多钟。那块地方正说着别的，等它说完再画；
    /// 这会儿按钮和菜单里照样写着「取消」。
    private func updateToast() {
        guard let progress, toastIsDue, pageSpots.isEmpty else {
            toasts.dismiss(key: Self.toastKey)
            return
        }
        toasts.show(progress)
    }

    private func stopWaiting() {
        work = nil
        if seedID != nil { seedID = nil }
        progress = nil
        toastTask?.cancel()
        toastTask = nil
        toastIsDue = false
        toasts.dismiss(key: Self.toastKey)
        // 起播也要一会儿：播放页那一句先留着，只收掉转圈和取消。
        if var notice = pageNotice, notice.showsProgress {
            notice.message = String(localized: "song_radio_building")
            notice.showsProgress = false
            notice.action = nil
            pageNotice = notice
        }
    }

    private func clearPageNotice() {
        pageTask?.cancel()
        pageTask = nil
        if pageNotice != nil { pageNotice = nil }
    }

    /// 结果只停几秒，播放页那块地方画不出就在底部说。
    private func tell(_ message: String, for seconds: TimeInterval = 2.4, action: PMToastItem.Action? = nil) {
        let item = PMToastItem(
            key: Self.toastKey, message: message, systemImage: Self.symbol, duration: seconds, action: action
        )
        guard pageSpots.values.contains(true) else {
            clearPageNotice()
            toasts.show(item)
            return
        }
        pageTask?.cancel()
        pageNotice = item
        pageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.clearPageNotice()
        }
    }
}
