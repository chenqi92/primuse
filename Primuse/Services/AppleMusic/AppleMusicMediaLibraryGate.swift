import Foundation

/// 系统媒体库 (MediaLibraryCore) 同一时刻只放一个人进去。
///
/// 资料库里的 MusicKit 条目 (`MusicLibraryRequest` 的结果、资料库歌单的曲目) 是懒加载的:
/// 第一次读 `playParameters`、`artwork` 这些属性时, 才在读的那条线程上同步查媒体库。
/// iOS 18.7 上列表冷启动, 四条后台线程同时这样读, MediaLibraryCore 拼 SQL 时空指针崩溃
/// (1.11.3(100) `SQLBinaryExpression::sql`, 四条线程都停在 `EntityQueryResult::entityAtIndex`)。
/// 离开主线程去碰媒体库的地方 (资料库查询、读资料库条目属性、`MPMediaQuery`) 都从这里排队;
/// 整库投影在后台分批排队，批次之间允许播放、封面等短查询进入。
/// 只串行化不能防止主线程阻塞：MusicKit 在 `response()` 之前就可能同步等待 iTunesCloud。
/// 整段 (含 `response()`) 都在门里: 查询本身也走同一个媒体库。
actor AppleMusicMediaLibraryGate {
    static let shared = AppleMusicMediaLibraryGate()
    nonisolated static let batchSize = 128

    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            isLocked = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    @MainActor
    static func runOnMainActor<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        await shared.acquire()
        do {
            let result = try await operation()
            await shared.release()
            return result
        } catch {
            await shared.release()
            throw error
        }
    }

    /// 包括第一个 await 之前的同步准备也在后台执行，不继承调用方的 MainActor。
    @concurrent
    nonisolated static func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await shared.acquire()
        do {
            let result = try await operation()
            await shared.release()
            return result
        } catch {
            await shared.release()
            throw error
        }
    }

    /// MusicItemCollection 的下标本身就可能同步查询系统媒体库，连取元素也放在门内。
    /// 按读过的条目推进游标，即使这一批全是视频或重复项也能继续。
    /// 整库投影一读就是几万首：在后台时两批之间歇够再读（不占着门），不然一直占满处理器会被系统结束。
    nonisolated static func readBatch<Items: RandomAccessCollection & Sendable, Value: Sendable>(
        _ items: Items, from cursor: Int?, projecting project: @Sendable (Items.Element) -> Value?
    ) async throws -> (values: [Value], next: Int?, count: Int) where Items.Index == Int {
        await LibraryPasses.restInBackground()
        try Task.checkCancellation()
        return try await run {
            try Task.checkCancellation()
            return try autoreleasepool {
                let start = cursor ?? items.startIndex
                let end = min(start + batchSize, items.endIndex)
                var values: [Value] = []
                values.reserveCapacity(end - start)
                for index in start..<end {
                    try Task.checkCancellation()
                    if let value = project(items[index]) { values.append(value) }
                }
                try Task.checkCancellation()
                return (values, end == items.endIndex ? nil : end, end - start)
            }
        }
    }
}
