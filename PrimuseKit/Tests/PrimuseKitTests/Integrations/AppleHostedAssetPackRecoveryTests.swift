import Foundation
import Testing

@testable import PrimuseKit

@Suite("Apple-hosted asset pack recovery")
struct AppleHostedAssetPackRecoveryTests {
    private enum DummyError: Error, Equatable {
        case unavailable
    }

    private actor State {
        var locallyAvailable: Bool
        var isHealthy: Bool
        var removedCount = 0
        var ensureCalls: [Bool] = []

        init(locallyAvailable: Bool, isHealthy: Bool) {
            self.locallyAvailable = locallyAvailable
            self.isHealthy = isHealthy
        }

        func remove() {
            removedCount += 1
            locallyAvailable = false
            isHealthy = false
        }

        func ensure(requireLatest: Bool, heal: Bool) {
            ensureCalls.append(requireLatest)
            locallyAvailable = true
            isHealthy = heal
        }
    }

    @Test("Removes a corrupt locally-available pack before re-downloading")
    func removesCorruptPackBeforeRetry() async throws {
        let state = State(locallyAvailable: true, isHealthy: false)
        let box = LockedFlag(locallyAvailable: true, isHealthy: false)
        let located = try await AppleHostedAssetPackRecovery.downloadOrRecover(
            locate: { box.isHealthy ? "healthy-pack" : nil },
            isAvailableLocally: { box.locallyAvailable },
            removeLocalPack: {
                box.remove()
                await state.remove()
            },
            ensureLocalAvailability: { requireLatest in
                await state.ensure(requireLatest: requireLatest, heal: true)
                box.set(locallyAvailable: true, isHealthy: true)
            },
            unavailableError: { DummyError.unavailable }
        )

        #expect(located == "healthy-pack")
        #expect(await state.removedCount == 1)
        #expect(await state.ensureCalls == [true])
    }

    @Test("Clears a still-corrupt pack after failed validation so subsequent retries can recover")
    func clearsBrokenPackWhenValidationStillFails() async {
        let state = State(locallyAvailable: true, isHealthy: false)
        let box = LockedFlag(locallyAvailable: true, isHealthy: false)

        await #expect(throws: DummyError.unavailable) {
            _ = try await AppleHostedAssetPackRecovery.downloadOrRecover(
                locate: { box.isHealthy ? "healthy-pack" : nil },
                isAvailableLocally: { box.locallyAvailable },
                removeLocalPack: {
                    box.remove()
                    await state.remove()
                },
                ensureLocalAvailability: { requireLatest in
                    await state.ensure(requireLatest: requireLatest, heal: false)
                    box.set(locallyAvailable: true, isHealthy: false)
                },
                unavailableError: { DummyError.unavailable }
            )
        }

        #expect(await state.removedCount == 2)
        #expect(box.locallyAvailable == false)
    }

    @Test("Clean first download skips removal and does not force requireLatestVersion")
    func cleanFirstDownloadSkipsRemoval() async throws {
        let state = State(locallyAvailable: false, isHealthy: false)
        let box = LockedFlag(locallyAvailable: false, isHealthy: false)
        let located = try await AppleHostedAssetPackRecovery.downloadOrRecover(
            locate: { box.isHealthy ? "fresh-pack" : nil },
            isAvailableLocally: { box.locallyAvailable },
            removeLocalPack: {
                box.remove()
                await state.remove()
            },
            ensureLocalAvailability: { requireLatest in
                await state.ensure(requireLatest: requireLatest, heal: true)
                box.set(locallyAvailable: true, isHealthy: true)
            },
            unavailableError: { DummyError.unavailable }
        )

        #expect(located == "fresh-pack")
        #expect(await state.removedCount == 0)
        #expect(await state.ensureCalls == [false])
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _locallyAvailable: Bool
    private var _isHealthy: Bool

    init(locallyAvailable: Bool, isHealthy: Bool) {
        self._locallyAvailable = locallyAvailable
        self._isHealthy = isHealthy
    }

    var locallyAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _locallyAvailable
    }

    var isHealthy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isHealthy
    }

    func remove() {
        lock.lock()
        _locallyAvailable = false
        _isHealthy = false
        lock.unlock()
    }

    func set(locallyAvailable: Bool, isHealthy: Bool) {
        lock.lock()
        _locallyAvailable = locallyAvailable
        _isHealthy = isHealthy
        lock.unlock()
    }
}
