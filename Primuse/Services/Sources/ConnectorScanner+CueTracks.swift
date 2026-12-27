import Foundation
import PrimuseKit

extension ConnectorScanner {
    struct CueListing {
        var tracks: [String: [CueTrackDescriptor]] = [:]
        var invalidDiscPaths: Set<String> = []
        /// 这一轮没读出来的 .cue，它们切的分轨沿用曲库里的。
        var sheets = UnreadCueSheets()
        /// 有没读到内容、下一轮值得再读的 .cue 或光盘镜像。
        var awaitsReread = false
    }

    /// 一个文件夹里的 .cue 和光盘镜像切出哪些分轨。
    func loadCueTracks(from siblings: [RemoteFileItem]) async throws -> CueListing {
        var result = CueListing()
        let regularSiblings = siblings.filter { !$0.isDirectory && !ScanSystemFolderPolicy.skipsFile(fileName: $0.name) }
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
                    guard let parsed = try await ISOAudioReader.sheet(fileName: cueItem.name, size: cueItem.size, read: { [self] offset, length in
                        try await self.fetchScanRange(path: cueItem.path, offset: offset, length: length)
                    }) else { continue }
                    let tagged = try await SACDMetadataXML.loading(
                        into: parsed, imageFileName: cueItem.name,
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
                    if Self.wasRefused(error) { refusedSheetCount += 1 }
                    continue
                }
            } else {
                let data: Data
                do {
                    data = try await cueSheetData(for: cueItem)
                } catch where Self.leavesSheetUnread(error, path: cueItem.path, sourceType: sourceType) {
                    result.sheets.unread.insert(cueItem.path)
                    result.awaitsReread = true
                    if Self.wasRefused(error) { refusedSheetCount += 1 }
                    continue
                }
                guard let parsed = CueSheetParser.parse(data: data) else {
                    plog("⚠️ CUE: unable to parse '\(cueItem.name)'")
                    result.sheets.broken.insert(cueItem.path)
                    continue
                }
                if let warning = parsed.scanWarning(path: cueItem.path, byteCount: data.count, listedSize: cueItem.size) { plog("⚠️ \(warning)") }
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
