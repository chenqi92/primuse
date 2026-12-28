import Foundation
import GRDB

extension LibraryCatalog {
    /// Computes the aggregate playback duration (seconds) for an ordered list of song IDs
    /// using chunked SQL sums without materializing `[Song]`.
    public func totalDuration(songIDs: [String]) throws -> Double {
        guard !songIDs.isEmpty else { return 0 }
        return try reader.read { db in
            var total: Double = 0
            let chunkSize = 400
            var index = 0
            while index < songIDs.count {
                let end = min(index + chunkSize, songIDs.count)
                let slice = Array(songIDs[index..<end])
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let sql = "SELECT total(durationKey) FROM song WHERE id IN (\(placeholders))"
                let sum = try Double.fetchOne(db, sql: sql, arguments: StatementArguments(slice)) ?? 0
                if sum.isFinite, sum > 0 { total += sum }
                index = end
            }
            return total
        }
    }
}
