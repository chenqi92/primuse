import PrimuseKit
import SwiftUI

/// 歌放起来、停下来时告诉场景那边(从 `PrimuseApp.swift` 挪出)。放在一个不占地方的视图里,理由见 `NetworkPathChangeObserver`。
struct PlaybackActivityObserver: View {
    let player: AudioPlayerService
    /// 在后台时每放起一首都会来一次 true,不只是停下以后重新放起来的那一次。
    let report: (Bool) -> Void
    @State private var settling = PlaybackActivitySettling()

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: PlaybackActivitySettling.Activity(
                isPlaying: player.isPlaybackActive, isLoading: player.isLoading
            )) { previous, activity in
                settling.activityChanged(from: previous, to: activity, report: report)
            }
    }
}

/// 在后台放着歌时,两首之间、等网络的那一会儿引擎会停一下。原来每停一下就当成停了、出声又当成放起来了:每换一首歌,
/// Spotlight、扫描、补读标签和系统的后台任务都收一遍再排一遍。在后台等停稳了才报「停了」;放起来总是当场报,哪怕中间
/// 没报过停:空当里别处可能已经按「停了」安排过(见 `BackgroundPlaybackArrangement`)。在前台照旧当场报。
@MainActor
final class PlaybackActivitySettling {
    enum Activity: Equatable {
        case playing, loading, stopped

        init(isPlaying: Bool, isLoading: Bool) {
            self = isPlaying ? .playing : (isLoading ? .loading : .stopped)
        }
    }

    /// 停了这么久还没接着放,才算停了。
    nonisolated static let stopGrace: Duration = .seconds(3)

    private let background: AppBackgroundState
    private let grace: Duration
    private let system: BackgroundTimeAssertion.System?
    private var current = Activity.stopped
    /// 最后报出去的是在放还是停了。
    private var reported: Bool?
    private var report: ((Bool) -> Void)?
    private var countdown: Task<Void, Never>?
    private var heldTime: BackgroundTimeAssertion?

    init(
        background: AppBackgroundState = AppBackgroundFlag.flag,
        grace: Duration = PlaybackActivitySettling.stopGrace,
        system: BackgroundTimeAssertion.System? = nil
    ) {
        self.background = background
        self.grace = grace
        self.system = system
    }

    func activityChanged(from previous: Activity, to activity: Activity, report: @escaping (Bool) -> Void) {
        let isPlaying = activity == .playing
        let believed = reported ?? (previous == .playing)
        reported = believed
        current = activity
        self.report = report
        guard background.isSet else {
            stopWaiting()
            reported = isPlaying
            if isPlaying != (previous == .playing) { report(isPlaying) }
            return
        }
        if isPlaying {
            stopWaiting()
            reported = true
            report(true)
            return
        }
        // 早就报过停了,或者一直没放起来:没有要等的。
        guard believed else { return }
        countdown?.cancel()
        countdown = nil
        holdTime()
        // 还在读下一首:等它放起来,或者停下。要时间的那一下就到期了的,已经报过了。
        guard activity == .stopped, reported == true else { return }
        countdown = Task { [weak self, grace] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    /// 没有声音的这一会儿系统随时可能挂起 App,先要一段时间;到期了就当停稳了,让扫描、补读把断点存好。
    private func holdTime() {
        guard heldTime == nil else { return }
        let assertion = BackgroundTimeAssertion("primuse.playback.between-songs", system: system) { [weak self] in
            self?.settle()
        }
        heldTime = assertion.isExpired ? nil : assertion
    }

    /// 停稳了。已经回到前台的不报:场景那边按此刻的样子重新安排过了。
    private func settle() {
        let isPlaying = current == .playing
        let changed = reported != isPlaying
        reported = isPlaying
        if changed, background.isSet { report?(isPlaying) }
        stopWaiting()
    }

    private func stopWaiting() {
        countdown?.cancel()
        countdown = nil
        heldTime?.end()
        heldTime = nil
    }
}

#if os(iOS)
/// App 在后台时怎么安排各处的活。放着歌:扫描和补读标签换成慢节奏接着做,刮削、系统搜索、歌词全文和整理曲库都停着。
/// 停了:趁系统还给的那点时间反过来。
///
/// 换安排的不止「放起来、停下来」这一处:离开前台两秒后的场景收尾、系统给的后台任务,都按各自看到的那一刻换。那一刻可能
/// 正好是两首之间的空当,于是音乐还在放,安排却成了「停了」:整理的活陪着音乐一直跑,扫描和补读过一会儿反而停了。所以每放起
/// 一首都挨个看各处此刻的样子(`isInForce`),不靠「上次说过在放」。
@MainActor
struct BackgroundPlaybackArrangement {
    let scans: ScanService
    let tagReading: MetadataBackfillService
    let scraper: MusicScraperService
    let spotlight: SpotlightIndexService
    let lyricsText: LyricsTextBackfillService
    let maintenance: BackgroundLibraryMaintenanceCoordinator
    let library: MusicLibrary
    /// 有没扫完、此刻也没在扫的,接着扫。
    let resumeInterruptedScans: @MainActor () -> Void
    /// 还有活没做完的,请系统以后叫醒 App 接着做。
    let requestWake: @MainActor () -> Void
}

extension BackgroundPlaybackArrangement {
    /// 各处是不是都在「放着歌」的安排里。`playbackChanged` 里每收一样,这里就看一样。
    var isInForce: Bool {
        scans.backgroundPlaybackProfileActive
            && tagReading.executionMode == .backgroundDuringPlayback
            && spotlight.isSynchronizationSuspended
            && !lyricsText.isRunning
            && !scraper.isScraping
            && !maintenance.hasPendingMaintenance
    }

    func playbackChanged(isPlaying: Bool) {
        if isPlaying { songStarted() } else { playbackStopped() }
    }

    /// 放起来了,或者接着放下一首了。
    private func songStarted() {
        let needsArranging = !isInForce
        if needsArranging {
            // A remote-control play command can arrive after the scene already
            // entered background. Scraping, indexing and lyrics are quiesced
            // with their durable checkpoints intact; scanning instead moves to
            // the reduced playback profile, which releases the UIKit
            // assertions that would otherwise expire under it.
            tagReading.readingConfigurationChanged()
            tagReading.setExecutionMode(.backgroundDuringPlayback)
            scans.setBackgroundPlaybackActive(true)
            scraper.cancelPreservingCheckpoint(reason: .backgroundPlayback)
            spotlight.suspendSynchronization()
            lyricsText.stop()
            // Playback postpones maintenance, but the pending scene
            // settlement must still release publications and persist.
            maintenance.cancelMaintenance()
        }
        // 放着歌时断了的扫描和补读,换一首就再试一次(失败的有自己的等待时间)。
        resumeInterruptedScans()
        tagReading.startForSceneTransition()
        if needsArranging { requestWake() }
    }

    /// 停稳了。场景收尾、系统的后台任务在空当里已经按「停了」安排过的,不再来一遍。
    private func playbackStopped() {
        guard scans.backgroundPlaybackProfileActive || tagReading.executionMode != .background else { return }
        // Still backgrounded without audio: re-arm the finite UIKit window so
        // its expiration persists checkpoints and cancels the scans before iOS
        // suspends us.
        tagReading.readingConfigurationChanged()
        tagReading.setExecutionMode(.background)
        scans.setBackgroundPlaybackActive(false)
        spotlight.resumePendingSynchronization(library: library)
        tagReading.startForSceneTransition()
        requestWake()
    }

    static var app: BackgroundPlaybackArrangement {
        let services = AppServices.shared
        let scans = services.scanService, tagReading = services.metadataBackfill, scraper = services.scraperService
        let library = services.musicLibrary, sources = services.sourcesStore, sourceManager = services.sourceManager
        return BackgroundPlaybackArrangement(
            scans: scans, tagReading: tagReading, scraper: scraper, spotlight: services.spotlightIndex,
            lyricsText: services.lyricsTextBackfill, maintenance: .shared, library: library,
            resumeInterruptedScans: {
                library.onUsable {
                    guard scans.hasResumableScanWork, !scans.hasActiveScans else { return }
                    scans.resumePendingScans(
                        context: .background, sourceManager: sourceManager, library: library,
                        sourceStore: sources, scraperService: scraper
                    )
                }
            },
            requestWake: {
                scans.scheduleBackgroundResumeIfNeeded(
                    backfillPending: tagReading.hasPendingWork,
                    backfillRequiresNetworkConnectivity: tagReading.backgroundWakeRequiresNetworkConnectivityFromCachedCounts,
                    scrapePending: scraper.hasPendingBackgroundContinuation,
                    localImportPending: LocalImportService.hasPendingScan,
                    sourceStore: sources
                )
            }
        )
    }
}
#endif
