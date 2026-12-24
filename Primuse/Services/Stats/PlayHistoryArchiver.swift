import Foundation
import PrimuseKit

/// 读取旧版按年归档的 JSON。升级后不再轮转或重写归档。
@MainActor
enum PlayHistoryArchiver {
    nonisolated private static let directoryName = "yearly-archives"
    private static let currentYearArchivedDayKey = "primuse.playHistory.currentYearArchivedDay"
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
        _ = history
    }

    nonisolated static func importArchives(into ledger: ListeningLedger) throws {
        for year in availableArchivedYears().sorted(by: >) {
            do {
                try importArchive(at: archiveURL(for: year), into: ledger)
            } catch {
                // Leave the checkpoint in place. A failed file must not prevent new records or other years.
                plog("PlayHistoryStore: archive \(year) not fully imported: \(error.localizedDescription)")
            }
        }
    }

    /// The old encoder stores a flat array of objects, including nested content and escaped title strings.
    /// A committed offset always points just after a complete object and resumes within the same array.
    nonisolated static func importArchive(at file: URL, into ledger: ListeningLedger, live: Bool = false) throws {
        let info = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let key =
            "archive-\(file.lastPathComponent)-\(info.fileSize ?? 0)-\(info.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let progress = try ledger.checkpoint(key)
        guard progress != "done" else { return }
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var offset = progress.flatMap(UInt64.init) ?? 0
        try stream.seek(toOffset: offset)
        let decoder = makeDecoder()
        if live { decoder.dateDecodingStrategy = .secondsSince1970 }
        var batch: [ListeningLedger.Play] = []
        var object = Data()
        var inside = offset != 0
        var escaped = false
        var quoted = false
        var depth = 0
        while let bytes = try autoreleasepool(invoking: { try stream.read(upToCount: 64 * 1024) }), !bytes.isEmpty {
            try Task.checkCancellation()
            for byte in bytes {
                offset += 1
                if inside, depth > 0 || byte == 123 { object.append(byte) }
                if escaped {
                    escaped = false
                    continue
                }
                if quoted, byte == 92 {
                    escaped = true
                    continue
                }
                if byte == 34 {
                    quoted.toggle()
                    continue
                }
                if quoted { continue }
                guard inside else {
                    inside = byte == 91
                    continue
                }
                switch byte {
                case 123: depth += 1
                case 125:
                    guard depth > 0 else { throw ListeningLedger.Failure.invalidArchive }
                    depth -= 1
                    if depth == 0 {
                        batch.append(try decoder.decode(PlayHistoryStore.Entry.self, from: object).ledgerPlay)
                        object.removeAll(keepingCapacity: true)
                        if batch.count == 512 {
                            try ledger.insert(batch, progress: (key, String(offset)))
                            batch.removeAll(keepingCapacity: true)
                        }
                    }
                case 93 where depth == 0:
                    try ledger.insert(batch, progress: (key, "done"))
                    return
                default: break
                }
            }
        }
        throw ListeningLedger.Failure.invalidArchive
    }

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

    nonisolated static func merged(
        live: [PlayHistoryStore.Entry],
        archived: [PlayHistoryStore.Entry],
        clearedAt: Date?
    ) -> [PlayHistoryStore.Entry] {
        let cutoff = clearedAt ?? .distantPast
        var indices: [String: Int] = [:]
        var result: [PlayHistoryStore.Entry] = []
        result.reserveCapacity(live.count + archived.count)
        for entry in live + archived
        where entry.playedAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate {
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
        try? FileManager.default.removeItem(at: archiveDirectory())
        UserDefaults.standard.removeObject(forKey: currentYearArchivedDayKey)
    }

    // MARK: - Internals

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
        return
            base
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
