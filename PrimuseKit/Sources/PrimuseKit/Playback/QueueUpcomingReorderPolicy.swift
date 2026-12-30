import Foundation

/// Stable identity carried by a queue-row drag. `queueEntryID` identifies the
/// exact queue slot (not merely its Song), while `roundOffset` disambiguates a
/// slot that repeat-all presents again in the next shuffle round.
public struct QueueReorderOccurrenceID: Hashable, Sendable {
    private static let payloadPrefix = "primuse.queue-entry"

    public let queueEntryID: UUID
    public let roundOffset: Int

    public init(queueEntryID: UUID, roundOffset: Int) {
        self.queueEntryID = queueEntryID
        self.roundOffset = roundOffset
    }

    public var dragPayload: String {
        "\(Self.payloadPrefix)|\(queueEntryID.uuidString)|\(roundOffset)"
    }

    public init?(dragPayload: String) {
        let fields = dragPayload.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 3,
              fields[0] == Substring(Self.payloadPrefix),
              let queueEntryID = UUID(uuidString: String(fields[1])),
              let roundOffset = Int(fields[2]),
              roundOffset >= 0 else { return nil }
        self.init(queueEntryID: queueEntryID, roundOffset: roundOffset)
    }
}

/// Resolves a drop against the latest Up Next snapshot. Dropping a row over a
/// row above it inserts before the target; dropping over a row below it inserts
/// after the target. This makes either drag direction reach the edge position
/// while keeping played/current entries outside the mutation boundary.
public enum QueueUpcomingReorderPolicy {
    public static func reorderedOccurrences(
        dragging dragged: QueueReorderOccurrenceID,
        over target: QueueReorderOccurrenceID,
        queueEntryIDs: [UUID],
        upcomingOccurrences: [QueueReorderOccurrenceID]
    ) -> [QueueReorderOccurrenceID]? {
        guard dragged != target,
              dragged.roundOffset >= 0,
              dragged.roundOffset == target.roundOffset,
              Set(queueEntryIDs).count == queueEntryIDs.count,
              Set(upcomingOccurrences).count == upcomingOccurrences.count else { return nil }

        let queueEntryIDSet = Set(queueEntryIDs)
        guard upcomingOccurrences.allSatisfy({ queueEntryIDSet.contains($0.queueEntryID) }),
              let sourceIndex = upcomingOccurrences.firstIndex(of: dragged),
              let targetIndex = upcomingOccurrences.firstIndex(of: target) else { return nil }

        var reordered = upcomingOccurrences
        let moved = reordered.remove(at: sourceIndex)
        // `targetIndex` is still the correct insertion offset after removing a
        // preceding source (insert after target), and means "before target"
        // when removing a later source.
        reordered.insert(moved, at: targetIndex)
        return reordered == upcomingOccurrences ? nil : reordered
    }

    /// Translates SwiftUI `List`/`ForEach` `.onMove(fromOffsets:toOffset:)` into
    /// ordered `moveUpcomingQueueEntry(_:over:)` pairs.
    public static func moveSteps(
        fromOffsets source: IndexSet,
        toOffset destination: Int,
        in occurrences: [QueueReorderOccurrenceID]
    ) -> [(dragged: QueueReorderOccurrenceID, over: QueueReorderOccurrenceID)] {
        guard let first = source.first, let last = source.last,
              occurrences.indices.contains(first), occurrences.indices.contains(last),
              (0...occurrences.count).contains(destination) else { return [] }

        // Rows already touching the insertion slot stay put. Their two unselected neighbors
        // remain stable targets even while the player reorders the other selected rows.
        let touching = source.rangeView.first { $0.lowerBound <= destination && $0.upperBound >= destination }
        let left = (touching?.lowerBound ?? destination) - 1
        let right = touching?.upperBound ?? destination
        guard first < left || last > right else { return [] }

        let round = occurrences[first].roundOffset
        let affected = min(first, right)...max(last, left)
        guard round >= 0, occurrences[affected].allSatisfy({ $0.roundOffset == round }),
              Set(occurrences).count == occurrences.count else { return [] }

        var steps: [(dragged: QueueReorderOccurrenceID, over: QueueReorderOccurrenceID)] = []
        for index in source.reversed() where index < left {
            steps.append((occurrences[index], occurrences[left]))
        }
        for index in source where index > right {
            steps.append((occurrences[index], occurrences[right]))
        }
        return steps
    }

    /// Gapless and crossfade preparation only owns the first upcoming
    /// occurrence. Reordering later rows can keep that work intact; replacing
    /// the first occurrence must discard it without touching the current
    /// transport or its natural-end ticket.
    public static func shouldInvalidatePreparedSuccessor(
        before currentUpcoming: [QueueReorderOccurrenceID],
        after reorderedUpcoming: [QueueReorderOccurrenceID]
    ) -> Bool {
        currentUpcoming.first != reorderedUpcoming.first
    }
}
