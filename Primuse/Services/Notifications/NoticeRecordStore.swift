import Foundation
import PrimuseKit

/// 应用内通知记录的存取(规则在 Kit 的 `NoticeRecordLog`)。至多 200 条,只在本机:存在 Application Support
/// 的一个 JSON 文件里,写盘合并成约一秒一次、在后台写。不进 iCloud,也不进设置备份。
@MainActor
@Observable
final class NoticeRecordStore {
    private(set) var log: NoticeRecordLog
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var writeTask: Task<Void, Never>?

    /// `fileURL` 为 nil 时只在内存里(测试)。
    init(fileURL: URL?) {
        self.fileURL = fileURL
        self.log = fileURL.flatMap(Self.load(from:)) ?? NoticeRecordLog()
    }
}

extension NoticeRecordStore {
    static let shared = NoticeRecordStore(
        fileURL: FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("notice-records.json", isDirectory: false)
    )

    var records: [NoticeRecord] { log.records }
    var unreadCount: Int { log.unreadCount }

    func record(id: UUID) -> NoticeRecord? { log.record(id: id) }

    @discardableResult
    func record(_ draft: NoticeDraft, delivery: NoticeDelivery, at date: Date = Date()) -> UUID {
        let id = log.record(draft, delivery: delivery, at: date)
        scheduleWrite()
        return id
    }

    func setDelivery(_ delivery: NoticeDelivery, for id: UUID) {
        log.setDelivery(delivery, for: id)
        scheduleWrite()
    }

    func markRead(_ id: UUID) {
        guard log.record(id: id)?.isRead == false else { return }
        log.markRead(id)
        scheduleWrite()
    }

    func markAllRead() {
        guard log.unreadCount > 0 else { return }
        log.markAllRead()
        scheduleWrite()
    }

    func remove(_ id: UUID) {
        log.remove(id)
        scheduleWrite()
    }

    func removeAll() {
        log.removeAll()
        scheduleWrite()
        plog("🔔 Notice records cleared")
    }

    private static func load(from url: URL) -> NoticeRecordLog? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard var log = try? JSONDecoder().decode(NoticeRecordLog.self, from: data) else {
            plog("🔔 Notice records unreadable; starting empty")
            return nil
        }
        log.trim(now: Date())
        return log
    }

    private func scheduleWrite() {
        guard let fileURL, writeTask == nil else { return }
        writeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            self.writeTask = nil
            guard let data = try? JSONEncoder().encode(self.log) else { return }
            await Task.detached(priority: .utility) {
                do {
                    try FileManager.default.createDirectory(
                        at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
                    )
                    try data.write(to: fileURL, options: .atomic)
                } catch {
                    plog("🔔 Notice records not saved: \(error.localizedDescription)")
                }
            }.value
        }
    }
}
