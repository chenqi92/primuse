import Foundation
import PrimuseKit

/// 什么时候重挑、重新登记交给 Siri 的名单(电台、书、播客、歌)。曲库连着变的合成一次,两次之间至少隔一会儿。
/// 在后台先等着,回到前台再挑:上次交给系统的那份还在,放着歌时每换一首都要重挑一遍
/// (哪些在后台也当场做,见 `SiriCatalogRefreshSchedule.mayRunInBackground`)。
@MainActor
final class SiriCatalogRefresher {
    private var schedule = SiriCatalogRefreshSchedule()
    private var task: Task<Void, Never>?
    private let background: AppBackgroundState
    /// 挑一遍并登记。这一轮答不了时返回 false,隔一会儿再试一次。
    private let register: @MainActor (_ force: Bool) async -> Bool

    init(
        background: AppBackgroundState = AppBackgroundFlag.flag,
        register: @escaping @MainActor (_ force: Bool) async -> Bool
    ) {
        self.background = background
        self.register = register
    }

    func request(force: Bool = false) {
        guard let delay = schedule.request(at: Self.now, force: force) else { return }
        run(after: delay)
    }

    func cancel() {
        task?.cancel()
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func run(after delay: TimeInterval) {
        task?.cancel()
        task = Task { [weak self, background] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let mayRun = self?.schedule.mayRunInBackground(at: Self.now) else { return }
            if !mayRun { await background.waitWhileSet() }
            guard !Task.isCancelled, let self else { return }
            guard let force = self.schedule.begin(at: Self.now) else { return }
            let succeeded = await self.register(force)
            let next = self.schedule.complete(at: Self.now, succeeded: succeeded)
            self.task = nil
            if let next { self.run(after: next) }
        }
    }
}
