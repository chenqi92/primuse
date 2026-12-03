import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server identity pin store")
struct ServerIdentityPinStoreTests {
    private func makeStore() -> (ServerIdentityPinStore, UserDefaults, NotificationCenter) {
        let defaults = UserDefaults(suiteName: "ServerIdentityPinStoreTests.\(UUID().uuidString)")!
        let center = NotificationCenter()
        return (ServerIdentityPinStore(defaults: defaults, notificationCenter: center), defaults, center)
    }

    private func pin(_ identity: String, _ strength: ServerIdentityPin.Strength) -> ServerIdentityPin {
        ServerIdentityPin(family: "mediabrowser", identity: identity, strength: strength, learnedAt: Date())
    }

    @Test("Pins persist per source and survive a new store instance")
    func persistence() {
        let (store, defaults, _) = makeStore()
        #expect(store.learn(pin("abc12345", .firstUse), for: "s1"))
        #expect(!store.learn(pin("abc12345", .firstUse), for: "s1"))
        let reopened = ServerIdentityPinStore(defaults: defaults, notificationCenter: NotificationCenter())
        #expect(reopened.pin(for: "s1")?.identity == "abc12345")
        #expect(reopened.pin(for: "s2") == nil)
    }

    @Test("A repeated mismatch keeps the user's choice; a new identity is a new notice")
    func mismatchRecords() throws {
        let (store, _, _) = makeStore()
        store.recordMismatch(sourceID: "s1", address: "192.168.1.10:8096", family: "mediabrowser",
                             observed: "xyz12345", pinned: "abc12345")
        let notice = try #require(store.visibleNotices(for: "s1").first)
        store.keepNotConnecting(notice)
        #expect(store.visibleNotices(for: "s1").isEmpty)
        store.recordMismatch(sourceID: "s1", address: "192.168.1.10:8096", family: "mediabrowser",
                             observed: "xyz12345", pinned: "abc12345")
        #expect(store.visibleNotices(for: "s1").isEmpty)
        store.recordMismatch(sourceID: "s1", address: "192.168.1.10:8096", family: "mediabrowser",
                             observed: "other123", pinned: "abc12345")
        #expect(store.visibleNotices(for: "s1").map(\.observedIdentity) == ["other123"])
    }

    @Test("Trusting re-pins to the observed identity and clears the notice")
    func trust() throws {
        let (store, _, _) = makeStore()
        store.learn(pin("abc12345", .firstUse), for: "s1")
        store.recordMismatch(sourceID: "s1", address: "192.168.1.10:8096", family: "mediabrowser",
                             observed: "xyz12345", pinned: "abc12345")
        let notice = try #require(store.visibleNotices(for: "s1").first)
        store.trust(notice)
        #expect(store.pin(for: "s1")?.identity == "xyz12345")
        #expect(store.pin(for: "s1")?.strength == .userConfirmed)
        #expect(store.visibleNotices(for: "s1").isEmpty)
    }

    @Test("Trusting a responder without an identity drops the pin so it is learned again")
    func trustWithoutIdentity() throws {
        let (store, _, _) = makeStore()
        store.learn(pin("abc12345", .firstUse), for: "s1")
        store.recordMismatch(sourceID: "s1", address: "nas.local:8096", family: "mediabrowser",
                             observed: nil, pinned: "abc12345")
        store.trust(try #require(store.visibleNotices(for: "s1").first))
        #expect(store.pin(for: "s1") == nil)
    }

    @Test("A stronger pin for the observed identity settles the matching notices")
    func strongerLearningClearsNotices() {
        let (store, _, _) = makeStore()
        store.learn(pin("abc12345", .firstUse), for: "s1")
        store.recordMismatch(sourceID: "s1", address: "192.168.1.10:8096", family: "mediabrowser",
                             observed: "xyz12345", pinned: "abc12345")
        #expect(store.learn(pin("xyz12345", .authenticatedTransport), for: "s1"))
        #expect(store.visibleNotices(for: "s1").isEmpty)
    }

    @Test("Notices are capped per source")
    func cap() {
        let (store, _, _) = makeStore()
        for index in 0..<(ServerIdentityPinPolicy.maximumNoticesPerSource + 4) {
            store.recordMismatch(sourceID: "s1", address: "10.0.0.\(index):8096", family: "mediabrowser",
                                 observed: "id\(index)abcdef", pinned: "abc12345",
                                 at: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        let notices = store.visibleNotices(for: "s1")
        #expect(notices.count == ServerIdentityPinPolicy.maximumNoticesPerSource)
        #expect(notices.first?.address == "10.0.0.\(ServerIdentityPinPolicy.maximumNoticesPerSource + 3):8096")
    }

    @Test("Removing a source drops its pin and notices")
    func removal() {
        let (store, _, _) = makeStore()
        store.learn(pin("abc12345", .firstUse), for: "s1")
        store.recordMismatch(sourceID: "s1", address: "a:1", family: "mediabrowser", observed: nil, pinned: "abc12345")
        store.removeAll(for: "s1")
        #expect(store.pin(for: "s1") == nil)
        #expect(store.visibleNotices(for: "s1").isEmpty)
    }

    @Test("Changes are announced")
    func notification() async {
        let (store, _, center) = makeStore()
        let received = CollectedValues<[String]>([])
        let token = center.addObserver(forName: ServerIdentityPinStore.didChangeNotification, object: store, queue: nil) { note in
            if let id = note.userInfo?[ServerIdentityPinStore.sourceIDUserInfoKey] as? String {
                received.withValue { $0.append(id) }
            }
        }
        defer { center.removeObserver(token) }
        store.learn(pin("abc12345", .firstUse), for: "s9")
        #expect(received.value == ["s9"])
    }

    @Test("Decoding is tolerant: a broken entry is dropped, unknown strength reads as first use")
    func tolerantDecoding() throws {
        let (_, defaults, _) = makeStore()
        let raw = """
        {"pins":{"good":{"family":"plex","identity":"abcdef123456","strength":9},
                 "broken":{"family":"plex"},
                 "old":{"family":"mediabrowser","identity":"0011223344"}},
         "notices":[{"sourceID":"good","address":"192.168.1.2:32400","observedIdentity":"ffff0000aaaa"},
                    {"address":"missing source"}],
         "future":"ignored"}
        """
        defaults.set(Data(raw.utf8), forKey: ServerIdentityPinStore.defaultsKey)
        let store = ServerIdentityPinStore(defaults: defaults, notificationCenter: NotificationCenter())
        #expect(store.pin(for: "good")?.strength == .firstUse)
        #expect(store.pin(for: "broken") == nil)
        #expect(store.pin(for: "old")?.identity == "0011223344")
        #expect(store.visibleNotices(for: "good").count == 1)
    }

    @Test("Garbage in the defaults key reads as empty")
    func garbage() {
        let (_, defaults, _) = makeStore()
        defaults.set(Data("not json".utf8), forKey: ServerIdentityPinStore.defaultsKey)
        let store = ServerIdentityPinStore(defaults: defaults, notificationCenter: NotificationCenter())
        #expect(store.pin(for: "any") == nil)
        #expect(store.allVisibleNotices().isEmpty)
    }
}

/// 测试里跨线程收集回调结果。
private final class CollectedValues<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func withValue(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&stored)
    }
}
