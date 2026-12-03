import Foundation
import Testing
@testable import PrimuseKit

/// `primuseDirectoryURL(for:)` 对 `FileManager.default` 只问一次系统(每次问都要 `stat` 容器路径,退到后台时主线程上被抓到过)。
struct FileManagerPrimuseDirectoryTests {
    @Test func theDefaultManagerAsksTheSystemOncePerDirectory() throws {
        let directory = FileManager.SearchPathDirectory.cachesDirectory
        let expected = try #require(FileManager.default.urls(for: directory, in: .userDomainMask).first)
        let lookups = { PrimuseDirectoryCache.state.withLock { $0.systemLookups[directory.rawValue] ?? 0 } }

        let before = lookups()
        for _ in 0..<100 {
            #expect(FileManager.default.primuseDirectoryURL(for: directory) == expected)
        }
        #expect(lookups() - before <= 1, "at most the first call asks the system")

        let afterFirstRound = lookups()
        for _ in 0..<100 {
            #expect(FileManager.default.primuseDirectoryURL(for: directory) == expected)
        }
        #expect(lookups() == afterFirstRound, "answered from the cache")
    }

    @Test func anotherManagerIsNotCachedButAnswersTheSame() throws {
        let directory = FileManager.SearchPathDirectory.applicationSupportDirectory
        let expected = try #require(FileManager.default.urls(for: directory, in: .userDomainMask).first)
        let other = FileManager()
        let before = PrimuseDirectoryCache.state.withLock { $0.systemLookups[directory.rawValue] ?? 0 }
        #expect(other.primuseDirectoryURL(for: directory) == expected)
        #expect(other.primuseDirectoryURL(for: directory) == expected)
        let after = PrimuseDirectoryCache.state.withLock { $0.systemLookups[directory.rawValue] ?? 0 }
        #expect(after == before, "only FileManager.default is cached")
    }
}
