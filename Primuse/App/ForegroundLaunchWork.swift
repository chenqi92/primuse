import Foundation

/// 打开 App 时顺手做的事:对一遍服务端的歌单、查服务器目录有没有变、合并重复的网盘账号、刷新订阅。
///
/// 系统会把 App 直接在后台启动(收 iCloud 推送、跑后台处理任务),界面照样建起来,这些也就跟着全跑一遍。没有人在看,做了也是
/// 白发热;12-23 一台没人碰的 iPhone 每半小时被这样叫醒一次,每次两分钟就因为处理器用得太多被系统结束。
/// 所以在后台启动时先按来的顺序记下,用户第一次打开 App 时各做一次。平常的启动不受影响,当场就做。
@MainActor
final class ForegroundLaunchWork {
    typealias Job = @MainActor () async -> Void

    static let shared = ForegroundLaunchWork()

    private let unopenedLaunch: AppBackgroundState
    private var waiting: [(name: String, job: Job)] = []
    private var isWaiting = false

    init(unopenedLaunch: AppBackgroundState = AppBackgroundFlag.unopenedLaunch) {
        self.unopenedLaunch = unopenedLaunch
    }

    /// 平常的启动:做完才返回。在后台启动的:记下就返回,第一次打开时才做。
    func run(_ name: String, _ job: @escaping Job) async {
        guard unopenedLaunch.isSet || isWaiting else { return await job() }
        waiting.append((name, job))
        plog("🌙 launched in the background: \(name) waits until the app is opened")
        guard !isWaiting else { return }
        isWaiting = true
        Task { @MainActor in
            await unopenedLaunch.waitWhileSet()
            while !waiting.isEmpty {
                let next = waiting.removeFirst()
                plog("🌙 the app was opened: \(next.name) starts")
                await next.job()
            }
            isWaiting = false
        }
    }
}

extension AppServices {
    /// 冷启动时向各个服务器问一遍有没有变。先接上次没做完的扫描收尾:`serverMirrorRefresh` 看到它在做就不重复读歌单。
    func startLaunchRefreshes() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 只等「可用」:排上的收尾自己占用歌曲模型(见 `enqueuePostScanMaintenance`),没有排着的就不为它装模型。
            await self.musicLibrary.whenUsable()
            self.scanService.resumePostScanMaintenance(
                sourceManager: self.sourceManager, library: self.musicLibrary,
                sourceStore: self.sourcesStore, scraperService: self.scraperService
            )
        }
        PendingTagWritebackStore.shared.scheduleAutomaticRetry(after: .seconds(45))
        // 先让用账号绑定的 Plex 源跟上服务器的新地址，再去查服务器目录。
        plexServerLinks.startColdLaunchRefresh()
        serverCatalogAutoRefresh.startColdLaunchRefresh()
        // 服务器上新建的歌单不该等到用户想起来去手动扫一次曲库才出现(#142)。
        serverMirrorRefresh.startColdLaunchRefresh()
        Task {
            // 只等「可用」,不为它装歌曲模型;模型不在内存里时这一轮对不了,不进冷却(见 `refresh`)。
            await musicLibrary.whenUsable()
            await tingReaderProgressSync.refresh()
        }
        #if os(iOS) || os(macOS)
        // 电台清单订阅：等启动忙完再查哪些到期了，别和首屏抢网络。
        RadioSubscriptionService.shared.startAfterLaunch()
        scraperSettingsStore.refreshSubscriptionsAfterLaunch()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            PodcastStore.shared.refreshAllIfDue()
        }
        #endif
    }
}
