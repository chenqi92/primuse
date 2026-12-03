import Foundation
import PrimuseKit

extension LibraryCatalogMirror {
    /// 在后台验证本地化排序索引(`LibraryCatalog.verifyLocalizedIndexesIfNeeded`),并把写入失败自愈隔离的索引
    /// 一条一条补回来再验证(`LibraryCatalog.requalifyLocalizedIndexesIfNeeded`):这个排序身份下还有这两件事才做,
    /// 同一时间只跑一个(验证完再重验,不并行)。
    ///
    /// 不在镜像的工作队列上做:验证要对歌曲表跑一遍 `integrity_check`,几十万首的库要几十秒,而写入、
    /// 同步冲洗(`flushAuthoritativeWritesSync`,调用方可能是主线程)都排在那条队列后面。验证在另开的一条只读连接上做
    /// (不占连接池里那两条读连接,见 `LibraryCatalog.integrityCheckMessages`),看的是 WAL 快照,不挡写入;验证不过时拆索引的那一下、重验时建一条索引的那一下是短的写事务,
    /// 和别的写入由连接池串行。镜像停了、被杀了都没关系:状态都落了盘,下次空闲接着做。
    func scheduleLocalizedIndexVerification(catalog: LibraryCatalog) {
        guard (try? catalog.needsLocalizedIndexVerification()) == true
                || (try? catalog.hasPendingIndexRequalification()) == true else { return }
        let starts = lock.withLock { () -> Bool in
            guard !state.indexVerificationRunning, !state.stopped, !state.poisoned else { return false }
            state.indexVerificationRunning = true
            return true
        }
        guard starts else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { lock.withLock { state.indexVerificationRunning = false } }
            runLocalizedIndexVerification(catalog: catalog)
            // 重验期间写入又失败、自愈把新的索引列进了名单:这一轮有进展才再来一轮,最多三轮,不空转。
            let maximumRounds = 3
            var rounds = 0
            while rounds < maximumRounds, !lock.withLock({ state.stopped }) {
                rounds += 1
                guard runLocalizedIndexRequalification(catalog: catalog) else { break }
                guard (try? catalog.hasPendingIndexRequalification()) == true else { break }
            }
        }
    }

    private func runLocalizedIndexVerification(catalog: LibraryCatalog) {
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

    /// 重验自愈隔离的索引。返回这一轮有没有动过索引(补回来或判了定论)。回来的索引与新隔离的索引都会改变查询计划
    /// 与缓存的排序,所以和验证拆索引时一样通知整库重读。
    private func runLocalizedIndexRequalification(catalog: LibraryCatalog) -> Bool {
        do {
            let results = try catalog.requalifyLocalizedIndexesIfNeeded(
                isCancelled: { [self] in lock.withLock { state.stopped } },
                onResult: { [self] result in
                    guard result.restored else { return }
                    environment.log(String(
                        format: "📚 catalog localized index requalified name=%@ buildMs=%.0f checkMs=%.0f",
                        result.name, result.buildMilliseconds, result.checkMilliseconds
                    ))
                },
                onQuarantined: logQuarantine
            )
            if !results.isEmpty { events(.invalidatedAll(reason: "index requalification")) }
            return !results.isEmpty
        } catch {
            environment.log("📚 catalog localized index requalification failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 测试:等后台的索引验证与重验做完(没在跑就立刻返回)。
    func waitForLocalizedIndexVerificationForTesting() async {
        while lock.withLock({ state.indexVerificationRunning }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
