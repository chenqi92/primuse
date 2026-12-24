import Foundation
import os
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// 「在不在后台」这一件事,全 App 只在这里记一份:哪个线程都能读,变了就告诉来登记过的,也能等到回前台。
///
/// 各处自己听 `didEnterBackground` 记一份是错的:系统把 App 直接在后台启动时(静默推送、后台刷新、车机、锁屏放歌)
/// 这个通知不会来,那一份就一直停在「前台」。12-23 同一台 iPhone 上两次因此被结束:整库任务的门以为在前台,
/// 专辑艺术家核对照样把整库走一遍,和正在读的歌单叠在一起,一分钟里用满了 48 秒处理器时间。
final class AppBackgroundState: @unchecked Sendable {
    private struct Waiters {
        var continuations: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// 还没排上就被取消的。
        var cancelled: Set<UUID> = []
    }

    private let value: OSAllocatedUnfairLock<Bool>
    private let waiters = OSAllocatedUnfairLock(initialState: Waiters())
    /// 改值与挨个告知在这把锁里做:两个线程先后改,登记的人看到的先后也一样。告知途中再读、再登记都行。
    private let delivery = NSRecursiveLock()
    private var observers: [@Sendable (Bool) -> Void] = []

    init(isSet: Bool = false) { value = OSAllocatedUnfairLock(initialState: isSet) }

    /// 在后台为 true。
    var isSet: Bool { value.withLock { $0 } }

    func set(_ inBackground: Bool) {
        delivery.withLock {
            let changed = value.withLock { current -> Bool in
                defer { current = inBackground }
                return current != inBackground
            }
            guard changed else { return }
            for observer in observers { observer(inBackground) }
        }
        guard !inBackground else { return }
        let woken = waiters.withLock { waiters -> [CheckedContinuation<Void, Never>] in
            defer { waiters.continuations = [:] }
            return Array(waiters.continuations.values)
        }
        for continuation in woken { continuation.resume() }
    }

    /// 登记之后每次变化都会告知。登记时已经在后台的当场先告知一次:在那之后才建出来的也不会以为自己在前台。
    /// 登记的与进程同寿命,不用摘。
    func observe(_ change: @escaping @Sendable (Bool) -> Void) {
        delivery.withLock {
            observers.append(change)
            if isSet { change(true) }
        }
    }

    /// 在前台时马上返回;在后台时等到回前台,或者自己被取消。
    func waitWhileSet() async {
        let id = UUID()
        while isSet, !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resumesNow = waiters.withLock { waiters -> Bool in
                        guard waiters.cancelled.remove(id) == nil, isSet else { return true }
                        waiters.continuations[id] = continuation
                        return false
                    }
                    if resumesNow { continuation.resume() }
                }
            } onCancel: {
                let continuation = waiters.withLock { waiters -> CheckedContinuation<Void, Never>? in
                    if let waiting = waiters.continuations.removeValue(forKey: id) { return waiting }
                    waiters.cancelled.insert(id)
                    return nil
                }
                continuation?.resume()
            }
        }
        waiters.withLock { _ = $0.cancelled.remove(id) }
    }

    /// 先等 `delay`,再等到回前台。
    func waitWhileSet(after delay: Duration) async {
        try? await Task.sleep(for: delay)
        await waitWhileSet()
    }

    /// 等到了为 true;等的途中自己被取消为 false。
    func waitUntilCleared() async -> Bool {
        await waitWhileSet()
        return !Task.isCancelled
    }

    /// 先等 `delay`,再等到回前台;途中被取消为 false。
    func waitUntilCleared(after delay: Duration) async -> Bool {
        await waitWhileSet(after: delay)
        return !Task.isCancelled
    }

    /// 等到回前台,最多等 `limit`。在前台时、自己被取消时马上返回。
    func waitWhileSet(atMost limit: Duration) async {
        guard isSet else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.waitWhileSet() }
            group.addTask { try? await Task.sleep(for: limit) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// 页面里「隔一会儿看一眼」的重复:在前台每隔 `interval` 叫一次 `look`,在后台停着,回到前台接着。`look` 返回 false、
    /// 取消返回的任务,就不再叫。用 `Timer` 的话,锁了屏还放着歌时进程一直活着,它也就一直在主线程上醒。
    @MainActor
    func repeatInFront(every interval: Duration, _ look: @escaping @MainActor () -> Bool) -> Task<Void, Never> {
        Task { @MainActor in
            while await self.waitUntilCleared() {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                // 这一下正好赶上退到后台的不看,等回来再看。
                if !self.isSet, !look() { return }
            }
        }
    }
}

/// App 此刻在不在后台(`UIApplication.applicationState` 只能在主线程上读)。
@MainActor
enum AppBackgroundFlag {
    /// iOS 与 tvOS 上照实;macOS 没有这回事,一直是「不在」。
    nonisolated static let state = AppBackgroundState()

    /// 后台要不要省着用处理器:只有 iOS 限制后台用掉的处理器时间,别的平台上一直是「不在」。
    nonisolated static var flag: AppBackgroundState {
        #if os(iOS)
        state
        #else
        unrestricted
        #endif
    }

    #if !os(iOS)
    private nonisolated static let unrestricted = AppBackgroundState()
    #endif

    /// 隔一会儿看一眼「能不能接着做」的等待隔多久。没有人在看的时候不必一秒醒四次。
    nonisolated static var pollInterval: Duration { flag.isSet ? .seconds(2) : .milliseconds(250) }

    /// 系统把 App 直接在后台启动(收推送、跑后台任务),到现在还没有人打开过。打开一次之后一直是「不是」,后来再退到后台的不算。
    /// 打开 App 时顺手做的事(对歌单、查服务器目录、给首页备料)看这一个:没有人在看,做了也是白发热,留到第一次打开时做。
    nonisolated static let unopenedLaunch = AppBackgroundState()
    /// 上面那种启动,而且也没有在放歌。从锁屏、车机、Siri 放起来的,音乐源连不连得上要照常知道。
    nonisolated static let unattendedLaunch = AppBackgroundState()

    private static var isObserving = false

    static func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        LibraryPasses.paceCatalogWalksInBackground()
        #if os(iOS) || os(tvOS)
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            state.set(true)
        }
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                state.set(false)
                unopenedLaunch.set(false)
                unattendedLaunch.set(false)
            }
        }
        // 直接在后台启动的(系统唤醒、从锁屏或车机放歌)不会再来一次「进了后台」。曲库可能先于 UIApplication 建好,下一轮再问。
        // 前台启动途中是 `.inactive`,不算后台。
        Task { @MainActor in
            let launchedInBackground = isBackgroundLaunch(UIApplication.shared.applicationState)
            #if os(iOS)
            unopenedLaunch.set(launchedInBackground)
            unattendedLaunch.set(launchedInBackground)
            #endif
            state.set(launchedInBackground)
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    static func isBackgroundLaunch(_ applicationState: UIApplication.State) -> Bool { applicationState == .background }
    #endif
}
