import Foundation

/// Per-source write-protection policy ("Read-Only Mode") and bounded automatic
/// retry rules for refused metadata writebacks.
///
/// Read-only mode protects media files and metadata, including writes through
/// linked storage. Likes, ratings, listening history and playlists still sync.
public enum SourceWriteProtectionPolicy {
    /// Maximum number of automatic background retries after an initial write
    /// permission refusal before converging cleanly to local-only.
    public static let maxAutomaticRefusedRetries = 1

    /// Whether this source blocks file and metadata changes.
    public static func isBlocked(_ source: MusicSource?) -> Bool {
        source?.isReadOnly == true
    }

    /// Offer protection before a user links storage, even when the server
    /// has no native metadata write API.
    public static func supportsReadOnlyMode(for sourceType: MusicSourceType) -> Bool {
        guard sourceType != .local,
              sourceType != .appleMusicLibrary,
              sourceType != .appleMusic,
              !sourceType.isAwaitingPublicAPI else {
            return false
        }
        return sourceType.supportsSidecarWriting
            || sourceType.supportsFileDeletion
            || AudioMetadataWritebackPolicy.embeddedSourceTypes.contains(sourceType)
            || AudioMetadataWritebackPolicy.serverAPISourceTypes.contains(sourceType)
            || LinkedStoragePathMapper.supportedServerTypes.contains(sourceType)
    }

    /// Effective tag metadata writeback capability for a source, forcing
    /// `.localOnly` when read-only protection is enabled.
    public static func effectiveWritebackCapability(
        sourceType: MusicSourceType,
        isReadOnly: Bool,
        format: AudioFormat
    ) -> AudioMetadataWritebackCapability {
        guard !isReadOnly else { return .localOnly }
        return AudioMetadataWritebackPolicy.capability(sourceType: sourceType, format: format)
    }

    /// Whether sidecar file writes (covers, lyrics, NFO) are permitted.
    public static func allowsSidecarWriting(
        sourceType: MusicSourceType,
        isReadOnly: Bool
    ) -> Bool {
        !isReadOnly && sourceType.supportsSidecarWriting
    }

    /// Whether remote file/folder deletion is permitted.
    public static func allowsFileDeletion(
        sourceType: MusicSourceType,
        isReadOnly: Bool
    ) -> Bool {
        !isReadOnly && sourceType.supportsFileDeletion
    }

    /// Whether embedded audio-file rewriting (tags, cover, lyrics, comment,
    /// embedded pictures) is permitted for this song and source.
    public static func allowsEmbeddedWrite(
        sourceType: MusicSourceType,
        isReadOnly: Bool,
        format: AudioFormat,
        isCueTrack: Bool,
        isStreamDescriptor: Bool
    ) -> Bool {
        guard !isReadOnly else { return false }
        return EmbeddedLyricsCopyPolicy.canEmbed(
            sourceType: sourceType,
            format: format,
            isCueTrack: isCueTrack,
            isStreamDescriptor: isStreamDescriptor
        )
    }

    /// Whether an automatic background tag-writeback retry may still run.
    /// Explicitly read-only sources never retry automatically; permission-refused
    /// entries retry automatically at most `maxAutomaticRefusedRetries` time(s).
    public static func allowsAutomaticRetry(
        refused: Bool,
        refusedAutomaticAttempts: Int,
        sourceIsReadOnly: Bool
    ) -> Bool {
        guard !sourceIsReadOnly else { return false }
        guard refused else { return true }
        return refusedAutomaticAttempts < maxAutomaticRefusedRetries
    }
}
