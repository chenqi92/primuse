import SwiftUI

/// 用按住的总时间算位置。掉帧时不累积误差，松手也不必等下一帧。
struct MusicHoldSeek {
    static let acceleratesKey = "playback.acceleratesMusicHoldSeek"

    let start: TimeInterval
    let range: ClosedRange<TimeInterval>
    let forward: Bool
    let accelerates: Bool

    func position(after elapsed: TimeInterval) -> TimeInterval {
        let length = range.upperBound - range.lowerBound
        let initial = min(3, max(1.5, length / 20))
        let time = max(0, elapsed)
        var distance = initial * time
        if accelerates {
            // 匀加速四秒后保持上限。三分钟的歌最高 12 倍，长曲最多 30 倍。
            let peak = min(30, max(initial, length / 15))
            let ramp = min(time, 4)
            distance += (peak - initial) * (ramp * ramp / 8 + time - ramp)
        }
        if !forward { return max(range.lowerBound, start - distance) }
        // 不跨到下一首，也不让已在最后一秒的播放头往回跳。
        let end = range.upperBound - min(1, length / 20)
        return min(max(start, end), start + distance)
    }
}

@MainActor @Observable
final class TransportHoldScrub {
    private let defaults: UserDefaults
    private(set) var session: Session?
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var direction = false
    @ObservationIgnored private var consumed = false
    @ObservationIgnored private var releasedAt = -TimeInterval.infinity

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }
}

extension TransportHoldScrub {
    struct Session {
        let songID: String
        let playID: UUID?
        let beganAt: TimeInterval
        let motion: MusicHoldSeek

        @MainActor
        func matches(_ player: AudioPlayerService) -> Bool {
            player.currentSong?.id == songID && player.playID == playID
        }

        func position(at now: TimeInterval) -> TimeInterval {
            motion.position(after: now - beganAt)
        }
    }

    func begin(owner: UUID, forward: Bool, player: AudioPlayerService, now: TimeInterval = CACurrentMediaTime()) {
        guard self.owner == nil else { return }
        self.owner = owner
        direction = forward
        consumed = false
        guard let song = player.currentSong, !player.isLiveRadio, !player.currentItemIsSpokenWord,
              !player.currentSongSeekIsDeferred else { return }
        let lower = player.currentPlaybackRangeStart
        let upper = player.duration
        guard upper.isFinite, upper > lower, player.currentTime.isFinite else { return }
        let motion = MusicHoldSeek(
            start: min(upper, max(lower, player.currentTime)), range: lower...upper, forward: forward,
            accelerates: defaults.bool(forKey: MusicHoldSeek.acceleratesKey)
        )
        session = Session(songID: song.id, playID: player.playID, beganAt: now, motion: motion)
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    func finish(owner: UUID, player: AudioPlayerService, cancelled: Bool, now: TimeInterval = CACurrentMediaTime()) {
        guard self.owner == owner else { return }
        self.owner = nil
        releasedAt = now
        let previous = session
        session = nil
        guard !cancelled, let previous, previous.matches(player), !player.currentSongSeekIsDeferred else { return }
        let target = previous.position(at: now)
        guard target != previous.motion.start else { return }
        player.seek(to: target)
    }

    /// 同一次抬手的 Button 回调可能先于或晚于手势结束。只拦同一方向的那一次。
    func consumesTap(forward: Bool, now: TimeInterval = CACurrentMediaTime()) -> Bool {
        guard forward == direction, owner != nil || (!consumed && now - releasedAt < 0.1) else { return false }
        consumed = true
        return true
    }
}

struct TransportHoldScrubGesture: ViewModifier {
    let forward: Bool
    let isEnabled: Bool
    let scrub: TransportHoldScrub
    let player: AudioPlayerService
    @State private var owner = UUID()
    @GestureState private var isHolding = false

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45, maximumDistance: 24)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($isHolding) { value, state, _ in
                        if case .second(true, _) = value { state = true }
                    }
                    .onChanged { value in
                        if case .second(true, _) = value {
                            scrub.begin(owner: owner, forward: forward, player: player)
                        }
                    }
                    .onEnded { _ in scrub.finish(owner: owner, player: player, cancelled: false) },
                including: isEnabled ? .all : .subviews
            )
            .onChange(of: isHolding) { _, holding in
                if !holding { scrub.finish(owner: owner, player: player, cancelled: true) }
            }
            .onDisappear { scrub.finish(owner: owner, player: player, cancelled: true) }
    }
}
