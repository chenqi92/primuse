import Foundation
import PrimuseKit

/// `sources.json` 在、却读不出来或解不开时怎么办。读不出来不等于没有音源:当成空的接着跑,下一次保存就把整份
/// 配置盖掉了,启动时还会把「不认识的音源」的歌全部删掉。只有个别几行解不开时,留一份原文件备份,那几行不会自己回来。Apple TV 不走这里:它读不出来时一直不保存,等快照重装。
enum SourcesFileRescue {
    /// 最多留几份读不出来的。到了上限就不再保存,也不盖掉。
    private static let asideLimit = 5
    /// 挪开这么久还是读不出来就不再等:总等着,没有源的歌一直清不掉。文件留着。
    private static let asidePatience: TimeInterval = 30 * 24 * 3600

    /// 读不出来的那份挪到旁边用的名字。哪次启动能读了,里面的音源再并回来。
    static func asideURLs(for storeURL: URL) -> [URL] {
        (1...asideLimit).map { storeURL.appendingPathExtension("unreadable\($0)") }
    }

    /// 启动时没读出来的文件,第一次要保存之前调一次。这会儿读得出来了(开机后还没解锁时起的进程,解锁以后就能读),
    /// 交出里面的音源;还是读不出来,先挪到旁边,返回 nil。挪不走就抛错:宁可这次不保存,也不能盖掉它。
    static func claimBeforeOverwriting(_ storeURL: URL, decoder: JSONDecoder) throws -> [MusicSource]? {
        let files = FileManager.default
        guard files.fileExists(atPath: storeURL.path) else { return [] }
        if let data = try? Data(contentsOf: storeURL) { return rows(from: data, at: storeURL, decoder: decoder) }
        guard let aside = asideURLs(for: storeURL).first(where: { !files.fileExists(atPath: $0.path) }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        try files.moveItem(at: storeURL, to: aside)
        try? files.setAttributes([.modificationDate: Date()], ofItemAtPath: aside.path)
        plog("⚠️ \(storeURL.lastPathComponent) exists but cannot be read; kept as \(aside.lastPathComponent) before saving")
        return nil
    }

    static func isWaiting(for storeURL: URL) -> Bool { !waitingURLs(for: storeURL).isEmpty }

    private static func waitingURLs(for storeURL: URL) -> [URL] {
        asideURLs(for: storeURL).filter { url in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
            let movedAt = attributes[.modificationDate] as? Date
            return FileManager.default.isReadableFile(atPath: url.path) || movedAt.map { -$0.timeIntervalSinceNow < asidePatience } ?? true
        }
    }

    /// 以前挪到旁边的几份现在都能读了,交出里面的音源;还有读不出来的返回 nil,下次启动再看。
    static func rowsLeftAside(for storeURL: URL, decoder: JSONDecoder) -> [MusicSource]? {
        var found: [MusicSource] = []
        for url in waitingURLs(for: storeURL).reversed() {
            guard let data = try? Data(contentsOf: url) else { return nil }
            for row in rows(from: data, at: url, decoder: decoder) where !found.contains(where: { $0.id == row.id }) {
                found.append(row)
            }
        }
        return found
    }

    /// 并回来并且存好以后才调。
    static func discardAside(for storeURL: URL) {
        for url in waitingURLs(for: storeURL) { try? FileManager.default.removeItem(at: url) }
    }

    private static func rows(from data: Data, at url: URL, decoder: JSONDecoder) -> [MusicSource] {
        do {
            return try decoder.decode([MusicSource].self, from: data)
        } catch {
            backUpCorruptFile(at: url, data: data, error: error)
            return readableRows(MusicSource.self, from: data, decoder: decoder)
        }
    }

    /// Snapshot the undecodable bytes next to the store (`*.corrupt`) before
    /// the next persist() can overwrite them, so the user's config is
    /// recoverable rather than silently lost. Logs the underlying error.
    static func backUpCorruptFile(at url: URL, data: Data, error: Error) {
        let backupURL = url.appendingPathExtension("corrupt")
        try? data.write(to: backupURL, options: .atomic)
        plog("⚠️ SourcesStore: failed to decode \(url.lastPathComponent) (\(error)); backed up to \(backupURL.lastPathComponent)")
    }

    /// Best-effort per-element decode: parse the JSON array and decode each
    /// element independently so a single malformed row drops only that row
    /// instead of nuking the whole list. Returns whatever decoded cleanly
    /// (possibly empty if the bytes aren't even a JSON array).
    static func readableRows<T: Decodable>(_ type: T.Type, from data: Data, decoder: JSONDecoder) -> [T] {
        guard let wrapped = try? decoder.decode([FailableDecodable<T>].self, from: data) else {
            return []
        }
        return wrapped.compactMap(\.value)
    }
}

/// Decodes `T` but never throws: a per-element decode failure leaves `value`
/// nil instead of aborting the surrounding array decode.
private struct FailableDecodable<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(T.self)
    }
}
