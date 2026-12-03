import Observation
import Testing
@testable import PrimuseKit

@MainActor
@Suite("Observed derivation")
struct ObservedDerivationTests {
    @MainActor
    @Observable
    final class Source {
        var albums: [String] = ["a", "b"]
        var unrelated = 0
    }

    @Test("same key and unchanged inputs reuse the value")
    func reusesValue() {
        let source = Source()
        let derivation = ObservedDerivation<Int, [String]>()
        let first = derivation.value(for: 1) { source.albums.map { $0.uppercased() } }
        let second = derivation.value(for: 1) { source.albums.map { $0.uppercased() } }
        #expect(first == ["A", "B"])
        #expect(second == first)
        #expect(derivation.computeCount == 1)
    }

    @Test("a different key recomputes")
    func keyChangeRecomputes() {
        let source = Source()
        let derivation = ObservedDerivation<Int, [String]>()
        _ = derivation.value(for: 1) { source.albums }
        let value = derivation.value(for: 2) { source.albums + ["key"] }
        #expect(value == ["a", "b", "key"])
        #expect(derivation.computeCount == 2)
    }

    @Test("an observed input that was read invalidates the value at once")
    func readInputInvalidates() {
        let source = Source()
        let derivation = ObservedDerivation<Int, [String]>()
        _ = derivation.value(for: 1) { source.albums }
        let before = derivation.invalidations
        source.albums.append("c")
        #expect(derivation.invalidations == before + 1)
        let value = derivation.value(for: 1) { source.albums }
        #expect(value == ["a", "b", "c"])
        #expect(derivation.computeCount == 2)
    }

    @Test("an observed property that was not read does not invalidate")
    func unreadInputIsIgnored() {
        let source = Source()
        let derivation = ObservedDerivation<Int, [String]>()
        _ = derivation.value(for: 1) { source.albums }
        source.unrelated += 1
        _ = derivation.value(for: 1) { source.albums }
        #expect(derivation.invalidations == 0)
        #expect(derivation.computeCount == 1)
    }

    @Test("observers of the derivation hear about an input change")
    func outerObserverIsNotified() {
        let source = Source()
        let derivation = ObservedDerivation<Int, Int>()
        let notified = NotificationBox()
        // Like a SwiftUI body: the outer tracking reads the derived value; the second read is a cache hit
        // and so reads only `invalidations`, yet an input change must still reach the outer observer.
        _ = derivation.value(for: 0) { source.albums.count }
        withObservationTracking {
            _ = derivation.value(for: 0) { source.albums.count }
        } onChange: {
            notified.fire()
        }
        #expect(derivation.computeCount == 1)
        source.albums.removeAll()
        #expect(notified.count == 1)
        #expect(derivation.value(for: 0) { source.albums.count } == 0)
    }

    @Test("a stale invalidation from an earlier computation is ignored")
    func staleInvalidationIgnored() {
        let source = Source()
        let other = Source()
        let derivation = ObservedDerivation<Int, Int>()
        _ = derivation.value(for: 1) { other.unrelated }
        // A new key recomputes without reading `other`; the first computation's observation is still installed.
        _ = derivation.value(for: 2) { source.albums.count }
        other.unrelated += 1
        #expect(derivation.invalidations == 0)
        _ = derivation.value(for: 2) { source.albums.count }
        #expect(derivation.computeCount == 2)
    }
}

private final class NotificationBox: @unchecked Sendable {
    private var fired = 0
    func fire() { fired += 1 }
    var count: Int { fired }
}
