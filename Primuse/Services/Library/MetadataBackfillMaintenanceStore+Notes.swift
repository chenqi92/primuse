import Foundation
import PrimuseKit

// 诊断记录与目录里 `songMaintenance` 那几列之间怎么换。

extension MetadataBackfillMaintenanceStore {
    /// 诊断种类:`MetadataBackfillItemState` 的先后 + 1(0 表示没有诊断)。
    static func noteKind(for state: MetadataBackfillItemState) -> UInt8 {
        UInt8((MetadataBackfillItemState.allCases.firstIndex(of: state) ?? 0) + 1)
    }

    static func noteKindMask(_ states: some Sequence<MetadataBackfillItemState>) -> UInt16 {
        states.reduce(0) { $0 | (1 << UInt16(noteKind(for: $1))) }
    }

    static func note(for record: MetadataBackfillDiagnosticRecord) -> LibraryCatalogMaintenanceNote {
        LibraryCatalogMaintenanceNote(
            kind: noteKind(for: record.state),
            detail: "\(record.attemptCount)\u{1F}\(record.reason)",
            lastAttemptAt: record.lastAttemptAt.timeIntervalSinceReferenceDate
        )
    }

    static func record(for note: LibraryCatalogMaintenanceNote) -> MetadataBackfillDiagnosticRecord {
        let states = MetadataBackfillItemState.allCases
        let index = Int(note.kind) - 1
        let state = states.indices.contains(index) ? states[index] : .pendingInspection
        let parts = note.detail.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
        let attemptCount = parts.first.flatMap { Int($0) } ?? 0
        let reason = parts.count > 1 ? String(parts[1]) : ""
        return MetadataBackfillDiagnosticRecord(
            state: state,
            reason: reason,
            attemptCount: attemptCount,
            lastAttemptAt: Date(timeIntervalSinceReferenceDate: note.lastAttemptAt ?? 0)
        )
    }
}

extension LibraryCatalogMaintenanceDelta {
    static func matchesKind(_ kind: UInt8, _ mask: UInt16) -> Bool {
        kind < 16 && mask & (1 << UInt16(kind)) != 0
    }
}

extension LibraryCatalogMaintenanceRow {
    var diagnostic: MetadataBackfillDiagnosticRecord? {
        note.map(MetadataBackfillMaintenanceStore.record(for:))
    }
}
