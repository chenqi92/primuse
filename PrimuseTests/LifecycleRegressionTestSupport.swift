import Foundation
import Observation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// Records the drain's injected calls in order. `@MainActor` makes it usable
/// from the drain's main-actor `@Sendable` dependency closures.
@MainActor
final class BackgroundDrainRecorder {
    private(set) var events: [String] = []
    var backfillModes: [MetadataBackfillExecutionMode] = []
    var playbackProfiles: [Bool] = []
    var playbackIsActive = false
    var hasScanWork = false

    func record(_ event: String) {
        events.append(event)
    }

    func count(of event: String) -> Int {
        events.filter { $0 == event }.count
    }
}

/// Lets a dependency closure reach the drain that owns it, so a test can
/// expire the task from inside one of its awaits.
@MainActor
final class BackgroundDrainBox {
    var drain: BackgroundProcessingDrain?
}

/// Stand-in for the `BGTask`-backed completion, recording every accepted
/// completion so "exactly once" can be asserted.
final class TestBackgroundTaskCompletion: BackgroundTaskCompleting, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCompletions: [Bool] = []

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !recordedCompletions.isEmpty
    }

    var completionResults: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCompletions
    }

    @discardableResult
    func complete(success: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard recordedCompletions.isEmpty else { return false }
        recordedCompletions.append(success)
        return true
    }
}
