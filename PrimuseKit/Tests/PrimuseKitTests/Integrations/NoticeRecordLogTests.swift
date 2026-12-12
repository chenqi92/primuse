import Foundation
import Testing
@testable import PrimuseKit

@Suite("Notice history")
struct NoticeRecordLogTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func draft(
        _ category: NoticeCategory = .scanFailed,
        source: String? = "nas",
        reason: String = "timeout",
        body: String = "The server did not respond"
    ) -> NoticeDraft {
        NoticeDraft(
            category: category, reason: reason, sourceID: source,
            title: "Scan Not Finished", subtitle: "Library", body: body,
            whatHappened: "what", why: "why", whatNext: "next",
            actions: source.map { [.rescan(sourceID: $0)] } ?? [], isUserInitiated: true
        )
    }

    @Test("New entries go to the top and start unread")
    func newestFirst() {
        var log = NoticeRecordLog()
        let first = log.record(draft(source: "a"), delivery: .recordOnly, at: start)
        let second = log.record(draft(source: "b"), delivery: .inAppBanner, at: start.addingTimeInterval(1))
        #expect(log.records.map(\.id) == [second, first])
        #expect(log.unreadCount == 2)
        #expect(log.record(id: first)?.actions == [.rescan(sourceID: "a")])
        #expect(log.record(id: first)?.occurrences == 1)
    }

    @Test("The same thing within a few hours becomes one entry that keeps its id")
    func coalescing() {
        var log = NoticeRecordLog()
        let first = log.record(draft(), delivery: .recordOnly, at: start)
        log.record(draft(source: "other"), delivery: .recordOnly, at: start.addingTimeInterval(10))
        log.markRead(first)
        let again = log.record(draft(body: "Second try failed too"), delivery: .recordOnly, at: start.addingTimeInterval(3600))
        #expect(again == first)
        #expect(log.records.count == 2)
        #expect(log.records.first?.id == first)
        #expect(log.records.first?.occurrences == 2)
        #expect(log.records.first?.body == "Second try failed too")
        #expect(log.records.first?.createdAt == start)
        #expect(log.records.first?.updatedAt == start.addingTimeInterval(3600))
        #expect(log.records.first?.isRead == false)
    }

    @Test("A different reason or an older entry starts a new one")
    func notCoalesced() {
        var log = NoticeRecordLog()
        let first = log.record(draft(), delivery: .recordOnly, at: start)
        let otherReason = log.record(draft(reason: "network"), delivery: .recordOnly, at: start.addingTimeInterval(60))
        let later = log.record(draft(), delivery: .recordOnly, at: start.addingTimeInterval(NoticeRecordLog.coalescingWindow + 1))
        #expect(Set([first, otherReason, later]).count == 3)
        #expect(log.records.count == 3)
    }

    @Test("A merged entry remembers the loudest way it reached the listener")
    func louderDeliveryWins() {
        var log = NoticeRecordLog()
        let id = log.record(draft(.scanNeedsSignIn), delivery: .systemNotification(sound: .primuse, isPassive: false), at: start)
        log.record(draft(.scanNeedsSignIn), delivery: .recordOnly, at: start.addingTimeInterval(60))
        #expect(log.record(id: id)?.delivery == .systemNotification(sound: .primuse, isPassive: false))
        log.record(draft(.scanFolderMissing), delivery: .systemNotification(sound: .silent, isPassive: true), at: start)
        log.record(draft(.scanFolderMissing), delivery: .inAppBanner, at: start.addingTimeInterval(60))
        #expect(log.records.first?.delivery == .systemNotification(sound: .silent, isPassive: true))
        log.record(draft(.scanPaused), delivery: .recordOnly, at: start)
        log.record(draft(.scanPaused), delivery: .inAppBanner, at: start.addingTimeInterval(60))
        #expect(log.records.first?.delivery == .inAppBanner)
    }

    @Test("Delivery can be corrected after the system declined")
    func setDelivery() {
        var log = NoticeRecordLog()
        let id = log.record(draft(.iCloudStorageFull, source: nil), delivery: .systemNotification(sound: .primuse, isPassive: false), at: start)
        log.setDelivery(.recordOnly, for: id)
        #expect(log.record(id: id)?.delivery == .recordOnly)
        log.setDelivery(.inAppBanner, for: UUID())
        #expect(log.records.count == 1)
    }

    @Test("Read, remove and clear")
    func readAndClear() {
        var log = NoticeRecordLog()
        let first = log.record(draft(source: "a"), delivery: .recordOnly, at: start)
        let second = log.record(draft(source: "b"), delivery: .recordOnly, at: start)
        log.record(draft(source: "c"), delivery: .recordOnly, at: start)
        log.markRead(first)
        #expect(log.unreadCount == 2)
        log.remove(second)
        #expect(log.record(id: second) == nil)
        log.markAllRead()
        #expect(log.unreadCount == 0)
        log.removeAll()
        #expect(log.records.isEmpty)
    }

    @Test("At most 200 entries, none older than 60 days")
    func limits() {
        var log = NoticeRecordLog()
        for index in 0..<(NoticeRecordLog.maximumRecords + 15) {
            log.record(draft(source: "s\(index)"), delivery: .recordOnly, at: start.addingTimeInterval(Double(index)))
        }
        #expect(log.records.count == NoticeRecordLog.maximumRecords)
        #expect(log.records.first?.sourceID == "s\(NoticeRecordLog.maximumRecords + 14)")
        #expect(log.records.last?.sourceID == "s15")
        let muchLater = start.addingTimeInterval(NoticeRecordLog.maximumAge + 1000)
        log.record(draft(source: "fresh"), delivery: .recordOnly, at: muchLater)
        #expect(log.records.map(\.sourceID) == ["fresh"])
    }

    @Test("History survives a round trip through JSON")
    func codable() throws {
        var log = NoticeRecordLog()
        log.record(draft(.scanNeedsSignIn), delivery: .systemNotification(sound: .system, isPassive: true), at: start)
        log.record(draft(.iCloudStorageFull, source: nil), delivery: .inAppBanner, at: start)
        let data = try JSONEncoder().encode(log)
        let decoded = try JSONDecoder().decode(NoticeRecordLog.self, from: data)
        #expect(decoded == log)
        #expect(decoded.records.last?.actions == [.rescan(sourceID: "nas")])
    }
}
