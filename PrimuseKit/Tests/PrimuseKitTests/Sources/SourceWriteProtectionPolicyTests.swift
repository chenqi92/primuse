import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source write protection policy")
struct SourceWriteProtectionPolicyTests {
    private typealias Policy = SourceWriteProtectionPolicy

    @Test("The read-only switch is off by default, and a source saved without it says nothing about it")
    func musicSourceReadOnlyCodableBackwardCompatibility() throws {
        let defaultSource = MusicSource(name: "NAS", type: .webdav, host: "nas.local")
        #expect(!defaultSource.isReadOnly)
        #expect(defaultSource.readOnlyMode == nil)

        var readOnlySource = MusicSource(name: "Archive", type: .webdav, host: "nas.local", readOnlyMode: true)
        #expect(readOnlySource.isReadOnly)
        let encoded = try JSONEncoder().encode(readOnlySource)
        let decoded = try JSONDecoder().decode(MusicSource.self, from: encoded)
        #expect(decoded.isReadOnly)

        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object.removeValue(forKey: "readOnlyMode") as? Bool == true)
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let legacyDecoded = try JSONDecoder().decode(MusicSource.self, from: legacyData)
        #expect(!legacyDecoded.isReadOnly)
        #expect(legacyDecoded.readOnlyMode == nil)

        readOnlySource.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 5006, useSsl: true)
        )
        let projected = readOnlySource.projectingPreferredConnectionForLegacy()
        #expect(projected.isReadOnly)
    }

    @Test("A copy from another device that leaves out the switch keeps what this device has")
    func syncedCopyWithoutTheSwitchKeepsIt() {
        var local = MusicSource(id: "s", name: "Harbour NAS", type: .googleDrive, readOnlyMode: true)
        local.googleDriveAccessMode = .personalClient
        var remote = local
        remote.name = "Harbour"
        remote.readOnlyMode = nil
        remote.googleDriveAccessMode = nil
        let fromOlderVersion = remote.keepingWhatItOmits(from: local)
        #expect(fromOlderVersion.isReadOnly)
        #expect(fromOlderVersion.googleDriveAccessMode == .personalClient)
        #expect(fromOlderVersion.name == "Harbour")

        remote.isReadOnly = false
        #expect(!remote.keepingWhatItOmits(from: local).isReadOnly)
        local.readOnlyMode = nil
        remote.isReadOnly = true
        #expect(remote.keepingWhatItOmits(from: local).isReadOnly)
    }

    @Test("Read-only mode switch is offered for writable remote sources and omitted for local or read-only catalogues")
    func readOnlyModeToggleEligibility() {
        let offered: [MusicSourceType] = [
            .synology, .qnap, .webdav, .openList, .smb, .ftp, .sftp, .nfs, .s3,
            .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime,
            .infiniCloud, .pan115, .pan123, .pcloud,
            .jellyfin, .emby, .plex, .fnMusic, .audiobookshelf, .subsonic, .navidrome, .airsonic, .synologyAudioStation,
        ]
        for type in offered {
            #expect(Policy.supportsReadOnlyMode(for: type), "Expected read-only mode toggle for \(type.rawValue)")
        }

        let omitted: [MusicSourceType] = [
            .local, .appleMusicLibrary, .appleMusic, .upnp, .daoliyu, .songloft,
            .tingReader, .guangya, .gonic, .zspace, .ugreen, .fnos,
        ]
        for type in omitted {
            #expect(!Policy.supportsReadOnlyMode(for: type), "Did not expect read-only mode toggle for \(type.rawValue)")
        }
    }

    @Test("New servers can protect future linked storage even with iCloud sync hidden")
    func linkedStorageReadOnlyMode() {
        for type in LinkedStoragePathMapper.supportedServerTypes {
            let showsReadOnly = Policy.supportsReadOnlyMode(for: type)
            #expect(showsReadOnly)
            #expect(SourceFormAdvancedSectionPolicy.isVisible(
                for: type, usesVendorRemoteAccess: false, showsICloudSync: false, showsReadOnly: showsReadOnly
            ))
        }
        #expect(Policy.effectiveWritebackCapability(sourceType: .navidrome, isReadOnly: false, format: .flac) == .localOnly)
        #expect(!Policy.allowsFileDeletion(sourceType: .navidrome, isReadOnly: false))
    }

    @Test("Read-only protection blocks embedded, sidecar, and deletion capabilities")
    func readOnlyProtectionOverridesCapabilities() {
        let writable = MusicSource(name: "DAV", type: .webdav, host: "dav.example", readOnlyMode: false)
        let readOnly = MusicSource(name: "DAV", type: .webdav, host: "dav.example", readOnlyMode: true)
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
        let writable = MusicSource(id: "w", name: "Writable", type: .webdav, host: "w.local", readOnlyMode: false)
        let readOnly = MusicSource(id: "r", name: "ReadOnly", type: .webdav, host: "r.local", readOnlyMode: true)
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
            batchCount: 50, aggregateErrorIndicatesMissing: false, aggregateErrorRefusesAll: false
        ))
        #expect(!SourceBatchDeletionFailurePolicy.shouldRetryIndividually(
            batchCount: 50, aggregateErrorIndicatesMissing: false, aggregateErrorRefusesAll: true
        ))
        #expect(!SourceBatchDeletionFailurePolicy.shouldRetryIndividually(
            batchCount: 1, aggregateErrorIndicatesMissing: false, aggregateErrorRefusesAll: false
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

        // A refused edit can still be written by hand once the permission is fixed.
        let refusal = TagWritebackKeepPolicy.outcome(
            fields: [TagWritebackKeepPolicy.Field(isCover: false, result: .keptLocal)],
            sourceTakesWrites: true,
            refusedThisTime: true
        )
        #expect(refusal == TagWritebackKeepPolicy.Outcome(isLocalOnly: true, missedWrite: true, canRetry: true))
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

        #expect(GoogleDrivePersonalClientPolicy.isKnownReadOnly(tokenExtra: readOnlyExtra))
        #expect(!GoogleDrivePersonalClientPolicy.isKnownReadOnly(tokenExtra: readWriteExtra))
        #expect(!GoogleDrivePersonalClientPolicy.isKnownReadOnly(tokenExtra: mixedExtra))
        #expect(!GoogleDrivePersonalClientPolicy.isKnownReadOnly(tokenExtra: fileScopeExtra))
        // A sign-in from before the scope was recorded says nothing; Google answers.
        #expect(!GoogleDrivePersonalClientPolicy.isKnownReadOnly(tokenExtra: nil))
        #expect(!GoogleDrivePersonalClientPolicy.isKnownReadOnly(tokenExtra: [:]))
    }

    @Test("Only Baidu's documented permission codes count as a refused write", arguments: [
        (20013, BaiduWriteRefusal.account), (31024, .account), (20020, .location), (42213, .location),
    ])
    func baiduDocumentedWriteRefusals(errno: Int, refusal: BaiduWriteRefusal) {
        #expect(BaiduAPIErrorPolicy.writeRefusal(errno: errno) == refusal)
    }

    @Test("Expired sign-ins, rate limits and missing files are not refused writes", arguments: [0, -6, -9, 111, 403, 31034, 31045])
    func baiduOtherErrorsAreNotWriteRefusals(errno: Int) {
        #expect(BaiduAPIErrorPolicy.writeRefusal(errno: errno) == nil)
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
