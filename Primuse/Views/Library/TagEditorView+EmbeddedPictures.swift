import Foundation
import PrimuseKit

/// Local-only fallback policy when embedded picture writeback in `TagEditorView`
/// is refused by a read-only or write-protected source, matching standard tag edits.
enum TagEditorEmbeddedPictureFallback {
    struct Resolution: Equatable, Sendable {
        let localCoverData: Data?
        let notice: String
    }

    static func resolve(
        error: any Error,
        stagedPictures: [String: Data],
        primaryPictureID: String?,
        explicitDisplayPicture: Data?
    ) -> Resolution? {
        guard MetadataWriteFailurePolicy.allowsLocalSave(error) else { return nil }
        let fallbackCover = explicitDisplayPicture
            ?? primaryPictureID.flatMap { stagedPictures[$0] }
            ?? stagedPictures.keys.sorted().first.flatMap { stagedPictures[$0] }
        let notice: String
        if case SourceFileMutationError.readOnly = error {
            notice = String(localized: "save_location_tags_read_only_source")
        } else {
            notice = MetadataWriteFailurePolicy.localSaveNotice
        }
        return Resolution(localCoverData: fallbackCover, notice: notice)
    }

    static func primaryPictureID(in pictures: [EmbeddedPictureArchive.Picture]) -> String? {
        (pictures.first(where: { $0.role == 3 }) ?? pictures.first)?.id
    }
}
