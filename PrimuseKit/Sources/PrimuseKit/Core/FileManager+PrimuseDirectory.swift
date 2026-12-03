import Foundation
import os

public extension FileManager {
    /// Search-path APIs normally return one URL on Apple platforms, but using
    /// `.first!` turns an unusual container/filesystem failure into a process
    /// trap. Temporary storage is a safe last-resort location for startup.
    ///
    /// `FileManager.default` 的答案按目录记下来:`urls(for:in:)` 每次都要 `stat` 一遍容器路径,而这里一天被问几十万次
    /// (快照同步、封面、缓存的每个路径都从它拼)。真机退到后台时主线程上排着的那几次 `stat` 被采样抓到过(文件系统
    /// 正忙着合并曲库目录的 WAL)。容器路径在进程活着时不变;没答出来(落到临时目录)的不记,下次再问。
    func primuseDirectoryURL(for directory: SearchPathDirectory) -> URL {
        guard self === FileManager.default else {
            return urls(for: directory, in: .userDomainMask).first ?? temporaryDirectory
        }
        if let known = PrimuseDirectoryCache.state.withLock({ $0.urls[directory.rawValue] }) { return known }
        guard let resolved = urls(for: directory, in: .userDomainMask).first else { return temporaryDirectory }
        PrimuseDirectoryCache.state.withLock { state in
            state.urls[directory.rawValue] = resolved
            state.systemLookups[directory.rawValue, default: 0] += 1
        }
        return resolved
    }
}

/// `primuseDirectoryURL(for:)` 记下的答案(只记 `FileManager.default` 的)。
enum PrimuseDirectoryCache {
    struct State: Sendable {
        var urls: [UInt: URL] = [:]
        /// 每个目录真正去问系统、记下答案的次数(测试看缓存有没有生效)。
        var systemLookups: [UInt: Int] = [:]
    }

    static let state = OSAllocatedUnfairLock(initialState: State())
}
