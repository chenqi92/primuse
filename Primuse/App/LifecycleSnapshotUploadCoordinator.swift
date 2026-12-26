import Foundation
#if os(iOS)
import UIKit
#endif

/// Coordinates automatic full-library uploads with scene activity. iOS runs
/// them only after the UI has entered background; macOS keeps its settled
/// foreground behavior because a window losing focus does not suspend the app.
///
/// DL6:iOS 上这次上传以前没有自己的后台时间,只能赶上别人要来的(放内存的 1.5 秒、放歌曲模型的几秒、Spotlight、补读),
/// 多数时候进程在场景收尾(2 秒)或者 8 秒的计时之前就被挂起,回来时 `.inactive` 把它悄悄取消。现在有要传的才在
/// `.background` 当场向系统要一段后台时间,传完、回到前台、或者系统说时间到了就还回去;到期时还在导出、整理的那次被取消,
/// 已经在传的那次继续(见 `LibrarySnapshotSync.cancelUpload(reason:)`)。每一种结束都记一行。
/// DL7:上传开始时按系统说的剩余后台时间定下截止时刻交给上传(它做完一段就看下一段放不放得下,放不下当场结束、还回时间);
/// 留着做好的一段时不再等 8 秒,场景收尾跑完就接着做;回到前台(以及启动)时接上交给系统在传的那次。
/// DL9:要不要传、做不做得完、留没留着一段都要读盘、开曲库目录才知道,在主线程外算(`Environment.outlook`);
/// 以前在主线程上算,37 万首的真机上退到后台那一拍主线程被卡 3.6 秒,随后进程被系统结束。
@MainActor
final class LifecycleSnapshotUploadCoordinator {
    static let shared = LifecycleSnapshotUploadCoordinator()

    private let environment: Environment
    private var scheduledTask: Task<Void, Never>?
    /// 每排一次前进一次:旧的那次做完时不会把新排上的那次和它的后台时间清掉。
    private var scheduleGeneration = 0
    /// 排着的那次算过了、要传,正在等(DL9:之前还在主线程外算要不要传,那时被取消不记「开始之前取消」)。
    private var scheduledRunDecided = false
    /// 排着的那次已经过了等待、开始做了(之后的取消由上传自己按段处理,不再记「开始之前取消」)。
    private var scheduledRunStarted = false
    private var backgroundTime: BackgroundTime?
    /// 要了后台时间之后场景收尾没有排上上传(比如这时开始放歌,收尾直接返回):过一会儿把时间还回去。
    private var settleWatch: Task<Void, Never>?

    init(environment: Environment = .live) {
        self.environment = environment
    }
}

extension LifecycleSnapshotUploadCoordinator {
    /// 上传用到的外部能力;测试换成假的。
    struct Environment {
        /// 此刻有没有要传的(到点的导出、留着的那份、或者正在传的那次)、普通退后台(二十几秒一段)能不能跑这座曲库的导出整理
        /// (DL8:超大曲库留给空闲处理任务)、留没留着一段(进后台时不等 8 秒)。读盘、开曲库目录:在主线程外算(DL9)。
        var outlook: @MainActor (_ forBackgroundGrant: Bool) async -> LibrarySnapshotSync.AutomaticUploadOutlook
        /// 场景收尾时什么都不排的那一行(为什么不传;顺带清掉对不上的旧段,在主线程外做)。
        var noteSkipped: @MainActor (_ trigger: String) async -> Void
        /// `budget`:这一次在后台时间里还剩多少(前台、macOS、没要到后台时间时不限)。
        var upload: @MainActor (_ trigger: String, _ budget: AutomaticUploadBudget) async -> Void
        var cancelUpload: @MainActor (_ reason: String) async -> Void
        /// 向系统要一段后台时间;要不到为 nil。`onExpiry` 在系统收回之前调用。
        var beginBackgroundTime: @MainActor (_ onExpiry: @escaping @MainActor () -> Void) -> BackgroundTime?
        /// 系统说的剩余后台时间(秒);在前台或不知道时 nil。
        var backgroundTimeRemaining: @MainActor () -> TimeInterval? = { nil }
        /// 接上交给系统在传的那次(回到前台、启动时)。
        var reattachTransfer: @MainActor () -> Void = {}
        var foregroundDelay: Duration = .seconds(20)
        var backgroundDelay: Duration = .seconds(8)
        var settleGrace: Duration = .seconds(6)

        static var live: Environment { live(.shared) }

        static func live(_ sync: LibrarySnapshotSync) -> Environment {
            Environment(
                outlook: { forBackgroundGrant in
                    await sync.automaticUploadOutlookOffTheMain(forBackgroundGrant: forBackgroundGrant)
                },
                noteSkipped: { trigger in await sync.noteAutomaticUploadSkippedOffTheMain(trigger: trigger) },
                upload: { trigger, budget in
                    _ = await sync.uploadAutomaticallyIfNeeded(trigger: trigger, budget: budget)
                },
                cancelUpload: { reason in await sync.cancelUpload(reason: reason) },
                beginBackgroundTime: { onExpiry in
                    #if os(iOS)
                    return BackgroundTime.beginUIKit(onExpiry: onExpiry)
                    #else
                    return nil
                    #endif
                },
                backgroundTimeRemaining: {
                    #if os(iOS)
                    let remaining = UIApplication.shared.backgroundTimeRemaining
                    return remaining < 3_600 ? remaining : nil
                    #else
                    return nil
                    #endif
                },
                reattachTransfer: {
                    Task(priority: .utility) { await sync.reattachAutomaticTransferIfNeeded() }
                }
            )
        }
    }

    /// 一段向系统要来的后台时间。`end()` 只生效一次。
    @MainActor
    final class BackgroundTime {
        private var endAction: (@MainActor () -> Void)?
        fileprivate var expiredBeforeAttach = false

        init(end: (@MainActor () -> Void)? = nil) {
            endAction = end
        }

        func end() {
            let action = endAction
            endAction = nil
            action?()
        }

        fileprivate func attach(_ end: @escaping @MainActor () -> Void) {
            endAction = end
        }

        #if os(iOS)
        /// `primuse.library-upload`:到期回调先让协调者取消、记一行,再当场还回去,不拖系统要的挂起。
        static func beginUIKit(onExpiry: @escaping @MainActor () -> Void) -> BackgroundTime? {
            let time = BackgroundTime()
            let identifier = UIApplication.shared.beginBackgroundTask(withName: "primuse.library-upload") {
                MainActor.assumeIsolated {
                    time.expiredBeforeAttach = true
                    onExpiry()
                    time.end()
                }
            }
            guard identifier != .invalid else { return nil }
            time.attach { UIApplication.shared.endBackgroundTask(identifier) }
            // 后台时间已经用完:到期回调在 begin 返回之前就来过了,当场还回去,这一轮不要。
            guard !time.expiredBeforeAttach else {
                time.end()
                return nil
            }
            return time
        }
        #endif
    }

    func sceneDidBecomeActive(syncEnabled: Bool, library: MusicLibrary) {
        if syncEnabled { environment.reattachTransfer() }
        schedule(
            trigger: "foreground", after: environment.foregroundDelay, syncEnabled: syncEnabled,
            hasPendingSmallState: library.hasPendingPortableSnapshotChanges,
            mayUpload: { Self.songModelAllowsAutomaticUpload(library) },
            persist: { await Self.persistSmallStateIfNeeded(library) }
        )
    }

    func sceneDidEnterBackground(syncEnabled: Bool, library: MusicLibrary) {
        schedule(
            trigger: "background", after: environment.backgroundDelay, skipsWaitWithKeptStage: true, syncEnabled: syncEnabled,
            hasPendingSmallState: library.hasPendingPortableSnapshotChanges,
            mayUpload: { Self.songModelAllowsAutomaticUpload(library) },
            persist: { await Self.persistSmallStateIfNeeded(library) }
        )
    }

    /// 排上一次:先在主线程外算要不要传(DL9),要传就等 `delay`(前台 20 秒让启动和首屏安顿下来,后台 8 秒让场景收尾
    /// 排上的活先走;`skipsWaitWithKeptStage` 时留着一段就不等),再看模型 / 目录能不能导出、把小状态写下去,然后交给
    /// `LibrarySnapshotSync`(要不要传、传哪一份、结束的那一行都在那里)。算的这一会儿拿着的后台时间不还,不传时才还。
    func schedule(
        trigger: String, after delay: Duration, skipsWaitWithKeptStage: Bool = false, syncEnabled: Bool,
        hasPendingSmallState: Bool,
        mayUpload: @escaping @MainActor () -> Bool, persist: @escaping @MainActor () async -> Bool
    ) {
        scheduledTask?.cancel()
        settleWatch?.cancel()
        settleWatch = nil
        scheduleGeneration &+= 1
        scheduledRunDecided = false
        scheduledRunStarted = false
        guard syncEnabled else {
            scheduledTask = nil
            endBackgroundTime()
            return
        }
        let generation = scheduleGeneration
        let outlook = environment.outlook, noteSkipped = environment.noteSkipped, upload = environment.upload
        scheduledTask = Task(priority: .utility) { [weak self] in
            let answer = await outlook(trigger == "background")
            guard let self, !Task.isCancelled, self.scheduleGeneration == generation else { return }
            let feasible = trigger != "background"
                || answer.isBackgroundGrantFeasible
                || (hasPendingSmallState && answer.allowsBackgroundGrantForPendingSmallState)
            guard feasible, hasPendingSmallState || answer.isOwed else {
                await noteSkipped(trigger)
                self.scheduledRunDidFinish(generation)
                return
            }
            self.scheduledRunDecided = true
            do {
                // Let startup, scene restoration, and the first home snapshot
                // settle. Cancellation on the next inactive phase is immediate.
                try await Task.sleep(for: Self.startDelay(
                    delay, skipsWaitWithKeptStage: skipsWaitWithKeptStage, hasKeptStage: answer.hasKeptStage
                ))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self.scheduledRunStarted = true
            defer { self.scheduledRunDidFinish(generation) }
            guard mayUpload() else { return }
            guard await persist() else {
                plog("☁️ automatic library upload skipped: the small state could not be written trigger=\(trigger)")
                return
            }
            guard !Task.isCancelled else {
                plog("☁️ automatic library upload cancelled before it started: the scene changed while the small state was written")
                return
            }
            await upload(trigger, self.currentBudget())
        }
    }

    /// 算过要传之后等多久再上传。DL7:进后台时留着做好的一段就不等(那 8 秒是让场景收尾排上的活先走;接着做的那一段
    /// 要的就是这点时间)。
    nonisolated static func startDelay(_ delay: Duration, skipsWaitWithKeptStage: Bool, hasKeptStage: Bool) -> Duration {
        skipsWaitWithKeptStage && hasKeptStage ? .zero : delay
    }

    /// 拿着后台时间时按系统说的剩余时间定截止时刻;否则不限(前台、macOS、要不到后台时间:做到被挂起为止,与 DL6 相同)。
    private func currentBudget() -> AutomaticUploadBudget {
        guard backgroundTime != nil, let remaining = environment.backgroundTimeRemaining() else { return .unlimited }
        return .until(remaining: remaining)
    }

    /// iOS `.active`:还在等的那次不做了、正在导出整理的取消(同 `cancelScheduledUpload`),再接上交给系统在传的那次(DL7;
    /// 启动时的第一次 `.active` 也走这里)。
    func sceneDidReturnToForeground(syncEnabled: Bool = true) {
        cancelScheduledUpload()
        if syncEnabled { environment.reattachTransfer() }
    }

    /// iOS `.inactive` / `.active`,以及后台时间到期:还在等的那次不做了(记一行),正在导出、整理的那次取消,
    /// 已经在传的那次继续(回到前台不用后台时间;再退到后台时重新要)。
    func cancelScheduledUpload(reason: String = "the scene became active") {
        if scheduledTask != nil, scheduledRunDecided, !scheduledRunStarted {
            plog("☁️ automatic library upload cancelled before it started: \(reason)")
        }
        scheduledTask?.cancel()
        scheduledTask = nil
        scheduledRunDecided = false
        scheduleGeneration &+= 1
        settleWatch?.cancel()
        settleWatch = nil
        let cancel = environment.cancelUpload
        Task {
            await cancel(reason)
        }
        endBackgroundTime()
    }

    #if os(iOS)
    /// `.background` 当场(场景收尾之前):有要传的、也不在放歌(放歌时进程本来就醒着,收尾也不排上传)才拿着后台时间。
    /// 以前没有这一步:不放歌、后台也没别的活时进程在 `.background` 之后约 1.5 秒就挂起,连 2 秒后的场景收尾都等不到。
    /// DL9:有没有要传的在主线程外算;算的这一会儿先拿着后台时间(免得没算完进程就被挂起),算出不传就当场还回去。
    func sceneWillSettleInBackground(
        syncEnabled: Bool,
        isPlaybackActive: Bool,
        hasPendingSmallState: Bool = false
    ) {
        settleWatch?.cancel()
        settleWatch = nil
        endBackgroundTime()
        guard syncEnabled, !isPlaybackActive else { return }
        backgroundTime = environment.beginBackgroundTime { [weak self] in
            self?.backgroundTimeExpired()
        }
        let held = backgroundTime != nil
        let outlook = environment.outlook, grace = environment.settleGrace
        settleWatch = Task { [weak self] in
            let answer = await outlook(true)
            // 收尾已经排上(它接着拿这段时间)、回到前台或者时间到期(都已经还了):这里不再管。
            guard let self, !Task.isCancelled else { return }
            let shouldHold = answer.isBackgroundGrantFeasible
                || (hasPendingSmallState && answer.allowsBackgroundGrantForPendingSmallState)
            guard shouldHold else {
                self.endBackgroundTime()
                return
            }
            guard held else {
                plog("☁️ automatic library upload: no background time available; it waits for the next opportunity")
                return
            }
            plog("☁️ automatic library upload: background time held until the upload ends")
            do { try await Task.sleep(for: grace) } catch { return }
            guard self.scheduledTask == nil else { return }
            self.endBackgroundTime()
        }
    }
    #endif

    /// 系统要收回后台时间了。
    func backgroundTimeExpired() {
        plog("☁️ automatic library upload: background time expired")
        cancelScheduledUpload(reason: "background time expired")
    }

    /// 测试:此刻拿着后台时间。
    var holdsBackgroundTime: Bool { backgroundTime != nil }

    private func scheduledRunDidFinish(_ generation: Int) {
        guard scheduleGeneration == generation else { return }
        scheduledTask = nil
        scheduledRunDecided = false
        scheduledRunStarted = false
        endBackgroundTime()
    }

    private func endBackgroundTime() {
        let time = backgroundTime
        backgroundTime = nil
        time?.end()
    }

    static func persistSmallStateIfNeeded(_ library: MusicLibrary) async -> Bool {
        guard library.hasPendingPortableSnapshotChanges else { return true }
        if case .failure = await library.persistNowAndWait(materializePortableSnapshot: false) { return false }
        return true
    }

    /// 自动上传整座曲库要不要做:模型装着,或者模型不在内存里但整库快照能从曲库目录一页一页导出
    /// (`exportsWithoutTheSongModel`,与装着时导出的同一份字节)。两样都不行(目录也答不了)时跳过,
    /// 下一次场景切换再看;从不为上传占用或装回模型。
    static func songModelAllowsAutomaticUpload(_ library: MusicLibrary) -> Bool {
        guard library.isReady || library.exportsWithoutTheSongModel else {
            plog("☁️ Automatic library upload skipped: the song model is not loaded and the catalog cannot export")
            return false
        }
        return true
    }
}
