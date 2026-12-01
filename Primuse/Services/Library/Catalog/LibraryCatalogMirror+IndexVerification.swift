import Foundation
import PrimuseKit

extension LibraryCatalogMirror {
    /// 在后台验证本地化排序索引(`LibraryCatalog.verifyLocalizedIndexesIfNeeded`):这个排序身份下还没验证过才做,
    /// 同一时间只跑一个。
    ///
    /// 不在镜像的工作队列上做:验证要对歌曲表跑一遍 `integrity_check`,几十万首的库要几十秒,而写入、
    /// 同步冲洗(`flushAuthoritativeWritesSync`,调用方可能是主线程)都排在那条队列后面。验证只占一条读连接,
    /// 看的是 WAL 快照,不挡写入;验证不过时拆索引的那一下是一个短的写事务,和别的写入由连接池串行。
    /// 镜像停了、被杀了都没关系:没记「已验证」,下次空闲再来。
    func scheduleLocalizedIndexVerification(catalog: LibraryCatalog) {
        guard (try? catalog.needsLocalizedIndexVerification()) == true else { return }
        let starts = lock.withLock { () -> Bool in
            guard !state.indexVerificationRunning, !state.stopped, !state.poisoned else { return false }
            state.indexVerificationRunning = true
            return true
        }
        guard starts else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { lock.withLock { state.indexVerificationRunning = false } }
            do {
                let verified = try catalog.verifyLocalizedIndexesIfNeeded(
                    isCancelled: { [self] in lock.withLock { state.stopped } }, onQuarantined: logQuarantine
                )
                guard let verified else { return }
                environment.log(String(
                    format: "📚 catalog localized indexes verified count=%d quarantined=%d otherFindings=%d ms=%.0f",
                    verified.indexCount, verified.quarantined.count, verified.otherFindings, verified.milliseconds
                ))
                // 拆掉了索引:依赖它们的列表按整表排序重读一遍。
                if !verified.quarantined.isEmpty { events(.invalidatedAll(reason: "index quarantine")) }
            } catch {
                environment.log("📚 catalog localized index verification failed: \(error.localizedDescription)")
            }
        }
    }

    /// 测试:等后台的索引验证做完(没在跑就立刻返回)。
    func waitForLocalizedIndexVerificationForTesting() async {
        while lock.withLock({ state.indexVerificationRunning }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
