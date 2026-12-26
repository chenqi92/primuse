import Foundation
import PrimuseKit

extension ConnectorScanner {
    enum CueLoadFailureDisposition: Sendable, Equatable {
        case rethrowCancellation
        case rethrowSourceWide
        case stopRemoteReadsQuota
        case isolateSingleFile
    }

    struct CueListing {
        var tracks: [String: [CueTrackDescriptor]] = [:]
        var invalidDiscPaths: Set<String> = []
        /// 这一轮没读出来的 .cue，它们切的分轨沿用曲库里的。
        var sheets = UnreadCueSheets()
        /// 有没读到内容、下一轮值得再读的 .cue 或光盘镜像。
        var awaitsReread = false
        var failedCueSheetPaths: Set<String> = []
        var skippedQuotaCueSheet = false

        var hasDeferredCueRead: Bool {
            awaitsReread || skippedQuotaCueSheet || !failedCueSheetPaths.isEmpty
        }
    }

    nonisolated static func classifyCueLoadFailure(
        _ error: any Error,
        sourceType: MusicSourceType? = nil
    ) -> CueLoadFailureDisposition {
        if error is CancellationError || Task.isCancelled || OperationCancellationPolicy.isCancellation(error) {
            return .rethrowCancellation
        }
        if stopsRemoteReads(error) {
            return .stopRemoteReadsQuota
        }
        if concernsOnlyOneFile(error, sourceType: sourceType) {
            return .isolateSingleFile
        }
        if let status = error as? RemoteDirectoryHTTPStatusError,
           [403, 404, 410].contains(status.statusCode) {
            return .isolateSingleFile
        }
        return .rethrowSourceWide
    }

    /// Generates NFC-normalized CUE song IDs for new rows while providing raw-byte
    /// and NFD-decomposed legacy candidate IDs so existing libraries and NFC↔NFD
    /// server migrations preserve `Song.id` without churn.
    nonisolated static func canonicalCueSongIDCandidates(
        sourceID: String,
        itemIdentity: String,
        cuePath: String,
        trackIdentityKey: String,
        hash: (String) -> String
    ) -> (nfcID: String, legacyFallbackIDs: [String]) {
        let nfcIdentity = itemIdentity.precomposedStringWithCanonicalMapping
        let nfcCuePath = cuePath.precomposedStringWithCanonicalMapping
        let nfcID = hash("\(sourceID):\(nfcIdentity)#cue:\(nfcCuePath)#track:\(trackIdentityKey)")

        var fallbacks: [String] = []
        let rawID = hash("\(sourceID):\(itemIdentity)#cue:\(cuePath)#track:\(trackIdentityKey)")
        if rawID != nfcID {
            fallbacks.append(rawID)
        }
        let nfdIdentity = itemIdentity.decomposedStringWithCanonicalMapping
        let nfdCuePath = cuePath.decomposedStringWithCanonicalMapping
        let nfdID = hash("\(sourceID):\(nfdIdentity)#cue:\(nfdCuePath)#track:\(trackIdentityKey)")
        if nfdID != nfcID && !fallbacks.contains(nfdID) {
            fallbacks.append(nfdID)
        }
        return (nfcID, fallbacks)
    }

    func loadCueTracks(from siblings: [RemoteFileItem]) async throws -> CueListing {
        var result = CueListing()
        let regularSiblings = siblings.filter {
            !$0.isDirectory && !ScanSystemFolderPolicy.skipsFile(fileName: $0.name)
        }
        let siblingNames = regularSiblings.map(\.name)
        var externalSheets: [ISOAlbumMetadataPolicy.Sidecar] = []
        let ordered = regularSiblings.filter {
            PrimuseConstants.supportedVirtualTrackExtensions.contains(Self.lowercasedExtension($0.name))
        }.sorted {
            Self.lowercasedExtension($0.name) < Self.lowercasedExtension($1.name)
        }
        result.sheets.listed = Set(ordered.map(\.path))
        for cueItem in ordered {
            try Task.checkCancellation()
            let cue: CueSheet
            if Self.lowercasedExtension(cueItem.name) == "iso" {
                do {
                    guard let parsed = try await ISOAudioReader.sheet(
                        fileName: cueItem.name,
                        size: cueItem.size,
                        read: { [self] offset, length in
                            try await self.fetchScanRange(path: cueItem.path, offset: offset, length: length)
                        }
                    ) else { continue }
                    let tagged = try await SACDMetadataXML.loading(
                        into: parsed,
                        imageFileName: cueItem.name,
                        files: regularSiblings.map { .init(name: $0.name, path: $0.path, size: $0.size) }
                    ) { [self] file, offset, length in
                        try await self.fetchScanRange(path: file.path, offset: offset, length: length)
                    }
                    cue = ISOAlbumMetadataPolicy.merging(tagged, imageFileName: cueItem.name, sidecars: externalSheets)
                } catch where ISOAudioReader.isDiscFormatError(error) {
                    result.invalidDiscPaths.insert(cueItem.path)
                    plog("Skipping ISO track scan for \(cueItem.path): \(error)")
                    continue
                } catch where Self.leavesSheetUnread(error, path: cueItem.path, sourceType: sourceType) {
                    result.invalidDiscPaths.insert(cueItem.path)
                    result.awaitsReread = true
                    if Self.stopsRemoteReads(error) { result.skippedQuotaCueSheet = true }
                    if Self.wasRefused(error) { refusedSheetCount += 1 }
                    continue
                }
            } else {
                let data: Data
                do {
                    data = try await cueSheetData(for: cueItem)
                } catch {
                    switch Self.classifyCueLoadFailure(error, sourceType: sourceType) {
                    case .rethrowCancellation:
                        throw CancellationError()
                    case .rethrowSourceWide:
                        throw error
                    case .stopRemoteReadsQuota:
                        result.sheets.unread.insert(cueItem.path)
                        result.awaitsReread = true
                        result.skippedQuotaCueSheet = true
                        continue
                    case .isolateSingleFile:
                        result.sheets.unread.insert(cueItem.path)
                        result.failedCueSheetPaths.insert(cueItem.path)
                        result.awaitsReread = true
                        if Self.wasRefused(error) { refusedSheetCount += 1 }
                        plog("⚠️ Skipping unreadable CUE '\(cueItem.name)'; continuing sibling scan: \(error.localizedDescription)")
                        continue
                    }
                }
                guard let parsed = CueSheetParser.parse(data: data) else {
                    plog("⚠️ CUE: unable to parse '\(cueItem.name)'")
                    result.sheets.broken.insert(cueItem.path)
                    continue
                }
                if let warning = parsed.scanWarning(path: cueItem.path, byteCount: data.count, listedSize: cueItem.size) {
                    plog("⚠️ \(warning)")
                }
                cue = parsed
                externalSheets.append(.init(name: cueItem.name, sheet: parsed))
            }
            for cueFile in cue.filesForScanning(sheetFileName: cueItem.name) {
                guard let match = cue.resolveAudioFileName(
                    for: cueFile, sheetFileName: cueItem.name, siblingFileNames: siblingNames
                ), let audioItem = regularSiblings.first(where: {
                    $0.name.caseInsensitiveCompare(match.fileName) == .orderedSame
                }), var format = AudioFormat.from(
                    fileExtension: Self.lowercasedExtension(audioItem.name)
                ) else {
                    plog("⚠️ CUE: '\(cueItem.name)' references missing file '\(cueFile.name)'")
                    continue
                }
                if match.usedFallback {
                    plog("💿 CUE: '\(cueItem.name)' matched '\(audioItem.name)' (declared '\(cueFile.name)')")
                }
                if Self.lowercasedExtension(audioItem.name) == "wav", await wavContainsDTS(audioItem) {
                    format = .dts
                }
                for track in cueFile.tracks where track.type == "AUDIO" && track.startTime != nil {
                    let identity = CueTrackIdentity(sheet: cue, track: track)
                    result.tracks[audioItem.path, default: []].append(CueTrackDescriptor(
                        cuePath: cueItem.path, usedFallback: match.usedFallback, cueName: cueItem.name,
                        albumTitle: identity.albumTitle, albumPerformer: identity.albumArtist,
                        genre: identity.genre, year: identity.year,
                        format: track.isoAudioTrack?.format ?? format, track: track
                    ))
                }
            }
        }
        return result
    }
}
