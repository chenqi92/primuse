import Foundation
import PrimuseKit

/// 批量编辑里的扩展标签(目前是「情绪」，#616)。和单曲标签编辑同一套写法：写进文件时随这一首的写入走，
/// 只改扩展标签时只动文件里的这几项；音乐源不收这一项时只存在 Primuse。
extension BatchTagEditService {
    static func extendedTagEdits(from original: Song, to updated: Song) -> EmbeddedMetadataEdits.ExtendedTagEdits {
        var edits = EmbeddedMetadataEdits.ExtendedTagEdits()
        if original.mood != updated.mood { edits.mood = .set(updated.mood) }
        return edits
    }

    /// 只改了扩展标签时写这一首;还有标准标签或封面要写时返回 nil，走通常的写回(扩展标签随它一起写)。
    @MainActor
    static func writeExtendedOnly(
        _ original: Song,
        updated: Song,
        extended: EmbeddedMetadataEdits.ExtendedTagEdits,
        coverData: Data?,
        sourceManager: SourceManager
    ) async -> Written? {
        guard coverData == nil, extended.hasChanges,
              TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: false).isEmpty
        else { return nil }
        let mode = await sourceManager.tagMetadataPersistenceMode(for: original)
        let comment: EmbeddedLyricsEdit = switch extended.comment {
        case .keep: .keep
        case .set(let value): value.map { .set($0) } ?? .remove
        }
        do {
            guard mode == .embedded, await sourceManager.supportsEmbeddedTagWrite(for: original) else {
                // Navidrome 关联了 SMB、WebDAV 时写进那边的文件;曲库里这一行的大小、时间等服务器重新扫描后再更新。
                if mode == .serverAPI, try await EmbeddedExtendedTagScope.run(extended, operation: {
                    try await sourceManager.writeExtendedTagsViaLinkedStorage(comment: comment, for: original)
                }) {
                    return Written(song: updated, notice: nil, previousFileTags: nil)
                }
                // 只读源、服务器接口、旁路文件都不收这几项：存在 Primuse，补写也写不进去。
                return Written(
                    song: updated,
                    notice: String(localized: mode == .localOnly
                        ? "save_location_tags_read_only_source" : "save_location_extended_tags_unsupported"),
                    previousFileTags: nil,
                    isLocalOnly: true
                )
            }
            let rewritten: Song = try await EmbeddedExtendedTagScope.run(extended) {
                try await sourceManager.writeEmbeddedComment(comment, for: original)
            }
            var saved = updated
            saved.filePath = rewritten.filePath
            saved.fileSize = rewritten.fileSize
            saved.lastModified = rewritten.lastModified
            saved.revision = rewritten.revision
            return Written(song: saved, notice: nil, previousFileTags: nil)
        } catch {
            // 补写清单只重写文字标签，再写一次这几项得重新编辑：这一首存在 Primuse，不排补写。
            var kept = written(after: error, song: updated, coverChanged: false)
            kept.canRetry = false
            return kept
        }
    }

    /// What undo writes back for one song: the library row before the edit,
    /// with each changed field taken from the file itself when the write
    /// reported it. A row can lag its file (tags not read yet), and undo
    /// must restore the file, not the gap. 情绪按改前那一行写回：文件里的扩展标签不一定读得全。
    static func undoTarget(
        original: Song,
        updated: Song,
        fileBefore: EmbeddedMetadataVerification?
    ) -> Song {
        guard let before = fileBefore else { return original }
        var target = original
        let changed = TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: false)
        if changed.contains(.title), let title = before.title { target.title = title }
        if changed.contains(.artist) { target.artistName = before.artist }
        if changed.contains(.albumArtist) { target.albumArtistName = before.albumArtist }
        if changed.contains(.album) { target.albumTitle = before.albumTitle }
        if changed.contains(.genre) { target.genre = before.genre }
        if changed.contains(.year) {
            target.year = before.year
            target.releaseDateTag = before.releaseDateTag
        }
        if changed.contains(.trackNumber) { target.trackNumber = before.trackNumber }
        if changed.contains(.discNumber) { target.discNumber = before.discNumber }
        return target
    }
}
