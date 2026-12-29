import Foundation

/// Controls when a newly configured source is allowed to become durable.
/// Credential-backed filesystem endpoints must be exercised by the directory
/// browser before an empty or unauthenticated source can enter the library.
/// Cloud drives start straight at their sign-in page and are kept the same
/// way: cancelling, a failed sign-in or leaving before choosing folders (or,
/// for Google Drive, files) leaves no source behind.
public enum SourceCreationPersistencePolicy {
    /// Host discovery only resolves a route. New network sources must also
    /// authenticate, either in the form or in their interactive sign-in flow.
    public static func requiresConnectionCheck(for type: MusicSourceType, isEditing: Bool) -> Bool {
        !isEditing && type.requiresHost
    }

    public enum CancellationDisposition: Equatable, Sendable {
        case discardUncommittedDraft
        case preservePersistedSource
    }

    public static func defersUntilValidatedDirectorySelection(
        for sourceType: MusicSourceType
    ) -> Bool {
        sourceType == .smb || sourceType == .webdav || sourceType == .infiniCloud || sourceType == .openList
            || sourceType.requiresOAuth
    }

    public static func canCommitDeferredCreation(
        for sourceType: MusicSourceType,
        connectionValidated: Bool,
        selectedDirectories: [String]
    ) -> Bool {
        guard defersUntilValidatedDirectorySelection(for: sourceType) else {
            return true
        }
        return connectionValidated && !selectedDirectories.isEmpty
    }

    public static func cancellationDisposition(
        wasPersistedBeforeFlow: Bool,
        wasCommittedDuringFlow: Bool
    ) -> CancellationDisposition {
        if !wasPersistedBeforeFlow && !wasCommittedDuringFlow {
            return .discardUncommittedDraft
        }
        return .preservePersistedSource
    }
}
