import Foundation
import Observation
import PrimuseKit

/// 投放时音箱自己的音量:读来给音量条显示,拖动时发回去。一次投放一份,停了投放就不再用。
@MainActor
@Observable
final class CastingVolume {
    /// 0…1。还没读到、音箱不让调时是 nil,那时也不发音量:不知道现在多响,一动就可能突然很大声。
    private(set) var level: Float?

    @ObservationIgnored private let controller: RemoteRendererController
    @ObservationIgnored private var range = DLNAVolumeRange.percent
    /// 音箱上现在的刻度,和等着发过去的刻度。
    @ObservationIgnored private var current: Int?
    @ObservationIgnored private var wanted: Int?
    @ObservationIgnored private var sender: Task<Void, Never>?
    @ObservationIgnored private var lastSent: ContinuousClock.Instant?
    @ObservationIgnored private var levelBeforeMute: Float?

    /// `refreshInterval`:隔多久问一次,好跟上音箱旋钮和遥控器上的改动。
    init(_ controller: RemoteRendererController, refreshInterval: Duration = .seconds(3)) {
        self.controller = controller
        guard controller.renderer.renderingControlControlURL != nil else { return }
        Task { [weak self] in
            self?.range = await controller.volumeRange()
            while self != nil {
                await self?.refresh()
                try? await Task.sleep(for: refreshInterval)
            }
        }
    }
}

extension CastingVolume {
    /// 拖动时一路跟着变:同时只有一个请求在路上,中间的值略过,最后那个一定发到。
    func set(_ value: Float) {
        guard level != nil, value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        if level != clamped { level = clamped }
        wanted = range.value(at: clamped)
        guard sender == nil else { return }
        sender = Task {
            while let next = wanted {
                wanted = nil
                guard next != current else { continue }
                if (try? await controller.setVolume(next)) != nil { current = next }
                try? await Task.sleep(for: .milliseconds(100))
            }
            lastSent = .now
            sender = nil
        }
    }

    /// 静音,再来一次回到静音前。不是在这里静音的,先给一点小的。
    func toggleMute() {
        guard let level else { return }
        if level > 0 {
            levelBeforeMute = level
            set(0)
        } else {
            set(levelBeforeMute ?? 0.1)
        }
    }

    private func refresh() async {
        let asked = ContinuousClock.now
        guard sender == nil, let value = try? await controller.getVolume() else { return }
        // 问的途中调过、刚调完的,答的可能还是调之前的。
        guard sender == nil, lastSent.map({ asked - $0 > .seconds(1) }) ?? true else { return }
        current = value
        let read = range.level(of: value)
        if level != read { level = read }
    }
}

extension RemoteRendererController {
    /// 音箱自己写的音量范围;没写、读不到时按 0…100。
    func volumeRange() async -> DLNAVolumeRange {
        guard let device = await text(at: renderer.location),
              let url = DLNAVolumeRange.serviceDescriptionURL(inDeviceDescription: device, baseURL: renderer.location),
              let service = await text(at: url) else { return .percent }
        return DLNAVolumeRange(serviceDescription: service) ?? .percent
    }

    private func text(at url: URL) async -> String? {
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension AudioPlayerService {
    /// 音量条、快捷键调的那一级现在多大,0…1:投放时是音箱自己的音量(还没读到时是 nil),其余是应用自己的音量。
    var playbackVolume: Float? {
        if let castingVolume { return castingVolume.level }
        return audioEngine.userVolume
    }

    /// 投放时声音在音箱上出,只调音箱;应用自己的音量留着不动,停了投放还是原来那么响。
    func setPlaybackVolume(_ value: Float, persist: Bool = true) {
        if let castingVolume {
            castingVolume.set(value)
        } else {
            setApplicationVolume(value, persist: persist)
        }
    }

    func adjustPlaybackVolume(by delta: Float) {
        guard let playbackVolume else { return }
        setPlaybackVolume(playbackVolume + delta)
    }
}

/// 睡眠定时最后半分钟的渐弱:降的是正在出声的那一级,记着它原来多大。
@MainActor
struct SleepVolumeFade {
    private let player: AudioPlayerService
    private var speaker: CastingVolume?
    private var original: Float?

    init(_ player: AudioPlayerService) {
        self.player = player
        begin()
    }

    private mutating func begin() {
        speaker = player.castingVolume
        original = player.playbackVolume
    }

    mutating func apply(_ level: Float) {
        // 渐弱途中开始、停了投放:原来那一级先还回去,换成现在出声的这一级。
        if speaker !== player.castingVolume {
            restore()
            begin()
        } else if original == nil {
            begin()
        }
        if let original { set(original * level) }
    }

    func restore() {
        if let original { set(original) }
    }

    /// 到点停下以后还回去。音箱要等它真的停了:暂停和音量是两个请求,音量先到的话,停之前会突然大声。
    func restoreOncePaused() {
        guard speaker != nil else { return restore() }
        Task { [self] in
            for _ in 0..<50 where player.isPlaying { try? await Task.sleep(for: .milliseconds(100)) }
            if !player.isPlaying { restore() }
        }
    }

    private func set(_ value: Float) {
        if let speaker { speaker.set(value) } else { player.setApplicationVolume(value, persist: false) }
    }
}
