import Foundation
import GRDB

/// Per-source persistent insert watermark for automatic new-song downloads.
///
/// Tracks SQLite's monotonic `song.rowid` high-water mark scoped to a catalog
/// `epoch`. Any catalog recreation, re-import, or corruption rebuild changes
/// `epoch` so callers re-baseline instead of backfilling existing songs.
public struct LibraryCatalogSourceInsertWatermark: Codable, Sendable, Equatable {
    public let epoch: String
    public let lastRowid: Int64

    public init(epoch: String, lastRowid: Int64) {
        self.epoch = epoch
        self.lastRowid = lastRowid
    }
}

/// A bounded page of newly inserted playable music rows for one source.
public struct LibraryCatalogInsertedMusicPage: Sendable, Equatable {
    // crash-pattern: allow song-id-collection-property 由 SQL LIMIT 与 LibraryScale.maxMaterializedRows 双重限制，自动下载每页最多 20 条。
    public let songIDs: [String]
    public let nextWatermark: LibraryCatalogSourceInsertWatermark
    public let hasMore: Bool
}

extension LibraryCatalog {
    /// Current global `song.rowid` high-water mark for establishing an opt-in
    /// baseline. Returns `nil` while a bulk import is actively running.
    public func sourceInsertWatermark() throws -> LibraryCatalogSourceInsertWatermark? {
        let stamp = fileStamp()
        return try reader.read { db in
            guard let epoch = try Self.sourceInsertEpoch(fileStamp: stamp, in: db) else {
                return nil
            }
            let highWater = try Self.songRowidHighWater(in: db)
            return LibraryCatalogSourceInsertWatermark(epoch: epoch, lastRowid: highWater)
        }
    }

    /// Reads at most `limit` newly inserted playable music songs for `sourceID`
    /// with `song.rowid > watermark.lastRowid`.
    ///
    /// Returns `nil` if the catalog epoch changed or rowids were reset, signaling
    /// the caller to re-baseline rather than backfill.
    ///
    /// Existing-row metadata updates, re-scans, and ID renames keep their
    /// original `rowid` in place and are never returned here.
    public func newlyInsertedMusicIDs(
        sourceID: String,
        after watermark: LibraryCatalogSourceInsertWatermark,
        limit: Int
    ) throws -> LibraryCatalogInsertedMusicPage? {
        let stamp = fileStamp()
        let admitted = LibraryScaleGuard.admitMaterialization(
            count: min(max(1, limit), LibraryScale.maxMaterializedRows)
        )
        return try reader.read { db in
            guard let epoch = try Self.sourceInsertEpoch(fileStamp: stamp, in: db),
                  epoch == watermark.epoch else {
                return nil
            }
            let highWater = try Self.songRowidHighWater(in: db)
            guard highWater >= watermark.lastRowid else { return nil }
            if highWater == watermark.lastRowid {
                return LibraryCatalogInsertedMusicPage(
                    songIDs: [],
                    nextWatermark: watermark,
                    hasMore: false
                )
            }
            guard let sourceKey = try Int64.fetchOne(
                db,
                sql: "SELECT key FROM source WHERE id = ?",
                arguments: [sourceID]
            ) else {
                return LibraryCatalogInsertedMusicPage(
                    songIDs: [],
                    nextWatermark: LibraryCatalogSourceInsertWatermark(epoch: epoch, lastRowid: highWater),
                    hasMore: false
                )
            }

            // Unary `+song.kind` keeps the query planner on `song_source(sourceKey, rowid)`.
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT song.rowid, song.id FROM song
                    WHERE song.sourceKey = ? AND song.rowid > ?
                      AND +song.kind = \(LibraryCatalogContentKind.music.rawValue)
                      AND (song.flags & \(LibraryCatalogSongFlags.playable)) != 0
                    ORDER BY song.rowid
                    LIMIT ?
                    """,
                arguments: [sourceKey, watermark.lastRowid, admitted + 1]
            )

            var songIDs: [String] = []
            songIDs.reserveCapacity(min(admitted, 64))
            var lastKeptRowid = watermark.lastRowid
            var hasMore = false
            while let row = try rows.next() {
                if songIDs.count >= admitted {
                    hasMore = true
                    break
                }
                lastKeptRowid = row[0]
                songIDs.append(row[1])
            }

            let nextRowid = hasMore ? lastKeptRowid : highWater
            return LibraryCatalogInsertedMusicPage(
                songIDs: songIDs,
                nextWatermark: LibraryCatalogSourceInsertWatermark(epoch: epoch, lastRowid: nextRowid),
                hasMore: hasMore
            )
        }
    }

    private static func songRowidHighWater(in db: Database) throws -> Int64 {
        let maxRowid = try Int64.fetchOne(db, sql: "SELECT max(rowid) FROM song") ?? 0
        let sequence = (try? Int64.fetchOne(
            db,
            sql: "SELECT seq FROM sqlite_sequence WHERE name = 'song'"
        )) ?? 0
        return max(maxRowid, sequence)
    }

    private static func sourceInsertEpoch(fileStamp: String, in db: Database) throws -> String? {
        let importState = try metaValue(MetaKey.importState, in: db)
        guard importState != "running" else { return nil }
        let revision = try metaValue(MetaKey.importStoreRevision, in: db) ?? ""
        let count = try metaValue(MetaKey.importedCount, in: db) ?? ""
        let rebuiltAt = try metaValue(MetaKey.rebuiltAfterCorruptionAt, in: db) ?? ""
        return "\(fileStamp)|\(importState ?? "direct")|\(revision)|\(count)|\(rebuiltAt)"
    }
}
