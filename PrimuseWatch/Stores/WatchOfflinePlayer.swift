import AVFoundation
import MediaPlayer
import Observation
import WatchKit
import ImageIO

private struct WatchPreparedOfflineTrack: @unchecked Sendable {
    let audio: AVAudioPlayer
    let cover: UIImage?
    let artwork: MPMediaItemArtwork?
    let lyrics: [WatchOfflineLyric]
}

private struct WatchLoadedOfflineCompanions: @unchecked Sendable {
    let cover: UIImage?
    let artwork: MPMediaItemArtwork?
    let lyrics: [WatchOfflineLyric]
}

@MainActor @Observable
final class WatchOfflinePlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var current: WatchOfflineFile?
    private(set) var queue: [WatchOfflineFile] = []
    private(set) var isLoading = false
    private(set) var error: String?
    var mode: WatchPlaybackMode = .sequential
    var onChange: (() -> Void)?
    private(set) var cover: UIImage?
    private(set) var lyrics: [WatchOfflineLyric] = []
    private var artwork: MPMediaItemArtwork?
    private var player: AVAudioPlayer?
    @ObservationIgnored private var playTask: Task<Void, Never>?
    @ObservationIgnored private var prepareTask: Task<WatchPreparedOfflineTrack, Error>?
    @ObservationIgnored private var companionTask: Task<Void, Never>?
    @ObservationIgnored private var companionLoadTask: Task<WatchLoadedOfflineCompanions, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var volumeObserver: NSKeyValueObservation?
    var onVolumeChange: (() -> Void)?
    private var resumeAfterInterruption = false
    private var storage: WatchOfflineStorage?
    private var generation = UUID()
}

extension WatchOfflinePlayer {
    private func installPlaybackObserversIfNeeded() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                                       object: nil, queue: .main) { [weak self] note in
            let kind = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            Task { @MainActor in self?.interrupted(kind: kind, options: options) }
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                               object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            Task { @MainActor in
                guard let self, self.current != nil else { return }
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self.pause() }
                self.onChange?()
            }
        }
        volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard self?.current != nil else { return }
                self?.onVolumeChange?()
            }
        }
        registerRemoteCommands()
    }

    var isPlaying: Bool { player?.isPlaying == true }
    var currentTime: TimeInterval { player?.currentTime ?? 0 }
    var duration: TimeInterval { player?.duration ?? 0 }

    private func cancelInFlightPreparation() {
        playTask?.cancel()
        playTask = nil
        prepareTask?.cancel()
        prepareTask = nil
    }

    private func cancelInFlightCompanions() {
        companionTask?.cancel()
        companionTask = nil
        companionLoadTask?.cancel()
        companionLoadTask = nil
    }

    func play(_ track: WatchOfflineFile, in queue: [WatchOfflineFile], storage: WatchOfflineStorage) {
        installPlaybackObserversIfNeeded()
        cancelInFlightPreparation()
        cancelInFlightCompanions()
        generation = UUID()
        let token = generation
        self.storage = storage
        self.queue = queue
        player?.stop()
        player = nil
        current = track
        cover = nil
        artwork = nil
        lyrics = []
        error = nil
        isLoading = true
        onChange?()
        let path = track.path
        let prepare = Task.detached(priority: .userInitiated) { () throws -> WatchPreparedOfflineTrack in
            try Task.checkCancellation()
            let url = try storage.resolve(path)
            try Task.checkCancellation()
            let audio = try AVAudioPlayer(contentsOf: url)
            if Task.isCancelled { audio.stop(); throw CancellationError() }
            audio.prepareToPlay()
            if Task.isCancelled { audio.stop(); throw CancellationError() }
            let companions = Self.loadCompanions(path: path, storage: storage)
            if Task.isCancelled { audio.stop(); throw CancellationError() }
            return WatchPreparedOfflineTrack(
                audio: audio,
                cover: companions.cover,
                artwork: companions.artwork,
                lyrics: companions.lyrics
            )
        }
        prepareTask = prepare
        playTask = Task { [weak self] in
            guard let self else { prepare.cancel(); return }
            do {
                let prepared = try await withTaskCancellationHandler {
                    try await prepare.value
                } onCancel: {
                    prepare.cancel()
                }
                guard !Task.isCancelled, self.generation == token else {
                    prepared.audio.stop()
                    return
                }
                self.prepareTask = nil
                prepared.audio.delegate = self
                self.player = prepared.audio
                self.cover = prepared.cover
                self.artwork = prepared.artwork
                self.lyrics = prepared.lyrics
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                try await session.activate()
                guard !Task.isCancelled, self.generation == token else {
                    prepared.audio.stop()
                    return
                }
                guard prepared.audio.play() else { throw CocoaError(.fileReadCorruptFile) }
                self.isLoading = false
                self.playTask = nil
                self.publish()
            } catch {
                guard !Task.isCancelled, self.generation == token else { return }
                self.prepareTask = nil
                self.isLoading = false
                self.playTask = nil
                self.error = WatchString("ext.watch.offline.playFailed") + "\n" + error.localizedDescription
                self.publish()
            }
        }
    }

    func toggle() {
        guard let current, let storage else { return }
        if isPlaying || isLoading { pause(); return }
        if player == nil { play(current, in: queue, storage: storage); return }
        activateAndResume()
    }

    private func activateAndResume() {
        cancelInFlightPreparation()
        let token = UUID(); generation = token
        isLoading = true; onChange?()
        playTask = Task { [weak self] in
            do {
                try await AVAudioSession.sharedInstance().activate()
                guard !Task.isCancelled, let self, self.generation == token else { return }
                guard self.player?.play() == true else { throw CocoaError(.fileReadCorruptFile) }
                self.isLoading = false; self.playTask = nil; self.publish()
            } catch {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.isLoading = false; self.playTask = nil
                self.error = error.localizedDescription; self.publish()
            }
        }
    }

    func pause() {
        generation = UUID()
        cancelInFlightPreparation()
        player?.pause(); isLoading = false; resumeAfterInterruption = false
        publish()
    }

    func seek(_ time: TimeInterval) {
        guard time.isFinite else { return }
        player?.currentTime = min(max(0, time), duration)
        publish()
    }

    func advance(backwards: Bool = false, automatically: Bool = false) {
        guard let current, let storage, let index = queue.firstIndex(where: { $0.id == current.id }), !queue.isEmpty else { return }
        if automatically, mode == .repeatOne { seek(0); activateAndResume(); return }
        if backwards, currentTime > 3 { seek(0); return }
        let next: Int
        if mode == .shuffle, queue.count > 1 {
            next = queue.indices.filter { $0 != index }.randomElement() ?? index
        } else {
            next = index + (backwards ? -1 : 1)
        }
        if next >= queue.count, mode == .sequential {
            pause(); seek(duration); return
        }
        play(queue[(next + queue.count) % queue.count], in: queue, storage: storage)
    }

    func stop() {
        generation = UUID()
        cancelInFlightPreparation()
        cancelInFlightCompanions()
        player?.stop(); player = nil; current = nil; isLoading = false
        lyrics = []; cover = nil; artwork = nil; error = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func clearError() { error = nil }

    func reloadCompanions() {
        guard let current, let storage else { return }
        cancelInFlightCompanions()
        let token = generation
        let path = current.path
        let loader = Task.detached(priority: .utility) {
            Self.loadCompanions(path: path, storage: storage)
        }
        companionLoadTask = loader
        companionTask = Task { [weak self] in
            let loaded = await withTaskCancellationHandler {
                await loader.value
            } onCancel: {
                loader.cancel()
            }
            guard !Task.isCancelled, let self, self.generation == token, self.current?.path == path else { return }
            self.companionLoadTask = nil
            self.cover = loaded.cover
            self.artwork = loaded.artwork
            self.lyrics = loaded.lyrics
            self.companionTask = nil
            self.publish()
        }
    }

    nonisolated private static func loadCompanions(path: String, storage: WatchOfflineStorage) -> WatchLoadedOfflineCompanions {
        guard !Task.isCancelled else { return WatchLoadedOfflineCompanions(cover: nil, artwork: nil, lyrics: []) }
        var cover: UIImage?
        var artwork: MPMediaItemArtwork?
        if let url = storage.companionURL(for: path, extensions: ["jpg", "jpeg", "png", "heic", "webp"]),
           !Task.isCancelled,
           let image = Self.thumbnail(at: url) {
            cover = image
            artwork = Self.makeArtwork(image)
        }
        guard !Task.isCancelled else { return WatchLoadedOfflineCompanions(cover: nil, artwork: nil, lyrics: []) }
        var lyrics: [WatchOfflineLyric] = []
        if let url = storage.companionURL(for: path, extensions: ["watchlyrics"]),
           let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 8 * 1024 * 1024,
           !Task.isCancelled,
           let decoded = try? JSONDecoder().decode([WatchOfflineLyric].self, from: data) {
            lyrics = decoded.filter { $0.time.isFinite && $0.time >= 0 }.sorted { $0.time < $1.time }
        }
        return WatchLoadedOfflineCompanions(cover: cover, artwork: artwork, lyrics: lyrics)
    }

    nonisolated static func thumbnail(at url: URL) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(
                    url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary
                  ),
                  !Task.isCancelled,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 400,
                  ] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }
    }

    /// MediaPlayer 在后台队列取封面；闭包若继承主线程隔离，Swift 6 运行时断言会直接闪退。
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    func updateQueue(_ files: [WatchOfflineFile]) { queue = files; publish() }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.player === player else { return }
            if flag { self.advance(automatically: true) }
            else { self.error = WatchString("ext.watch.offline.playFailed"); self.pause() }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let detail = error?.localizedDescription
        Task { @MainActor in
            guard self.player === player else { return }
            self.error = detail ?? WatchString("ext.watch.offline.playFailed")
            self.pause()
        }
    }

    private func interrupted(kind: UInt, options: UInt) {
        guard current != nil else { return }
        if kind == AVAudioSession.InterruptionType.began.rawValue {
            let resume = isPlaying
            pause(); resumeAfterInterruption = resume
        } else if resumeAfterInterruption, AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
            resumeAfterInterruption = false; activateAndResume()
        }
    }

    private func publish() {
        if let current {
            var info: [String: Any] = [MPMediaItemPropertyTitle: current.title,
                                      MPMediaItemPropertyArtist: current.artist,
                                      MPMediaItemPropertyPlaybackDuration: duration,
                                      MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
                                      MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0]
            if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
        onChange?()
    }

    private func registerRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        for command in [commands.playCommand, commands.pauseCommand, commands.togglePlayPauseCommand,
                        commands.nextTrackCommand, commands.previousTrackCommand] { command.isEnabled = true }
        // 处理闭包都标 `@Sendable`:系统可能不在主线程上调,不能带主线程隔离(Swift 6 会断言);活儿都转回主线程做。
        commands.playCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.toggle() } }; return .success
        }
        commands.pauseCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        commands.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in self?.toggle() }; return .success }
        commands.nextTrackCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in self?.advance() }; return .success }
        commands.previousTrackCommand.addTarget { @Sendable [weak self] _ in Task { @MainActor in self?.advance(backwards: true) }; return .success }
        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in self?.seek(position) }; return .success
        }
    }
}

enum WatchPlaybackMode: String, CaseIterable, Sendable {
    case sequential
    case repeatAll
    case repeatOne
    case shuffle

    func next(allowsShuffle: Bool) -> WatchPlaybackMode {
        let order = Self.allCases
        var index = order.firstIndex(of: self) ?? 0
        repeat {
            index = (index + 1) % order.count
        } while order[index] == .shuffle && !allowsShuffle
        return order[index]
    }

    var symbolName: String {
        switch self {
        case .sequential: "list.number"
        case .repeatAll: "repeat"
        case .repeatOne: "repeat.1"
        case .shuffle: "shuffle"
        }
    }

    var titleKey: String {
        switch self {
        case .sequential: "ext.watch.mode.sequential"
        case .repeatAll: "ext.watch.mode.repeatAll"
        case .repeatOne: "ext.watch.mode.repeatOne"
        case .shuffle: "ext.watch.mode.shuffle"
        }
    }
}

struct WatchLibrarySong: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
}
