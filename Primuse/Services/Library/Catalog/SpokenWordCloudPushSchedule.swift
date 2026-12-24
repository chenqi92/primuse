import Foundation

/// 听书进度、书签这些合成的那份文档什么时候推给 iCloud:手动改的几秒内推,进度一直在走、攒一分半再推。
///
/// 在后台听着书时进度攒得更久。推一次要往 `UserDefaults.standard` 里写好几个键,界面上键名带点号的 `@AppStorage` 每次都要
/// 重算一遍,藏着的整棵界面跟着重画,还要叫醒网络。停下、换章、打开或离开 App 时一并推,别的设备接着听时看到的仍是停下的
/// 地方;中间一直不停的,隔 `Delays.background` 也推一次。
@MainActor
final class SpokenWordCloudPushSchedule {
    typealias Urgency = SpokenWordStore.CloudUrgency

    struct Delays: Sendable {
        var prompt: Duration = .seconds(3)
        var relaxed: Duration = .seconds(90)
        /// 在后台时,`relaxed` 之后至多再攒这么久。
        var background: Duration = .seconds(10 * 60)
    }

    /// 攒着还没推的里面最急的那一档。
    private(set) var pending: Urgency?
    /// 等着到点。
    private var waiting: Task<Void, Never>?
    /// 正在推的那一次。中途又有要推的,等它推完再说,不把它打断。
    private var pushing: Task<Void, Never>?
    private var pushesAgain = false
    private let delays: Delays
    private let background: AppBackgroundState
    private let push: @MainActor () async -> Void

    init(
        delays: Delays = Delays(), background: AppBackgroundState = AppBackgroundFlag.flag,
        push: @escaping @MainActor () async -> Void
    ) {
        self.delays = delays
        self.background = background
        self.push = push
    }

    func schedule(_ urgency: Urgency) {
        if let pending, pending >= urgency { return }
        pending = urgency
        if pushing == nil { wait(for: urgency) }
    }

    /// 攒着的不再等,现在就推。
    func pushNow() {
        guard pending != nil else { return }
        if pushing == nil { startPushing() } else { pushesAgain = true }
    }

    /// 声音停了(暂停、放完、被打断、换章)。在后台停下来,系统随时会挂起 App,等不到攒够时间。
    func playbackStopped() {
        if background.isSet { pushNow() }
    }

    /// 离开 App 时:攒着的、正在推的都推完才返回。
    func finish() async {
        pushNow()
        while let pushing { await pushing.value }
    }

    private func wait(for urgency: Urgency) {
        waiting?.cancel()
        waiting = Task { [weak self, delays, background] in
            switch urgency {
            case .prompt:
                try? await Task.sleep(for: delays.prompt)
            case .relaxed:
                try? await Task.sleep(for: delays.relaxed)
                await background.waitWhileSet(atMost: delays.background)
            }
            guard !Task.isCancelled else { return }
            self?.startPushing()
        }
    }

    private func startPushing() {
        waiting?.cancel()
        waiting = nil
        pushing = Task { [weak self, push] in
            // 真开始推之前又改的,这一次一起带走;从这里起再改的,等下一次。
            self?.pending = nil
            self?.pushesAgain = false
            await push()
            self?.finishPushing()
        }
    }

    private func finishPushing() {
        pushing = nil
        let atOnce = pushesAgain
        pushesAgain = false
        guard let pending else { return }
        if atOnce { startPushing() } else { wait(for: pending) }
    }
}
