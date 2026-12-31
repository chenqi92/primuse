#if os(macOS)
import Foundation
import PrimuseKit
import WidgetKit

@MainActor
final class MacWidgetLyricsPublisher {
    struct State {
        var song: Song?
        var artist: String
        var position: TimeInterval
        var isPlaying: Bool
        var title: String?
        var playbackRate: Double = 1
        var sampledAt: Date = Date()
    }

    private struct Identity: Equatable {
        let songID: String
        let lyricsFileName: String?
        let title: String?
        let rateThousandths: Int
    }

    let state: () -> State?
    private let load: (Song) async -> [LyricLine]
    let enabled: () -> Bool
    let publish: (LyricsSnapshot?) -> Void
    private let notificationCenter: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private var task: Task<Void, Never>?
    private var identity: Identity?
    private var generation: UInt64 = 0
    private var hasCleared = false
    private var lastEnabled: Bool?
    var lastPublishedSnapshot: LyricsSnapshot?

    init(
        state: @escaping () -> State?,
        load: @escaping (Song) async -> [LyricLine],
        enabled: @escaping () -> Bool = {
            WidgetSettings.syncEnabled()
                && WidgetSettings.widgetEnabled(PrimuseConstants.widgetLyricsEnabledKey)
                && WidgetSettings.sharedDataScope().includesLyrics
        },
        publish: @escaping (LyricsSnapshot?) -> Void = { snapshot in
            if let snapshot { snapshot.save() } else { LyricsSnapshot.clear() }
            for kind in ["LyricsWidget", "NowPlayingWidget", "NowPlayingClassicWidget"] {
                WidgetCenter.shared.reloadTimelines(ofKind: kind)
            }
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.state = state
        self.load = load
        self.enabled = enabled
        self.publish = publish
        self.notificationCenter = notificationCenter
        for name in [Notification.Name.primuseLyricsDidChange, .primuseLyricsDidCache] {
            observers.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let songID = note.object as? String ?? note.userInfo?["songID"] as? String
                Task { @MainActor [weak self] in
                    guard let self, let songID, self.state()?.song?.id == songID else { return }
                    self.refresh(force: true)
                }
            })
        }
        // 偏好变更在写入线程上同步送达，挂主队列会让后台写偏好等主线程。
        observers.append(notificationCenter.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.enabled() != self.lastEnabled else { return }
                self.refresh()
            }
        })
    }

    isolated deinit {
        task?.cancel()
        for observer in observers { notificationCenter.removeObserver(observer) }
    }

    func stop() {
        task?.cancel()
        task = nil
        generation &+= 1
        lastPublishedSnapshot = nil
        for observer in observers { notificationCenter.removeObserver(observer) }
        observers.removeAll()
    }

    func refresh(force: Bool = false) {
        let isEnabled = enabled()
        lastEnabled = isEnabled
        guard isEnabled, let current = state(), let song = current.song else {
            generation &+= 1
            task?.cancel()
            task = nil
            identity = nil
            lastPublishedSnapshot = nil
            if !hasCleared { publish(nil); hasCleared = true }
            return
        }
        let rate = WidgetPlaybackTimingPolicy.normalizedRate(current.playbackRate)
        let requested = Identity(
            songID: song.id,
            lyricsFileName: song.lyricsFileName,
            title: current.title,
            rateThousandths: Int((rate * 1000).rounded())
        )
        guard force || requested != identity else { return }
        if identity?.songID != requested.songID, !hasCleared {
            lastPublishedSnapshot = nil
            publish(nil)
            hasCleared = true
        }
        identity = requested
        generation &+= 1
        let token = generation
        task?.cancel()
        task = Task { [weak self, load] in
            guard !Task.isCancelled else { return }
            let lines = await load(song)
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.task = nil
            guard self.enabled(), let latest = self.state(),
                  latest.song?.id == requested.songID,
                  latest.song?.lyricsFileName == requested.lyricsFileName else { return }
            guard !lines.isEmpty else {
                self.identity = nil
                self.lastPublishedSnapshot = nil
                if !self.hasCleared { self.publish(nil); self.hasCleared = true }
                return
            }
            let widgetLines = WidgetLyricsPresentationPolicy.displayLines(lines)
            let playback = PlaybackState.load()
            let latestRate = WidgetPlaybackTimingPolicy.normalizedRate(latest.playbackRate)
            let snapshot = LyricsSnapshot(
                songID: song.id, title: latest.title ?? song.title, artist: latest.artist,
                coverImageName: playback?.currentSongID == song.id ? playback?.coverImageName : nil,
                lines: widgetLines,
                anchorIndex: WidgetLyricsPresentationPolicy.anchorIndex(for: latest.position, in: widgetLines),
                playbackPosition: latest.position,
                playbackRate: latestRate,
                isPlaying: latest.isPlaying,
                writingDirection: LyricWritingDirectionPolicy.resolve(in: lines),
                updatedAt: latest.sampledAt
            )
            self.lastPublishedSnapshot = snapshot
            self.publish(snapshot)
            self.hasCleared = false
        }
    }

    func waitForPendingPublication() async {
        while let task { await task.value }
    }
}
#endif
