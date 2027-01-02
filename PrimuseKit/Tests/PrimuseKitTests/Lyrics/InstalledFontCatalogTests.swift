import Foundation
import Testing
@testable import PrimuseKit

@Suite("Which fonts are on this Mac")
struct InstalledFontCatalogTests {
    /// 记下点过哪些名，名单和磁盘上有什么随时能改。
    private final class FakeMac: @unchecked Sendable {
        private let lock = NSLock()
        private var _listed: Set<String>
        private var _onDisk: Set<String>
        private var _asked: [String] = []
        private var _saved: [Set<String>] = []

        init(listed: Set<String>, unlisted: Set<String> = []) {
            _listed = listed
            _onDisk = listed.union(unlisted)
        }

        var asked: [String] { lock.withLock { _asked } }
        var saved: [Set<String>] { lock.withLock { _saved } }

        func set(listed: Set<String>, unlisted: Set<String> = []) {
            lock.withLock { _listed = listed; _onDisk = listed.union(unlisted) }
        }

        func catalog(builtIn: Set<String> = [], downloaded: Set<String> = []) -> InstalledFontCatalog {
            InstalledFontCatalog(
                builtInNames: builtIn, downloaded: downloaded,
                listing: { self.lock.withLock { self._listed } },
                probe: { name in self.lock.withLock { self._asked.append(name); return self._onDisk.contains(name) } },
                saveDownloaded: { names in self.lock.withLock { self._saved.append(names) } }
            )
        }
    }

    @Test("A font nobody installed or downloaded is never asked for by name")
    func neverAsksForDownloadableFonts() {
        let mac = FakeMac(listed: ["Georgia"])
        let catalog = mac.catalog(builtIn: ["Georgia", "IowanOldStyle-Roman"])
        for name in ["HanziPenSC-W3", "STKaitiSC-Regular", "Klee-Medium", "NanumPen"] { #expect(!catalog.contains(name)) }
        #expect(catalog.contains("Georgia"))
        #expect(mac.asked.isEmpty)
    }

    @Test("A built-in font the system leaves out of its list is checked once and used")
    func findsUnlistedBuiltInFonts() {
        let mac = FakeMac(listed: ["Georgia"], unlisted: ["IowanOldStyle-Roman"])
        let catalog = mac.catalog(builtIn: ["IowanOldStyle-Roman", "PingFangSC-Regular"])
        for _ in 0..<3 {
            #expect(catalog.contains("IowanOldStyle-Roman"))
            #expect(!catalog.contains("PingFangSC-Regular"), "built in, but missing on this Mac")
        }
        #expect(mac.asked == ["IowanOldStyle-Roman", "PingFangSC-Regular"])
    }

    @Test("Refreshing follows fonts added to and removed from the Mac")
    func refreshFollowsTheMac() {
        let mac = FakeMac(listed: ["Klee-Medium"])
        let catalog = mac.catalog(builtIn: ["Charter-Roman"])
        #expect(catalog.contains("Klee-Medium"))
        #expect(!catalog.contains("Charter-Roman"))
        mac.set(listed: [], unlisted: ["Charter-Roman"])
        #expect(catalog.contains("Klee-Medium"), "drawing does not reread the list each time")
        catalog.refresh()
        #expect(!catalog.contains("Klee-Medium"))
        #expect(catalog.contains("Charter-Roman"))
    }

    @Test("A download the user asked for counts only when the font arrived")
    func confirmsDownloads() {
        let mac = FakeMac(listed: [])
        let catalog = mac.catalog()
        #expect(!catalog.confirmDownload(of: "Klee-Medium"), "cancelled or failed")
        #expect(mac.saved.isEmpty)
        #expect(!catalog.contains("Klee-Medium"))

        mac.set(listed: [], unlisted: ["Klee-Medium"])
        #expect(catalog.confirmDownload(of: "Klee-Medium"))
        #expect(catalog.contains("Klee-Medium"))
        #expect(mac.saved == [["Klee-Medium"]])
        #expect(catalog.confirmDownload(of: "Klee-Medium"))
        #expect(mac.saved.count == 1, "nothing new to remember")
    }

    @Test("A font downloaded earlier is recognised after a relaunch, and only while it is still there")
    func remembersDownloadsAcrossLaunches() {
        let mac = FakeMac(listed: [], unlisted: ["Klee-Medium"])
        #expect(mac.catalog(downloaded: ["Klee-Medium"]).contains("Klee-Medium"))
        #expect(!mac.catalog().contains("Klee-Medium"), "another Mac's choice arriving over iCloud is not a download here")
        mac.set(listed: [])
        let later = mac.catalog(downloaded: ["Klee-Medium"])
        #expect(!later.contains("Klee-Medium"))
        #expect(!later.confirmDownload(of: "Klee-Medium"))
        #expect(mac.saved == [[]], "forgotten once it is gone")
    }

    @Test("Many threads asking at once get the same answer")
    func concurrentUse() async {
        let mac = FakeMac(listed: ["Georgia"], unlisted: ["Charter-Roman"])
        let catalog = mac.catalog(builtIn: ["Charter-Roman", "PingFangSC-Regular"])
        let answers = await withTaskGroup(of: [Bool].self) { group in
            for index in 0..<64 {
                group.addTask {
                    if index.isMultiple(of: 8) { catalog.refresh() }
                    return ["Georgia", "Charter-Roman", "PingFangSC-Regular", "NanumPen"].map(catalog.contains)
                }
            }
            return await group.reduce(into: [[Bool]]()) { $0.append($1) }
        }
        #expect(Set(answers) == [[true, true, false, false]])
        #expect(!mac.asked.contains("NanumPen"))
    }
}
