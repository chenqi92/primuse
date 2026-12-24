import Foundation
import PrimuseKit

extension LibraryCatalogMirror {
    // MARK: - 补建

    /// 在工作队列上调用:补建缺的排序索引,补齐之后排一次验证。返回 false:没补完(让路了,或者省着电不建本地化的那几条)。
    func runPendingSortIndexes(catalog: LibraryCatalog) throws -> Bool {
        // 只欠验证:没有要建的,直接去排。
        guard try catalog.hasPendingSortIndexes() else {
            scheduleLocalizedIndexVerification(catalog: catalog)
            return true
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        // 设备热、省着电时每一批写入都会走到这里:什么也没建就不记。
        let isConstrained = environment.deviceIsConstrained()
        if !isConstrained { environment.log("📚 catalog sortIndexes stage=begin") }
        // 每条本地化索引补回来记一行;最后一条回来时多记累计毫秒(跨几次让路,杀掉重开的不算),与打开时拆索引那行对照。
        var lastBuilt: LibraryCatalog.LocalizedIndexBuild?
        let done = try catalog.buildPendingSortIndexes(isCancelled: restThenCheckYield, holdsLocalizedIndexes: { [self] in
            environment.deviceIsConstrained()
        }, onIndexBuilt: { [self] built in
            lastBuilt = built
            environment.log(String(
                format: "📚 catalog localized index back name=%@ ms=%.0f remaining=%d",
                built.name, built.milliseconds, built.remaining
            ))
        }, onNameKeysSwitched: { [self] switched in
            // 专辑墙或艺人列表的排序键补齐、索引换成了键的索引(旧的本地化索引已拆)。墙的先后变了:读者重读。
            environment.log(String(
                format: "📚 catalog name sort keys switched table=%@ ms=%.0f", switched.table, switched.milliseconds
            ))
            events(.invalidatedAll(reason: "name sort keys"))
        }, onMatchKeysVerified: { [self] verified in
            environment.log(String(
                format: "🎵 S7c: match keys verified rows=%d rewritten=%d ms=%.0f",
                verified.rows, verified.rewritten, verified.milliseconds
            ))
        })
        if done, let lastBuilt {
            environment.log(String(
                format: "📚 catalog localized indexes all back total ms=%.0f", lastBuilt.cumulativeMilliseconds
            ))
        }
        // 补建完(或本来就不缺)再验证:按系统比较建的索引可能内部不一致,验证不过的拆掉并隔离,不会再用也不再补建。
        // 验证不在这条工作队列上做(见 `scheduleLocalizedIndexVerification`)。
        if done { scheduleLocalizedIndexVerification(catalog: catalog) }
        if done || !isConstrained || lastBuilt != nil {
            environment.log(String(
                format: "📚 catalog sortIndexes stage=%@ ms=%.0f", done ? "done" : "deferred",
                (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
            ))
        }
        return done
    }

    // MARK: - 验证与重验

    /// 设备热了或者开着低电量模式:核对索引、补建按系统比较器排的那几条索引都等一等。它们只关系到排序快不快,
    /// 缺着的时候列表照样对。
    static func currentDeviceIsConstrained() -> Bool {
        let process = ProcessInfo.processInfo
        return process.isLowPowerModeEnabled || process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// 设备热、省着电时也照做的闲时活还有没有:不调系统比较器的补建,专辑的发行类别。省电模式一直开着的人也要等得到它们。
    func owesMaintenanceWhileConstrained() -> Bool {
        guard let catalog = lock.withLock({ state.catalog }) else { return false }
        return (try? catalog.hasPendingUnheldSortIndexes()) == true || (try? catalog.hasPendingReleaseCategoryBackfill()) == true
    }

    /// 在后台验证本地化排序索引(`LibraryCatalog.verifyLocalizedIndexesIfNeeded`),并把写入失败自愈隔离的索引
    /// 一条一条补回来再验证(`LibraryCatalog.requalifyLocalizedIndexesIfNeeded`):这个排序身份下还有这两件事才做,
    /// 同一时间只跑一个(验证完再重验,不并行)。
    ///
    /// 不在镜像的工作队列上做:几十万首的库逐行核对一遍要几十秒的处理器时间,而写入、
    /// 同步冲洗(`flushAuthoritativeWritesSync`,调用方可能是主线程)都排在那条队列后面。核对在另开的一条只读连接上做
    /// (不占连接池里那两条读连接,见 `LibraryCatalog.openIndexCheckConnection`),一批一个短的读事务,不挡写入;
    /// 验证不过时拆索引的那一下、重验时建一条索引的那一下是短的写事务,和别的写入由连接池串行。
    ///
    /// 一批一批之间按用掉的时间让出;用户在滑就等,设备热了、低电量、App 进了后台就停下,记着走到哪一行,
    /// 能做了再从那儿接着(`scheduleDeferredMaintenanceRetry`)。镜像停了、被杀了也一样:状态都落了盘。
    func scheduleLocalizedIndexVerification(catalog: LibraryCatalog) {
        guard (try? catalog.needsLocalizedIndexVerification()) == true
                || (try? catalog.hasPendingIndexRequalification()) == true else { return }
        guard !environment.deviceIsConstrained() else {
            scheduleDeferredMaintenanceRetry()
            return
        }
        let starts = lock.withLock { () -> Bool in
            guard !state.stopped, !state.poisoned else { return false }
            // 正在跑的那一趟可能已经走过了刚建的索引:记下来,它收尾时再排一次。
            guard !state.indexVerificationRunning else {
                state.indexVerificationRequested = true
                return false
            }
            state.indexVerificationRunning = true
            return true
        }
        guard starts else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            // 中途让路过:没做完的要排下一次。出错退出的不排,和以前一样等下一次空闲维护。
            let paused = InteractionFlag()
            runLocalizedIndexVerification(catalog: catalog, paused: paused)
            // 重验期间写入又失败、自愈把新的索引列进了名单:这一轮有进展才再来一轮,最多三轮,不空转。
            let maximumRounds = 3
            var rounds = 0
            while rounds < maximumRounds, !paused.isSet, !lock.withLock({ state.stopped }) {
                rounds += 1
                guard runLocalizedIndexRequalification(catalog: catalog, paused: paused) else { break }
                guard (try? catalog.hasPendingIndexRequalification()) == true else { break }
            }
            finishLocalizedIndexVerification(paused: paused.isSet)
        }
    }

    /// 后台的核对收尾。中途让路了,或者跑着的时候又有人来要过,就过一会儿再问一次还欠不欠。
    func finishLocalizedIndexVerification(paused: Bool) {
        let requested = lock.withLock { () -> Bool in
            defer { state.indexVerificationRequested = false }
            state.indexVerificationRunning = false
            return state.indexVerificationRequested
        }
        if paused || requested { scheduleDeferredMaintenanceRetry() }
    }

    /// 两批之间问一次要不要停:镜像停了、设备热了、低电量,或者闲时的活此刻不该做(在滑、App 在后台)。
    private func indexCheckShouldPause(_ paused: InteractionFlag) -> Bool {
        guard lock.withLock({ state.stopped }) || interaction.isSet || environment.deviceIsConstrained() else { return false }
        paused.set()
        return true
    }

    /// 一批做完让出处理器:刚用掉多少时间就按 `SearchIndexWorkPacing` 歇几倍(平常四倍,也就是至多占一个核的两成)。
    /// 用户在滑就等他停下来,等上半分钟还不行才收摊:一滑就停的话,每次都要存位置、重排一轮。
    private func paceIndexCheck(workSeconds: TimeInterval) {
        Thread.sleep(forTimeInterval: SearchIndexWorkPacing.delay(
            workSeconds: workSeconds, thermalLevel: ProcessInfo.processInfo.thermalState.rawValue
        ))
        refreshInteractionFlags()
        let deadline = ContinuousClock.now + .seconds(30)
        while interaction.isSet, !environment.deviceIsConstrained(), !lock.withLock({ state.stopped }),
              ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            refreshInteractionFlags()
        }
    }

    private func runLocalizedIndexVerification(catalog: LibraryCatalog, paused: InteractionFlag) {
        do {
            let verified = try catalog.verifyLocalizedIndexesIfNeeded(
                isCancelled: { [self] in indexCheckShouldPause(paused) },
                pace: { [self] seconds in paceIndexCheck(workSeconds: seconds) },
                onQuarantined: { [self] quarantine in
                    logQuarantine(quarantine)
                    // 拆掉了索引:依赖它的列表按整表排序重读一遍。
                    events(.invalidatedAll(reason: "index quarantine"))
                }
            )
            guard let verified else {
                if paused.isSet { environment.log("📚 catalog localized index verification paused") }
                return
            }
            environment.log(String(
                format: "📚 catalog localized indexes verified count=%d quarantined=%d workMs=%.0f",
                verified.indexCount, verified.quarantined.count, verified.milliseconds
            ))
        } catch {
            environment.log("📚 catalog localized index verification failed: \(error.localizedDescription)")
        }
    }

    /// 重验自愈隔离的索引。返回这一轮有没有动过索引(补回来或判了定论)。回来的索引与新隔离的索引都会改变查询计划
    /// 与缓存的排序,所以和验证拆索引时一样通知整库重读。
    private func runLocalizedIndexRequalification(catalog: LibraryCatalog, paused: InteractionFlag) -> Bool {
        do {
            let results = try catalog.requalifyLocalizedIndexesIfNeeded(
                isCancelled: { [self] in indexCheckShouldPause(paused) },
                pace: { [self] seconds in paceIndexCheck(workSeconds: seconds) },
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
