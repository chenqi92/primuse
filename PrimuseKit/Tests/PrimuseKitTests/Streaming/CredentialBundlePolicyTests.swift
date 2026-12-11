import Foundation
import Testing
@testable import PrimuseKit

@Suite("Credential bundle synchronization policy")
struct CredentialBundlePolicyTests {
    @Test("Empty authoritative bundle deletes the cloud singleton")
    func emptyBundleDeletesSnapshot() {
        #expect(CredentialBundlePolicy.writeAction(for: CredentialBundle()) == .deleteRecord)

        let relayOnly = CredentialBundle(
            relay: RelayEndpoint(host: "192.0.2.1", port: 8765, token: "relay")
        )
        #expect(CredentialBundlePolicy.writeAction(for: relayOnly) == .saveRecord)

        let entryOnly = CredentialBundle(entries: ["source": CredentialEntry(password: "secret")])
        #expect(CredentialBundlePolicy.writeAction(for: entryOnly) == .saveRecord)
    }

    @Test("Merge retains active TV-only entries and prunes missing sources")
    func mergeRetainsOnlyActiveSources() {
        let oldRelay = RelayEndpoint(host: "192.0.2.1", port: 9000, token: "old")
        let current = CredentialBundle(
            version: 1,
            entries: [
                "tv-only": CredentialEntry(password: "tv"),
                "shared": CredentialEntry(password: "old"),
                "deleted": CredentialEntry(password: "stale"),
            ],
            relay: oldRelay
        )
        let incoming = CredentialBundle(
            version: 2,
            entries: [
                "shared": CredentialEntry(password: "new"),
                "unknown": CredentialEntry(password: "discard"),
            ]
        )

        let result = CredentialBundlePolicy.merging(
            current: current,
            incoming: incoming,
            activeSourceIDs: ["tv-only", "shared"]
        )

        #expect(result.version == 2)
        #expect(result.entries["tv-only"]?.password == "tv")
        #expect(result.entries["shared"]?.password == "new")
        #expect(result.entries["deleted"] == nil)
        #expect(result.entries["unknown"] == nil)
        #expect(result.relay == oldRelay)
    }

    @Test("Pruning an unavailable cloud download never removes active local credentials")
    func localCredentialsSurviveCloudUnavailability() {
        let local = CredentialBundle(entries: [
            "active": CredentialEntry(password: "keep"),
            "deleted": CredentialEntry(password: "drop"),
        ])

        // A failed download is deliberately nil rather than an incoming empty
        // authority. The local source list can still safely remove only the
        // known-deleted entry.
        let result = CredentialBundlePolicy.merging(
            current: local,
            incoming: nil,
            activeSourceIDs: ["active"]
        )

        #expect(result.entries["active"]?.password == "keep")
        #expect(result.entries["deleted"] == nil)
    }

    @Test("Targeted source removal preserves unrelated credentials and relay")
    func targetedRemovalIsNarrow() {
        let relay = RelayEndpoint(host: "192.0.2.2", port: 9100, token: "relay")
        let original = CredentialBundle(
            entries: [
                "remove": CredentialEntry(password: "gone"),
                "keep": CredentialEntry(token: "token"),
            ],
            relay: relay
        )

        let result = CredentialBundlePolicy.removing(sourceID: "remove", from: original)

        #expect(result.entries["remove"] == nil)
        #expect(result.entries["keep"]?.token == "token")
        #expect(result.relay == relay)
    }

    @Test("An empty first result rebases against a concurrent credential addition")
    func lastRemovalPreservesConcurrentAddition() {
        let observed = CredentialBundle(entries: [
            "deleted": CredentialEntry(password: "old"),
        ])
        let firstResult = CredentialBundlePolicy.removing(
            sourceIDs: Set(observed.entries.keys),
            relayIfMatching: observed.relay,
            from: observed
        )
        #expect(CredentialBundlePolicy.writeAction(for: firstResult) == .deleteRecord)

        let conflictWinner = CredentialBundle(entries: [
            "deleted": CredentialEntry(password: "old"),
            "concurrent": CredentialEntry(token: "new"),
        ])
        let rebased = CredentialBundlePolicy.removing(
            sourceIDs: Set(observed.entries.keys),
            relayIfMatching: observed.relay,
            from: conflictWinner
        )

        #expect(rebased.entries["deleted"] == nil)
        #expect(rebased.entries["concurrent"]?.token == "new")
        #expect(CredentialBundlePolicy.writeAction(for: rebased) == .saveRecord)
    }

    @Test("Relay removal only applies to the value observed before the conflict")
    func relayRemovalIsCompareAndSwap() {
        let oldRelay = RelayEndpoint(host: "192.0.2.1", port: 9000, token: "old")
        let newRelay = RelayEndpoint(host: "192.0.2.2", port: 9001, token: "new")
        let conflictWinner = CredentialBundle(relay: newRelay)

        let rebased = CredentialBundlePolicy.removing(
            sourceIDs: [],
            relayIfMatching: oldRelay,
            from: conflictWinner
        )

        #expect(rebased.relay == newRelay)
    }

    @Test("OAuth refresh updates one source without erasing unrelated secrets")
    func oauthRefreshIsTargeted() {
        let relay = RelayEndpoint(host: "192.0.2.9", port: 9200, token: "relay")
        let original = CredentialBundle(
            entries: [
                "cloud": CredentialEntry(
                    username: "account",
                    password: "keep-password",
                    token: "old-access",
                    refreshToken: "old-refresh",
                    clientID: "client",
                    clientSecret: "secret",
                    extra: ["drive_id": "drive", "keep": "value"]
                ),
                "other": CredentialEntry(token: "untouched"),
            ],
            relay: relay
        )

        let result = CredentialBundlePolicy.refreshingOAuthCredential(
            sourceID: "cloud",
            credential: SourceCredential(
                token: "new-access",
                refreshToken: "new-refresh",
                clientID: "client",
                extra: ["drive_id": "drive"]
            ),
            in: original
        )

        #expect(result.entries["cloud"]?.token == "new-access")
        #expect(result.entries["cloud"]?.refreshToken == "new-refresh")
        #expect(result.entries["cloud"]?.password == "keep-password")
        #expect(result.entries["cloud"]?.clientSecret == "secret")
        #expect(result.entries["cloud"]?.extra["keep"] == "value")
        #expect(result.entries["other"]?.token == "untouched")
        #expect(result.relay == relay)
    }

    @Test("Missing rotated refresh token preserves the last durable token")
    func absentRefreshTokenDoesNotEraseExistingValue() {
        let original = CredentialBundle(entries: [
            "dropbox": CredentialEntry(
                token: "old-access",
                refreshToken: "durable-refresh"
            ),
        ])

        let result = CredentialBundlePolicy.refreshingOAuthCredential(
            sourceID: "dropbox",
            credential: SourceCredential(token: "new-access", refreshToken: "  "),
            in: original
        )

        #expect(result.entries["dropbox"]?.token == "new-access")
        #expect(result.entries["dropbox"]?.refreshToken == "durable-refresh")
    }
}

@Suite("Credential bundle upload merge")
struct CredentialBundleUploadMergeTests {
    @Test("Entries the uploader lacks or cannot read survive, its own readable fields win")
    func serverEntriesSurviveUpload() {
        let server = CredentialBundle(
            entries: [
                "mac-only": CredentialEntry(username: "mac", password: "mac-pass"),
                "shared": CredentialEntry(username: "old", password: "old-pass", token: "server-token"),
            ],
            relay: RelayEndpoint(host: "192.0.2.1", port: 8765, token: "phone-relay")
        )
        let local = CredentialBundle(
            entries: [
                "shared": CredentialEntry(username: "new", password: "new-pass"),
                "ipad-only": CredentialEntry(password: "ipad-pass"),
            ]
        )
        let merged = CredentialBundlePolicy.mergingUpload(local: local, server: server, localOwnsRelay: false)
        #expect(merged.entries["mac-only"]?.password == "mac-pass")
        #expect(merged.entries["ipad-only"]?.password == "ipad-pass")
        #expect(merged.entries["shared"]?.username == "new")
        #expect(merged.entries["shared"]?.password == "new-pass")
        #expect(merged.entries["shared"]?.token == "server-token", "a field the uploader could not read keeps the server value")
        #expect(merged.relay == server.relay, "a device without its own relay never removes the phone's relay")
    }

    @Test("Only the device that published the relay can withdraw it")
    func relayOwnershipDecidesWithdrawal() {
        let server = CredentialBundle(relay: RelayEndpoint(host: "192.0.2.1", port: 8765, token: "phone-relay"))
        let withdrawn = CredentialBundlePolicy.mergingUpload(local: CredentialBundle(), server: server, localOwnsRelay: true)
        #expect(withdrawn.relay == nil)
        let replaced = CredentialBundlePolicy.mergingUpload(
            local: CredentialBundle(relay: RelayEndpoint(host: "192.0.2.9", port: 1, token: "new")),
            server: server,
            localOwnsRelay: true
        )
        #expect(replaced.relay?.token == "new")
        #expect(CredentialBundlePolicy.mergingUpload(local: CredentialBundle(), server: nil, localOwnsRelay: false) == CredentialBundle())
    }
}

@Suite("Apple TV cloud snapshot install decision")
struct TVCloudSnapshotInstallPolicyTests {
    typealias Policy = TVCloudSnapshotInstallPolicy
    let earlier = Date(timeIntervalSince1970: 1_000)
    let later = Date(timeIntervalSince1970: 2_000)

    @Test("An unchanged cloud record is not reinstalled")
    func unchangedRecordSkips() {
        #expect(Policy.disposition(cloudChangeTag: "t1", installedChangeTag: "t1", cloudModifiedAt: later, lastLANInstallAt: nil) == .alreadyInstalled)
        #expect(Policy.disposition(cloudChangeTag: "t2", installedChangeTag: "t1", cloudModifiedAt: later, lastLANInstallAt: nil) == .install)
        #expect(Policy.disposition(cloudChangeTag: nil, installedChangeTag: nil, cloudModifiedAt: nil, lastLANInstallAt: nil) == .install)
    }

    @Test("A LAN transfer newer than the cloud record keeps the TV's library")
    func newerLANTransferWins() {
        #expect(Policy.disposition(cloudChangeTag: "t2", installedChangeTag: "t1", cloudModifiedAt: earlier, lastLANInstallAt: later) == .olderThanLANTransfer)
        #expect(Policy.disposition(cloudChangeTag: "t2", installedChangeTag: "t1", cloudModifiedAt: later, lastLANInstallAt: earlier) == .install)
    }
}

@Suite("Apple TV OAuth playback credential recovery")
struct CloudPlaybackCredentialRecoveryPolicyTests {
    @Test("Only OAuth sources pull synced credentials on authFailed or missingCredential")
    func pullEligibilityBySourceTypeAndError() {
        for type in [MusicSourceType.pan115, .oneDrive, .baiduPan, .aliyunDrive] {
            #expect(CloudPlaybackCredentialRecoveryPolicy.shouldPullSyncedCredentials(for: .authFailed, sourceType: type))
            #expect(CloudPlaybackCredentialRecoveryPolicy.shouldPullSyncedCredentials(for: .missingCredential, sourceType: type))
            #expect(!CloudPlaybackCredentialRecoveryPolicy.shouldPullSyncedCredentials(for: .badServerResponse(500), sourceType: type))
        }
        for type in [MusicSourceType.synology, .subsonic, .webdav, .smb] {
            #expect(!CloudPlaybackCredentialRecoveryPolicy.shouldPullSyncedCredentials(for: .authFailed, sourceType: type))
            #expect(!CloudPlaybackCredentialRecoveryPolicy.shouldPullSyncedCredentials(for: .missingCredential, sourceType: type))
        }
    }

    @Test("Auth failure retries only when the pulled bundle brings a newer token or refresh token")
    func retryRequiresRotatedOrPopulatedOAuthMaterial() {
        let stale = SourceCredential(token: "old-at", refreshToken: "old-rt")
        #expect(!CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
            for: .authFailed, previous: stale, refreshed: stale
        ))
        #expect(!CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
            for: .authFailed, previous: stale, refreshed: SourceCredential()
        ))
        #expect(CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
            for: .authFailed, previous: stale, refreshed: SourceCredential(token: "old-at", refreshToken: "new-rt")
        ))
        #expect(CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
            for: .authFailed, previous: stale, refreshed: SourceCredential(token: "new-at", refreshToken: "old-rt")
        ))
        #expect(CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
            for: .missingCredential, previous: nil, refreshed: SourceCredential(refreshToken: "115-rt-only")
        ))
        #expect(!CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
            for: .missingCredential, previous: nil, refreshed: SourceCredential()
        ))
    }

    @Test("Upserting one source keeps other entries and the relay")
    func upsertReplacesOnlyTheChangedSource() {
        let relay = RelayEndpoint(host: "192.0.2.1", port: 8765, token: "relay")
        let current = CredentialBundle(
            version: 3,
            entries: [
                "cloud": CredentialEntry(token: "old-access", refreshToken: "old-refresh", extra: ["drive_id": "d"]),
                "nas": CredentialEntry(username: "u", password: "p"),
            ],
            relay: relay
        )
        let fresh = CredentialEntry(token: "new-access", refreshToken: "new-refresh", clientID: "cid")
        let updated = CredentialBundlePolicy.upserting(sourceID: "cloud", entry: fresh, in: current)
        #expect(updated.entries["cloud"] == fresh)
        #expect(updated.entries["nas"] == current.entries["nas"])
        #expect(updated.relay == relay)
        #expect(updated.version == 3)

        let added = CredentialBundlePolicy.upserting(sourceID: "new", entry: CredentialEntry(password: "x"), in: current)
        #expect(added.entries.count == 3)
    }

    @Test("Upserting an empty entry removes only that source")
    func upsertEmptyRemovesEntry() {
        let current = CredentialBundle(entries: [
            "guest": CredentialEntry(password: "old"),
            "other": CredentialEntry(password: "keep"),
        ])
        let cleared = CredentialBundlePolicy.upserting(sourceID: "guest", entry: CredentialEntry(username: "only-name"), in: current)
        #expect(cleared.entries["guest"] == nil)
        #expect(cleared.entries["other"]?.password == "keep")
        let removed = CredentialBundlePolicy.upserting(sourceID: "guest", entry: nil, in: current)
        #expect(removed == cleared)
        let untouched = CredentialBundlePolicy.upserting(sourceID: "absent", entry: nil, in: current)
        #expect(untouched == current)
    }

    @Test("Pushing a changed credential respects sync switches and source state")
    func pushPolicyGates() {
        let cloud = MusicSource(name: "Drive", type: .pan115)
        #expect(CredentialBundlePushPolicy.shouldPush(
            source: cloud, credentialsSyncEnabled: true, optedOut: false, isTestProcess: false
        ))
        #expect(!CredentialBundlePushPolicy.shouldPush(
            source: cloud, credentialsSyncEnabled: false, optedOut: false, isTestProcess: false
        ))
        #expect(!CredentialBundlePushPolicy.shouldPush(
            source: cloud, credentialsSyncEnabled: true, optedOut: true, isTestProcess: false
        ))
        #expect(!CredentialBundlePushPolicy.shouldPush(
            source: cloud, credentialsSyncEnabled: true, optedOut: false, isTestProcess: true
        ))
        #expect(!CredentialBundlePushPolicy.shouldPush(
            source: nil, credentialsSyncEnabled: true, optedOut: false, isTestProcess: false
        ))
        var deleted = cloud
        deleted.isDeleted = true
        #expect(!CredentialBundlePushPolicy.shouldPush(
            source: deleted, credentialsSyncEnabled: true, optedOut: false, isTestProcess: false
        ))
        let local = MusicSource(name: "Local", type: .local)
        #expect(!CredentialBundlePushPolicy.shouldPush(
            source: local, credentialsSyncEnabled: true, optedOut: false, isTestProcess: false
        ))
    }

    @Test("Frozen CloudKit credential snapshots older than a LAN transfer cannot overwrite paired credentials")
    func credentialDispositionProtectsNewerLANTransfer() {
        let lanAt = Date(timeIntervalSince1970: 2_000)
        let olderCloudAt = Date(timeIntervalSince1970: 1_500)
        let newerCloudAt = Date(timeIntervalSince1970: 2_500)

        #expect(TVCloudSnapshotInstallPolicy.credentialDisposition(
            cloudChangeTag: "tag-old",
            installedChangeTag: nil,
            cloudModifiedAt: olderCloudAt,
            lastLANCredentialInstallAt: lanAt
        ) == .olderThanLANTransfer)

        #expect(TVCloudSnapshotInstallPolicy.credentialDisposition(
            cloudChangeTag: "tag-missing-date",
            installedChangeTag: nil,
            cloudModifiedAt: nil,
            lastLANCredentialInstallAt: lanAt
        ) == .olderThanLANTransfer)

        #expect(TVCloudSnapshotInstallPolicy.credentialDisposition(
            cloudChangeTag: "tag-new",
            installedChangeTag: "tag-old",
            cloudModifiedAt: newerCloudAt,
            lastLANCredentialInstallAt: lanAt
        ) == .install)

        #expect(TVCloudSnapshotInstallPolicy.credentialDisposition(
            cloudChangeTag: "tag-same",
            installedChangeTag: "tag-same",
            cloudModifiedAt: newerCloudAt,
            lastLANCredentialInstallAt: lanAt
        ) == .alreadyInstalled)
    }
}
