import Foundation
import CryptoKit
import MusicKit
import PrimuseKit
#if os(iOS)
import MediaPlayer
#endif
#if os(macOS)
import iTunesLibrary
#endif

/// 系统媒体库 (MediaLibraryCore) 同一时刻只放一个人进去。
///
/// 资料库里的 MusicKit 条目 (`MusicLibraryRequest` 的结果、资料库歌单的曲目) 是懒加载的:
/// 第一次读 `playParameters`、`artwork` 这些属性时, 才在读的那条线程上同步查媒体库。
/// iOS 18.7 上列表冷启动, 四条后台线程同时这样读, MediaLibraryCore 拼 SQL 时空指针崩溃
/// (1.11.3(100) `SQLBinaryExpression::sql`, 四条线程都停在 `EntityQueryResult::entityAtIndex`)。
/// 离开主线程去碰媒体库的地方 (资料库查询、读资料库条目属性、`MPMediaQuery`) 都从这里排队;
/// 主线程上的整库投影也排进来；请求初始化、配置与分页则通过 `run` 在后台执行。
/// 只串行化不能防止主线程阻塞：MusicKit 在 `response()` 之前就可能同步等待 iTunesCloud。
/// 整段 (含 `response()`) 都在门里: 查询本身也走同一个媒体库。
actor AppleMusicMediaLibraryGate {
    static let shared = AppleMusicMediaLibraryGate()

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
}
