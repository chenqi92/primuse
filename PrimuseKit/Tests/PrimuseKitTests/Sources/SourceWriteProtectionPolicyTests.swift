import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source write protection policy")
struct SourceWriteProtectionPolicyTests {
    private typealias Policy = SourceWriteProtectionPolicy

    @Test("MusicSource.isReadOnly defaults to false and decodes legacy JSON without the field")
    func musicSourceReadOnlyCodableBackwardCompatibility() throws {
        let defaultSource = MusicSource(name: "NAS", type: .webdav, host: "nas.local")
        #expect(!defaultSource.isReadOnly)

        var readOnlySource = MusicSource(name: "Archive", type: .webdav, host: "nas.local", isReadOnly: true)
        #expect(readOnlySource.isReadOnly)
        let encoded = try JSONEncoder().encode(readOnlySource)
        let decoded = try JSONDecoder().decode(MusicSource.self, from: encoded)
        #expect(decoded.isReadOnly)

        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "isReadOnly")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let legacyDecoded = try JSONDecoder().decode(MusicSource.self, from: legacyData)
        #expect(!legacyDecoded.isReadOnly)

        readOnlySource.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 5006, useSsl: true)
        )
        let projected = readOnlySource.projectingPreferredConnectionForLegacy()
        #expect(projected.isReadOnly)
    }

    @Test("Read-only mode switch is offered for writable remote sources and omitted for local or read-only catalogues")
    func readOnlyModeToggleEligibility() {
        let offered: [MusicSourceType] = [
            .synology, .qnap, .webdav, .openList, .smb, .ftp, .sftp, .nfs, .s3,
            .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime,
            .infiniCloud, .pan115, .pan123, .pcloud,
            .jellyfin, .emby, .plex, .fnMusic, .audiobookshelf, .subsonic, .airsonic, .synologyAudioStation,
        ]
        for type in offered {
            #expect(Policy.supportsReadOnlyMode(for: type), "Expected read-only mode toggle for \(type.rawValue)")
        }

        let omitted: [MusicSourceType] = [
            .local, .appleMusicLibrary, .appleMusic, .upnp, .daoliyu, .songloft,
            .tingReader, .guangya, .navidrome, .gonic, .zspace, .ugreen, .fnos,
        ]
        for type in omitted {
            #expect(!Policy.supportsReadOnlyMode(for: type), "Did not expect read-only mode toggle for \(type.rawValue)")
        }
    }

    @Test("Read-only protection blocks embedded, sidecar, and deletion capabilities")
    func readOnlyProtectionOverridesCapabilities() {
        let writable = MusicSource(name: "DAV", type: .webdav, host: "dav.example", isReadOnly: false)
        let readOnly = MusicSource(name: "DAV", type: .webdav, host: "dav.example", isReadOnly: true)
        #expect(!Policy.isBlocked(writable))
        #expect(!Policy.isBlocked(nil))
        #expect(Policy.isBlocked(readOnly))

        #expect(Policy.effectiveWritebackCapability(sourceType: .webdav, isReadOnly: false, format: .flac) == .embedded)
        #expect(Policy.effectiveWritebackCapability(sourceType: .webdav, isReadOnly: true, format: .flac) == .localOnly)
        #expect(Policy.effectiveWritebackCapability(sourceType: .jellyfin, isReadOnly: false, format: .flac) == .serverAPI)
        #expect(Policy.effectiveWritebackCapability(sourceType: .jellyfin, isReadOnly: true, format: .flac) == .localOnly)

        #expect(Policy.allowsSidecarWriting(sourceType: .webdav, isReadOnly: false))
        #expect(!Policy.allowsSidecarWriting(sourceType: .webdav, isReadOnly: true))
        #expect(Policy.allowsFileDeletion(sourceType: .webdav, isReadOnly: false))
        #expect(!Policy.allowsFileDeletion(sourceType: .webdav, isReadOnly: true))
        #expect(Policy.allowsEmbeddedWrite(
            sourceType: .webdav, isReadOnly: false, format: .flac, isCueTrack: false, isStreamDescriptor: false
        ))
        #expect(!Policy.allowsEmbeddedWrite(
            sourceType: .webdav, isReadOnly: true, format: .flac, isCueTrack: false, isStreamDescriptor: false
        ))
    }

    @Test("Deletion policies and duplicate cleanup respect MusicSource.isReadOnly")
    func deletionPoliciesRespectReadOnly() {
        let writable = MusicSource(id: "w", name: "Writable", type: .webdav, host: "w.local", isReadOnly: false)
        let readOnly = MusicSource(id: "r", name: "ReadOnly", type: .webdav, host: "r.local", isReadOnly: true)
        let writableSong = Song(id: "sw", title: "A", fileFormat: .flac, filePath: "/a.flac", sourceID: "w")
        let readOnlySong = Song(id: "sr", title: "A", fileFormat: .flac, filePath: "/b.flac", sourceID: "r")

        #expect(SourceFileDeletionPolicy.shouldShowDeleteAction(forSource: writable))
        #expect(!SourceFileDeletionPolicy.shouldShowDeleteAction(forSource: readOnly))
        #expect(SourceFileDeletionPolicy.canDeleteSourceFile(of: writableSong, source: writable, isCollectionOnly: false))
        #expect(!SourceFileDeletionPolicy.canDeleteSourceFile(of: readOnlySong, source: readOnly, isCollectionOnly: false))

        let scope = DuplicateCleanupDeletionScope(sources: [writable, readOnly])
        #expect(scope.fileDeletingSourceIDs == ["w"])
        #expect(scope.canDeleteCopy(writableSong))
        #expect(!scope.canDeleteCopy(readOnlySong))
        #expect(scope.individualAction(for: readOnlySong, in: [writableSong, readOnlySong]) == .removeFromDevice)

        #expect(SongLocalRemovalPolicy.canDeleteRemoteFile(for: .webdav, isReadOnly: false))
        #expect(!SongLocalRemovalPolicy.canDeleteRemoteFile(for: .webdav, isReadOnly: true))
        #expect(SongLocalRemovalPolicy.reasonWithoutRemoteDeletion(for: .webdav, isReadOnly: true) == .sourceDoesNotSupportDeletion)
        #expect(SongLocalRemovalPolicy.reasonWithoutRemoteDeletion(for: .webdav, isReadOnly: false) == .userKeptRemoteFile)
    }

    @Test("Batch deletion failure policy never expands source-wide refusals into individual retries")
    func batchDeletionStopsSourceWideRefusal() {
        #expect(SourceBatchDeletionFailurePolicy.shouldRetryIndividually(
            batchCount: 50, aggregateErrorIndicatesMissing: false, aggregateErrorStopsSource: false
        ))
        #expect(!SourceBatchDeletionFailurePolicy.shouldRetryIndividually(
            batchCount: 50, aggregateErrorIndicatesMissing: false, aggregateErrorStopsSource: true
        ))
        #expect(!SourceBatchDeletionFailurePolicy.shouldRetryIndividually(
            batchCount: 1, aggregateErrorIndicatesMissing: false, aggregateErrorStopsSource: false
        ))
    }

    @Test("PendingTagWritebackSchedule caps automatic refused retries and skips read-only sources")
    func pendingTagWritebackScheduleBoundsRefusedRetries() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let twoDaysAgo = now.addingTimeInterval(-48 * 3600)

        // First automatic retry after 24h is allowed for permission refusal.
        #expect(PendingTagWritebackSchedule.isDue(
            lastAttemptAt: twoDaysAgo, refused: true, refusedAutomaticAttempts: 0,
            sourceIsReadOnly: false, sourceJustReachable: false, now: now
        ))
        // After reaching the cap, automatic retries stop forever.
        #expect(!PendingTagWritebackSchedule.isDue(
            lastAttemptAt: twoDaysAgo, refused: true,
            refusedAutomaticAttempts: PendingTagWritebackSchedule.maxRefusedAutomaticAttempts,
            sourceIsReadOnly: false, sourceJustReachable: true, now: now
        ))
        // Explicitly read-only source never schedules automatic retries even on attempt 0.
        #expect(!PendingTagWritebackSchedule.isDue(
            lastAttemptAt: nil, refused: false, refusedAutomaticAttempts: 0,
            sourceIsReadOnly: true, sourceJustReachable: true, now: now
        ))
        // Transient failures are not capped by refusedAutomaticAttempts.
        #expect(PendingTagWritebackSchedule.isDue(
            lastAttemptAt: twoDaysAgo, refused: false, refusedAutomaticAttempts: 5,
            sourceIsReadOnly: false, sourceJustReachable: false, now: now
        ))

        // Explicitly read-only refusal produces canRetry == false.
        let readOnlyRefusal = TagWritebackKeepPolicy.outcome(
            fields: [TagWritebackKeepPolicy.Field(isCover: false, result: .keptLocal)],
            sourceTakesWrites: true,
            refusedThisTime: true,
            refusalIsReadOnly: true
        )
        #expect(readOnlyRefusal == TagWritebackKeepPolicy.Outcome(isLocalOnly: true, missedWrite: true, canRetry: false))
    }

    @Test("GoogleDrivePersonalClientPolicy detects read-only OAuth scopes proactively")
    func googleDriveReadOnlyScopeDetection() {
        let readOnlyExtra = [GoogleDrivePickerPolicy.oauthScopeExtraKey: GoogleDrivePersonalClientPolicy.readOnlyScope]
        let readWriteExtra = [GoogleDrivePickerPolicy.oauthScopeExtraKey: GoogleDrivePersonalClientPolicy.readWriteScope]
        let fileScopeExtra = [GoogleDrivePickerPolicy.oauthScopeExtraKey: GoogleDrivePickerPolicy.fileScope]
        let mixedExtra = [
            GoogleDrivePickerPolicy.oauthScopeExtraKey:
                "\(GoogleDrivePersonalClientPolicy.readOnlyScope) \(GoogleDrivePersonalClientPolicy.readWriteScope)"
        ]

        #expect(GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .personalClient, tokenExtra: readOnlyExtra))
        #expect(GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .personalClient, tokenExtra: nil))
        #expect(!GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .personalClient, tokenExtra: readWriteExtra))
        #expect(!GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .personalClient, tokenExtra: mixedExtra))

        #expect(GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .legacyFullDrive, tokenExtra: readOnlyExtra))
        #expect(GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: nil, tokenExtra: readOnlyExtra))
        #expect(!GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: nil, tokenExtra: nil))
        #expect(!GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .pickedFiles, tokenExtra: fileScopeExtra))
        #expect(!GoogleDrivePersonalClientPolicy.isReadOnlyScope(storedAccessMode: .legacyFullDrive, tokenExtra: readWriteExtra))
    }

    @Test("SourceFormAdvancedSectionPolicy shows advanced section when read-only switch is offered")
    func advancedSectionVisibilityIncludesReadOnly() {
        #expect(SourceFormAdvancedSectionPolicy.isVisible(
            for: .webdav, usesVendorRemoteAccess: false, showsICloudSync: false, showsReadOnly: true
        ))
        #expect(!SourceFormAdvancedSectionPolicy.isVisible(
            for: .webdav, usesVendorRemoteAccess: false, showsICloudSync: false, showsReadOnly: false
        ))
    }
}
