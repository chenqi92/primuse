import Foundation
import PrimuseKit

/// The exactly-once completion contract of a background processing task.
/// `BGTask` exists only on iOS, so `BackgroundProcessingDrain` depends on this
/// instead and stays buildable — and testable — on every platform.
protocol BackgroundTaskCompleting: AnyObject, Sendable {
    var isCompleted: Bool { get }

    /// Returns true only for the caller that actually completed the task.
    @discardableResult
    func complete(success: Bool) -> Bool
}

/// One BGProcessingTask drain: scans → scraping → metadata backfill → owed
/// automatic whole-library upload preparation/hand-over, then a renewed request.
/// Every dependency is an injected closure so the ordering, the
/// background-playback branch and the expiration/renewal contract can be
/// exercised without BGTaskScheduler.
///
/// Two invariants the previous inline implementation did not hold:
/// * the next BGProcessing request is scheduled exactly once per drain,
///   including after an expiration (previously an expired task returned
///   without scheduling, so pending work never got another wake);
/// * the task is completed exactly once, and whoever completes it owns the
///   renewal.
@MainActor
final class BackgroundProcessingDrain {
    struct Dependencies: Sendable {
        /// Stage 2: the library is loaded off the main actor and published
        /// once. Every dependency below reads or mutates it, so the drain
        /// takes the library before it starts any of them.
        /// 6c: 先看有没有活儿;有就占用歌曲模型(启动装载中等发布,被放掉了就请它装回来),返回结束这份占用的
        /// 闭包,整轮跑完才放手。答不了有没有(启动状态还没读完)按有算。一样活儿都没有时返回 nil:不占用,
        /// 下面每一步照样走一遍(都是空跑),不为一次系统唤醒装整座曲库;自动上传也不需要装模型(从目录流式导出,DL8)。
        var holdLibraryIfThereIsWork: @MainActor @Sendable () async -> (@MainActor @Sendable () -> Void)? = { {} }
        var isPlaybackActive: @MainActor @Sendable () -> Bool = { false }
        var isApplicationActive: @MainActor @Sendable () -> Bool = { false }
        var hasResumableScanWork: @MainActor @Sendable () -> Bool = { false }
        var resumeScans: @MainActor @Sendable () -> Void = {}
        var waitForScans: @MainActor @Sendable () async -> Void = {}
        var cancelScans: @MainActor @Sendable () -> Void = {}
        var startPeriodicQuickSync: @MainActor @Sendable () -> Void = {}
        var hasPendingScrape: @MainActor @Sendable () -> Bool = { false }
        var resumeScrape: @MainActor @Sendable () -> Void = {}
        var waitForScrape: @MainActor @Sendable () async -> Void = {}
        var cancelScrape: @MainActor @Sendable () -> Void = {}
        var backfillHasPendingWork: @MainActor @Sendable () -> Bool = { false }
        var startBackfill: @MainActor @Sendable () -> Void = {}
        var waitBackfillIdle: @MainActor @Sendable () async -> Void = {}
        var setBackfillMode: @MainActor @Sendable (MetadataBackfillExecutionMode) -> Void = { _ in }
        var expireBackfill: @MainActor @Sendable () -> Void = {}
        /// 空闲唤醒末尾顺带做欠着的自动整库上传(导出、整理留盘、把附件交给系统的长时操作,DL8)。
        var runAutomaticUploadIfNeeded: @MainActor @Sendable () async -> Void = {}
        var expireAutomaticUpload: @MainActor @Sendable () -> Void = {}
        var setBackgroundPlaybackActive: @MainActor @Sendable (Bool) -> Void = { _ in }
        /// Identity resolution and interrupted local imports. Postponed while
        /// audio is playing, exactly like scraping and indexing.
        var prepareNonPlaybackWork: @MainActor @Sendable () -> Void = {}
        var scheduleNextRequest: @MainActor @Sendable () -> Void = {}
    }

    // Both are immutable and Sendable, so `expire()` can read the completion
    // from whatever queue BGTaskScheduler calls it on.
    private nonisolated let completion: any BackgroundTaskCompleting
    private nonisolated let dependencies: Dependencies
    private var didScheduleNextRequest = false

    /// `BGTaskScheduler` can run the launch handler off the main queue, so the
    /// drain must be constructible before hopping onto the main actor.
    nonisolated init(
        completion: any BackgroundTaskCompleting,
        dependencies: Dependencies
    ) {
        self.completion = completion
        self.dependencies = dependencies
    }

    func run() async {
        let endLibraryHold = await dependencies.holdLibraryIfThereIsWork()
        defer { endLibraryHold?() }
        guard !completion.isCompleted else { return }
        if dependencies.isPlaybackActive() {
            await drainDuringPlayback()
            return
        }

        dependencies.setBackgroundPlaybackActive(false)
        dependencies.setBackfillMode(.background)
        // Drain bounded snapshots for as long as this system task owns
        // execution time. Expiration cancels work and preserves the queue.
        dependencies.prepareNonPlaybackWork()
        if dependencies.hasResumableScanWork() {
            dependencies.resumeScans()
        }
        dependencies.startPeriodicQuickSync()
        await dependencies.waitForScans()
        guard libraryIsReadyForMoreWork() else { return }
        // Playback can start from the lock screen while this drain is
        // suspended, so the check repeats after every long wait.
        if dependencies.isPlaybackActive() {
            await drainDuringPlayback()
            return
        }

        if dependencies.hasPendingScrape() {
            dependencies.resumeScrape()
            await dependencies.waitForScrape()
            guard libraryIsReadyForMoreWork() else { return }
            if dependencies.isPlaybackActive() {
                await drainDuringPlayback()
                return
            }
        }

        if dependencies.backfillHasPendingWork() {
            dependencies.startBackfill()
            await dependencies.waitBackfillIdle()
            guard libraryIsReadyForMoreWork() else { return }
            if dependencies.isPlaybackActive() {
                await drainDuringPlayback()
                return
            }
        }

        if !dependencies.isApplicationActive() && !dependencies.isPlaybackActive() {
            await dependencies.runAutomaticUploadIfNeeded()
            guard libraryIsReadyForMoreWork() else { return }
        }
        finish()
    }

    /// 每段长等待之后、起下一段活儿之前:任务已到期时返回 false。歌曲模型从入口起一直占着(有活儿时),
    /// 等的那一会儿里不会被放掉,所以不必再等一次曲库;没占的那一轮本来就没有活儿可起(自动上传走目录)。
    private func libraryIsReadyForMoreWork() -> Bool {
        !completion.isCompleted
    }

    /// Background audio is user-facing foreground work, but it also keeps the
    /// process alive. Scans therefore continue on the reduced playback profile
    /// (no UIKit assertion, background priority, coarser library flushes)
    /// instead of being suspended, while scraping, Spotlight indexing and
    /// lyrics stay postponed.
    private func drainDuringPlayback() async {
        guard !completion.isCompleted else { return }
        dependencies.setBackgroundPlaybackActive(true)
        dependencies.setBackfillMode(.backgroundDuringPlayback)
        if dependencies.hasResumableScanWork() {
            dependencies.resumeScans()
        }
        await dependencies.waitForScans()
        guard libraryIsReadyForMoreWork() else { return }
        if dependencies.backfillHasPendingWork() {
            dependencies.startBackfill()
            await dependencies.waitBackfillIdle()
        }
        guard !completion.isCompleted else { return }
        finish()
    }

    /// Called on an arbitrary queue by BGTaskScheduler, which expects
    /// `setTaskCompleted` immediately. Completion therefore stays synchronous
    /// and only the teardown hops onto the main actor.
    nonisolated func expire() {
        guard completion.complete(success: false) else { return }
        Task { @MainActor in
            self.finishExpiration()
        }
    }

    /// Cancels the work this drain was running and *always* renews the
    /// request, so pending scans/scraping/backfill/upload still get a later wake.
    func finishExpiration() {
        if !dependencies.isApplicationActive() {
            if !dependencies.isPlaybackActive() {
                dependencies.cancelScans()
            }
            dependencies.cancelScrape()
            dependencies.expireAutomaticUpload()
        }
        dependencies.expireBackfill()
        scheduleNextRequestOnce()
    }

    private func finish() {
        scheduleNextRequestOnce()
        completion.complete(success: true)
    }

    private func scheduleNextRequestOnce() {
        guard !didScheduleNextRequest else { return }
        didScheduleNextRequest = true
        dependencies.scheduleNextRequest()
    }
}
