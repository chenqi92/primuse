import CloudKit
import Foundation
import PrimuseKit

extension LibrarySnapshotSync {
    struct SingletonCatalogApplyResult {
        let info: String
        let inlineBudgetLeft: Int
        let sourcesStagingURL: URL?
        let radioStagingURL: URL?

        var stagingURLs: [URL] {
            [sourcesStagingURL, radioStagingURL].compactMap { $0 }
        }
    }

    struct CredentialUploadMergeContext: Sendable {
        let local: CredentialBundle
        let localOwnsRelay: Bool
    }

    /// Fetches the singleton `LibrarySnapshot` record before uploading.
    /// Only `CKError.unknownItem` may fabricate a blank `CKRecord`; transient
    /// network/service errors fail closed so existing remote fields (sources,
    /// radio stations, opted-out rows, other devices' manifest entries) are
    /// never dropped.
    func fetchSingletonRecordForUpload(
        in database: any LibrarySnapshotUploadDatabase
    ) async -> Result<CKRecord, AppleTVTransferFailure> {
        do {
            return .success(try await database.fetchUploadRecord(recordID))
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let error as CKError where error.code == .unknownItem {
            return .success(CKRecord(recordType: recordType, recordID: recordID))
        } catch {
            if Self.isCancellation(error) { return .failure(.cancelled) }
            if let schemaFailure = Self.schemaFailure(error) { return .failure(schemaFailure) }
            plog("LibrarySnapshotSync: singleton fetch failed — \(error.localizedDescription)")
            return .failure(.cloudUploadFailed(detail: Self.diagnosticDetail(error)))
        }
    }

    /// Merges local sources, radio stations, and this device's manifest row onto
    /// `target` without blindly clearing `sourcesGz`/`sources`/`radioStationsGz`/`radioStations`
    /// when local files are missing or unreadable. Used both on initial upload and
    /// on `.serverRecordChanged` conflict retry so concurrent edits from other
    /// devices (e.g. tvOS `uploadSourcesOnly` / `uploadRadioStationsOnly`) survive.
    func applySingletonCatalogFields(
        to target: CKRecord,
        libraryKeys: [String],
        manifestEntry: LibrarySnapshotDeviceEntry,
        uploadsLibrary: Bool,
        fm: FileManager
    ) -> SingletonCatalogApplyResult {
        // Retire legacy singleton library fields (libraries now live per-device).
        for key in libraryKeys { target[key] = nil }

        let remoteSourcesData = sourcesSnapshotData(from: target, fm: fm)
        var inlineBudget = Self.inlineRecordBudget
        var srcInfo = "sources=skip"
        var sourcesStagingURL: URL?

        if let outgoingLocal = localSourcesData(including: []).flatMap({
            cloudOutgoingSourcesData($0, carryingRemote: remoteSourcesData)
        }) {
            let mergedPayload: Data
            if let remoteSourcesData,
               let merged = mergeCloudSourcesJSON(
                   localData: outgoingLocal,
                   incomingData: remoteSourcesData,
                   preserveLocalDeviceSources: false
               ) {
                mergedPayload = merged.data
            } else {
                mergedPayload = outgoingLocal
            }
            let previousSourcesGz = target["sourcesGz"]
            let previousSourcesAsset = target["sources"]
            target["sourcesGz"] = nil
            target["sources"] = nil
            let attached = attachSourcesSnapshot(
                target,
                rawData: mergedPayload,
                gzKey: "sourcesGz",
                assetKey: "sources",
                inlineLimit: inlineBudget
            )
            if target["sourcesGz"] == nil && target["sources"] == nil {
                // Attachment failed (over limit, invalid JSON, or staging write failed):
                // restore previous remote sources fields instead of wiping them on save.
                target["sourcesGz"] = previousSourcesGz
                target["sources"] = previousSourcesAsset
                srcInfo = "sources=attach-failed-kept-remote"
            } else {
                sourcesStagingURL = attached.stagingURL
                srcInfo = attached.info
                inlineBudget -= attached.inlineBytes
            }
        }

        var radioStagingURL: URL?
        if let radioData = validRadioStationsData(at: radioStationsURL) {
            let previousGz = target["radioStationsGz"]
            let previousAsset = target["radioStations"]
            target["radioStationsGz"] = nil
            target["radioStations"] = nil
            if let attachment = attachSnapshot(
                target,
                data: radioData,
                gzKey: "radioStationsGz",
                assetKey: "radioStations",
                inlineLimit: min(256_000, inlineBudget)
            ) {
                radioStagingURL = attachment.stagingURL
                srcInfo += "; \(attachment.info)"
                inlineBudget -= attachment.inlineBytes
            } else {
                // Staging failed: restore previous remote radio fields instead of wiping them.
                target["radioStationsGz"] = previousGz
                target["radioStations"] = previousAsset
                srcInfo += "; radioStations=stage-failed-kept-remote"
            }
        }

        let serverManifest = LibrarySnapshotDeviceManifestPolicy.decode(
            target[LibrarySnapshotDeviceManifestPolicy.manifestFieldKey] as? Data
        )
        let mergedManifest = uploadsLibrary
            ? LibrarySnapshotDeviceManifestPolicy.merging(server: serverManifest, upserting: manifestEntry)
            : LibrarySnapshotDeviceManifestPolicy.removing(deviceID: deviceID, from: serverManifest)
        target[LibrarySnapshotDeviceManifestPolicy.manifestFieldKey] =
            LibrarySnapshotDeviceManifestPolicy.encode(mergedManifest).map { $0 as CKRecordValue }
        target["modifiedAt"] = Date() as CKRecordValue

        return SingletonCatalogApplyResult(
            info: srcInfo,
            inlineBudgetLeft: inlineBudget,
            sourcesStagingURL: sourcesStagingURL,
            radioStagingURL: radioStagingURL
        )
    }

    /// Re-merges a credential upload against the conflict-winning `serverRecord`
    /// instead of overwriting concurrent updates (e.g. tvOS OAuth refresh or
    /// another device's relay endpoint).
    func rebasedCredentialUploadBundle(
        serverRecord: CKRecord,
        context: CredentialUploadMergeContext
    ) -> Result<CredentialBundle, AppleTVTransferFailure> {
        let serverBundle: CredentialBundle?
        if let encrypted = serverRecord.encryptedValues["credentials"] as? Data {
            guard let decoded = CredentialBundle.decode(encrypted) else {
                plog("LibrarySnapshotSync: credential upload conflict payload unavailable")
                return .failure(.credentialUploadFailed(
                    detail: PMString("send_to_tv_error_existing_credentials_invalid")
                ))
            }
            serverBundle = decoded
        } else {
            serverBundle = nil
        }
        return .success(CredentialBundlePolicy.mergingUpload(
            local: context.local,
            server: serverBundle,
            localOwnsRelay: context.localOwnsRelay
        ))
    }

    /// Clears per-account snapshot upload bookkeeping and staged files when the
    /// user signs out or switches iCloud accounts so the new account receives
    /// fresh uploads rather than matching the previous account's fingerprint.
    func resetForAccountChange() {
        let defaults = automaticUploadDefaults
        for key in Self.automaticUploadBookkeepingKeys {
            defaults.removeObject(forKey: key)
        }
        UserDefaults.standard.removeObject(forKey: Self.relayPublishedFromThisDeviceKey)
        try? FileManager.default.removeItem(at: keptUploadDirectory)
        removeTransferRecord()
        plog("LibrarySnapshotSync: cleared upload fingerprint, relay ownership, and pending upload staging for account change")
    }
}
