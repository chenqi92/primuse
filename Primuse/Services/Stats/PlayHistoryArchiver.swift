import Foundation
import PrimuseKit

/// 把 `PlayHistoryStore` 的 entries 按年份归档到独立 JSON 文件。
///
/// **为什么需要归档**: PlayHistoryStore 上限 5000 条 FIFO evict, 重度听歌
/// 用户跨年时早期月份的 entries 会被裁掉, 年度报告就看不到完整一年的数据。
/// 归档保证每个跨过的年都有独立 JSON 留底, 可以无限期回查。
///
/// 文件路径: `Application Support/Primuse/yearly-archives/year-<YYYY>.json`
///
/// 触发时机:
/// 1. App 启动时检查 `lastArchivedYear`, 把上次归档之后到当前年-1 之间的
///    每个年份都归档一次。
/// 2. 当年每天第一次启动时也归档一次 (合并去重): 听歌回顾随时能看「今年」,
///    不能等到年底, 年初的记录早被 5000 条上限挤掉了。
///
/// 大小: 2k 条 entries 约 200KB JSON, 很小。
@MainActor
enum PlayHistoryArchiver {
    nonisolated private static let directoryName = "yearly-archives"
    private static let lastArchivedYearKey = "primuse.playHistory.lastArchivedYear"
    private static let currentYearArchivedDayKey = "primuse.playHistory.currentYearArchivedDay"
    nonisolated private static let archiveLock = NSLock()
    nonisolated private static let classificationQueue = DispatchQueue(label: "primuse.history-classification", qos: .utility)

    static func scheduleClassificationRefresh(_ classification: PlayHistoryStore.Classification) {
        classificationQueue.async { refreshClassification(in: archiveDirectory(), using: classification) }
    }

    nonisolated static func refreshClassification(in directory: URL, using classification: PlayHistoryStore.Classification) {
        archiveLock.withLock {
            guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
            for file in files where file.lastPathComponent.hasPrefix("year-") && file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let archive = try? makeDecoder().decode(ArchivedYear.self, from: data) else { continue }
                let context = classification.recoveringLegacyEntries(archive.entries)
                let entries = archive.entries.map(context.enriching)
                guard entries != archive.entries else { continue }
                do {
                    let updated = ArchivedYear(year: archive.year, entries: entries, archivedAt: archive.archivedAt)
                    try makeEncoder().encode(updated).write(to: file, options: .atomic)
                } catch {
                    plog("PlayHistoryArchiver: classification update failed: \(error.localizedDescription)")
                }
            }
        }
    }

    struct ArchivedYear: Codable, Sendable {
        let year: Int
        let entries: [PlayHistoryStore.Entry]
        let archivedAt: Date
    }

    /// 启动时调一次。
    static func runIfNeeded(history: PlayHistoryStore = .shared) {
        #if os(iOS) || os(macOS)
        YearlyReportArtworkService.shared.prefetchOnStartupIfPermitted()
        #endif
        let calendar = Calendar.current
        let now = Date()
        let currentYear = calendar.component(.year, from: now)
        let currentMonth = calendar.component(.month, from: now)
        let currentDay = calendar.component(.day, from: now)
        let lastArchivedYear = UserDefaults.standard.integer(forKey: lastArchivedYearKey)

        let entries = history.entries
        let entriesByYear = Dictionary(grouping: entries) {
            calendar.component(.year, from: $0.playedAt)
        }

        // 第一次跑 (lastArchivedYear == 0): 从最早 entry 所在年开始, 把往年都
        // 归档一次。之后每次启动只归档新跨过的年。
        let firstYearToConsider: Int
        if lastArchivedYear == 0 {
            firstYearToConsider = entriesByYear.keys.min() ?? currentYear
        } else {
            firstYearToConsider = lastArchivedYear + 1
        }

        // 归档完整跨过的年 (current-1 及之前)
        if firstYearToConsider < currentYear {
            for year in firstYearToConsider..<currentYear {
                let yearEntries = entriesByYear[year] ?? []
                archive(year: year, entries: yearEntries)
            }
        }

        // 当年每天归档一次: 和已有归档合并, 文件 atomic write, 不会留半成品。
        // 编码几千条要几十毫秒, 放到后台, 不占启动的主线程。
        let today = "\(currentYear)-\(currentMonth)-\(currentDay)"
        let yearEntries = entriesByYear[currentYear] ?? []
        if !yearEntries.isEmpty,
           UserDefaults.standard.string(forKey: currentYearArchivedDayKey) != today {
            UserDefaults.standard.set(today, forKey: currentYearArchivedDayKey)
            Task.detached(priority: .utility) {
                archive(year: currentYear, entries: yearEntries)
            }
        }

        // lastArchivedYear 标记到 currentYear - 1 (完整年)。当前年随时可能再来
        // entries, 不算"完成归档"。
        UserDefaults.standard.set(max(currentYear - 1, lastArchivedYear), forKey: lastArchivedYearKey)
    }

    /// 加载某年的 archive。返回 nil 表示没归档过。
    nonisolated static func loadArchive(year: Int) -> ArchivedYear? {
        let url = archiveURL(for: year)
        guard let data = try? Data(contentsOf: url),
              let archive = try? makeDecoder().decode(ArchivedYear.self, from: data)
        else { return nil }
        return archive
    }

    /// 列出所有已归档的年份, 倒序 (最近年份在前)。
    nonisolated static func availableArchivedYears() -> [Int] {
        let dir = archiveDirectory()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return []
        }
        let years: [Int] = names.compactMap { name in
            // year-2026.json
            guard name.hasPrefix("year-"), name.hasSuffix(".json") else { return nil }
            let stem = name.dropFirst("year-".count).dropLast(".json".count)
            return Int(stem)
        }
        return years.sorted(by: >)
    }

    /// 给定年份的全部记录: 归档与本机记录合并去重 (当年的归档只到今天第一次
    /// 启动, 之后的还在本机记录里)。适合 YearlyReportAnalyzer 用 ── 不关心数据
    /// 来源, 只要拿到该年所有 entries。
    static func entries(forYear year: Int, history: PlayHistoryStore = .shared) -> [PlayHistoryStore.Entry] {
        let calendar = Calendar.current
        let live = history.entries.filter { calendar.component(.year, from: $0.playedAt) == year }
        return merged(live: live, archived: loadArchive(year: year)?.entries ?? [], clearedAt: history.clearedAt)
    }

    /// 本机记录加上全部归档, 给听歌回顾的「今年」「全部」用。读文件, 放在后台调。
    nonisolated static func completeHistory(
        live: [PlayHistoryStore.Entry],
        clearedAt: Date?
    ) -> [PlayHistoryStore.Entry] {
        let archived = availableArchivedYears().flatMap { loadArchive(year: $0)?.entries ?? [] }
        return merged(live: live, archived: archived, clearedAt: clearedAt)
    }

    /// 同一条 (songID + 开始时间) 只留一份, 本机的优先; 清空听歌记录之前的都不算 ──
    /// 清空也可能来自另一台设备, 那时这台的归档文件还在。
    nonisolated static func merged(
        live: [PlayHistoryStore.Entry],
        archived: [PlayHistoryStore.Entry],
        clearedAt: Date?
    ) -> [PlayHistoryStore.Entry] {
        let cutoff = clearedAt ?? .distantPast
        var indices: [String: Int] = [:]
        var result: [PlayHistoryStore.Entry] = []
        result.reserveCapacity(live.count + archived.count)
        for entry in live + archived where entry.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate {
            if let index = indices[entry.id] {
                if result[index].content == nil { result[index].content = entry.content }
            } else {
                indices[entry.id] = result.count
                result.append(entry)
            }
        }
        return result
    }

    /// 「清空听歌记录」时归档一起删掉, 否则年度回顾还会读出清空前的歌。
    static func removeAll() {
        archiveLock.withLock { try? FileManager.default.removeItem(at: archiveDirectory()) }
        UserDefaults.standard.removeObject(forKey: currentYearArchivedDayKey)
    }

    // MARK: - Internals

    nonisolated private static func archive(year: Int, entries: [PlayHistoryStore.Entry]) {
        archiveLock.lock()
        defer { archiveLock.unlock() }
        // 跟已有归档合并: live store 是 5000 条 FIFO, 跨年重度听歌会淘汰当年
        // 早期 entries, 直接覆盖会丢掉 12/28 预归档时存下的更完整数据。按
        // (songID, playedAt) == Entry.id 去重, 旧归档优先保留。
        let mergedEntries: [PlayHistoryStore.Entry]
        if let existing = loadArchive(year: year) {
            mergedEntries = merged(live: existing.entries, archived: entries, clearedAt: nil)
        } else {
            mergedEntries = entries
        }

        let archive = ArchivedYear(year: year, entries: mergedEntries, archivedAt: Date())
        let url = archiveURL(for: year)
        do {
            try ensureDirectory()
            let data = try makeEncoder().encode(archive)
            try data.write(to: url, options: .atomic)
            plog("📦 PlayHistoryArchiver: archived year=\(year), entries=\(mergedEntries.count)")
        } catch {
            plog("⚠️ PlayHistoryArchiver: archive year=\(year) failed: \(error.localizedDescription)")
        }
    }

    nonisolated private static func archiveURL(for year: Int) -> URL {
        archiveDirectory().appendingPathComponent("year-\(year).json")
    }

    nonisolated private static func archiveDirectory() -> URL {
        // tvOS 只允许写 Caches / tmp, 跟 `PlayHistoryStore` 放同一处; 别处 Application Support 不变。
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return base
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    nonisolated private static func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: archiveDirectory(), withIntermediateDirectories: true)
    }

    nonisolated private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
