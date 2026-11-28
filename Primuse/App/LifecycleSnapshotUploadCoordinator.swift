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
@MainActor
final class LifecycleSnapshotUploadCoordinator {
    static let shared = LifecycleSnapshotUploadCoordinator()

    private let environment: Environment
    private var scheduledTask: Task<Void, Never>?
    /// 每排一次前进一次:旧的那次做完时不会把新排上的那次和它的后台时间清掉。
    private var scheduleGeneration = 0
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
        /// 此刻有没有要传的(到点的导出、留着的那份、或者正在传的那次)。
        var isUploadOwed: @MainActor () -> Bool
        /// 场景收尾时什么都不排的那一行(为什么不传)。
        var noteSkipped: @MainActor (_ trigger: String) -> Void
        var upload: @MainActor (_ trigger: String) async -> Void
        var cancelUpload: @MainActor (_ reason: String) async -> Void
        /// 向系统要一段后台时间;要不到为 nil。`onExpiry` 在系统收回之前调用。
        var beginBackgroundTime: @MainActor (_ onExpiry: @escaping @MainActor () -> Void) -> BackgroundTime?
        var foregroundDelay: Duration = .seconds(20)
        var backgroundDelay: Duration = .seconds(8)
        var settleGrace: Duration = .seconds(6)

        static var live: Environment {
            Environment(
                isUploadOwed: {
                    LibrarySnapshotSync.shared.shouldAttemptAutomaticUpload()
                        || LibrarySnapshotSync.shared.hasAutomaticUploadInFlight
                },
                noteSkipped: { trigger in LibrarySnapshotSync.shared.noteAutomaticUploadSkipped(trigger: trigger) },
                upload: { trigger in _ = await LibrarySnapshotSync.shared.uploadAutomaticallyIfNeeded(trigger: trigger) },
                cancelUpload: { reason in await LibrarySnapshotSync.shared.cancelUpload(reason: reason) },
                beginBackgroundTime: { onExpiry in
                    #if os(iOS)
                    return BackgroundTime.beginUIKit(onExpiry: onExpiry)
                    #else
                    return nil
                    #endif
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
        schedule(
            trigger: "foreground", after: environment.foregroundDelay, syncEnabled: syncEnabled,
            hasPendingSmallState: library.hasPendingPortableSnapshotChanges,
            mayUpload: { Self.songModelAllowsAutomaticUpload(library) },
            persist: { await Self.persistSmallStateIfNeeded(library) }
        )
    }

    func sceneDidEnterBackground(syncEnabled: Bool, library: MusicLibrary) {
        schedule(
            trigger: "background", after: environment.backgroundDelay, syncEnabled: syncEnabled,
            hasPendingSmallState: library.hasPendingPortableSnapshotChanges,
            mayUpload: { Self.songModelAllowsAutomaticUpload(library) },
            persist: { await Self.persistSmallStateIfNeeded(library) }
        )
    }

    /// 排上一次:先等 `delay`(前台 20 秒让启动和首屏安顿下来,后台 8 秒让场景收尾排上的活先走),再看模型 / 目录能不能导出、
    /// 把小状态写下去,然后交给 `LibrarySnapshotSync`(要不要传、传哪一份、结束的那一行都在那里)。
    func schedule(
        trigger: String, after delay: Duration, syncEnabled: Bool, hasPendingSmallState: Bool,
        mayUpload: @escaping @MainActor () -> Bool, persist: @escaping @MainActor () async -> Bool
    ) {
        scheduledTask?.cancel()
        settleWatch?.cancel()
        settleWatch = nil
        guard syncEnabled, hasPendingSmallState || environment.isUploadOwed() else {
            scheduledTask = nil
            scheduleGeneration &+= 1
            if syncEnabled { environment.noteSkipped(trigger) }
            endBackgroundTime()
            return
        }
        scheduledRunStarted = false
        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        let upload = environment.upload
        scheduledTask = Task(priority: .utility) { [weak self] in
            do {
                // Let startup, scene restoration, and the first home snapshot
                // settle. Cancellation on the next inactive phase is immediate.
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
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
            await upload(trigger)
        }
    }

    /// iOS `.inactive` / `.active`,以及后台时间到期:还在等的那次不做了(记一行),正在导出、整理的那次取消,
    /// 已经在传的那次继续(回到前台不用后台时间;再退到后台时重新要)。
    func cancelScheduledUpload(reason: String = "the scene became active") {
        if scheduledTask != nil, !scheduledRunStarted {
            plog("☁️ automatic library upload cancelled before it started: \(reason)")
        }
        scheduledTask?.cancel()
        scheduledTask = nil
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
    /// `.background` 当场(场景收尾之前):有要传的、也不在放歌(放歌时进程本来就醒着,收尾也不排上传)才要后台时间。
    /// 以前没有这一步:不放歌、后台也没别的活时进程在 `.background` 之后约 1.5 秒就挂起,连 2 秒后的场景收尾都等不到。
    func sceneWillSettleInBackground(syncEnabled: Bool, isPlaybackActive: Bool) {
        settleWatch?.cancel()
        settleWatch = nil
        endBackgroundTime()
        guard syncEnabled, !isPlaybackActive, environment.isUploadOwed() else { return }
        backgroundTime = environment.beginBackgroundTime { [weak self] in
            self?.backgroundTimeExpired()
        }
        guard backgroundTime != nil else {
            plog("☁️ automatic library upload: no background time available; it waits for the next opportunity")
            return
        }
        plog("☁️ automatic library upload: background time held until the upload ends")
        let grace = environment.settleGrace
        settleWatch = Task { [weak self] in
            do { try await Task.sleep(for: grace) } catch { return }
            guard let self, self.scheduledTask == nil else { return }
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
        scheduledRunStarted = false
        endBackgroundTime()
    }

    private func endBackgroundTime() {
        let time = backgroundTime
        backgroundTime = nil
        time?.end()
    }

    private static func persistSmallStateIfNeeded(_ library: MusicLibrary) async -> Bool {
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
