import AVFoundation
import Foundation
import PrimuseKit
#if os(iOS)
import MediaPlayer
import UIKit
#endif

/// A file the user imported into Music.app, as the platform media library
/// reports it: `file://` from iTunesLibrary on macOS, `ipod-library://` from
/// MPMediaLibrary on iOS.
struct AppleMusicLocalFile: Sendable {
    let identity: AppleMusicImportedFile
    let assetURL: URL
    /// What the library database knows without opening the file.
    let libraryDetails: AppleMusicLocalFileDetails

    var persistentID: UInt64 { identity.persistentID }
}

/// Reads what MusicKit does not expose for imported files: their embedded
/// lyrics and their real audio properties.
enum AppleMusicLocalFileReader {
    /// A file that cannot be opened right now (an unmounted volume, a file
    /// Music.app is still copying) stays unprobed, so the next sync retries it.
    @concurrent
    static func probeDetails(of file: AppleMusicLocalFile) async -> AppleMusicLocalFileDetails {
        let fileExtension = file.assetURL.pathExtension
        let asset = AVURLAsset(url: file.assetURL)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let description = try? await track.load(.formatDescriptions).first,
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else { return file.libraryDetails }

        var probed = AppleMusicLocalFileDetails(isProbed: true)
        probed.fileFormat = AppleMusicLocalFileDetailsPolicy.format(
            codecID: basic.mFormatID,
            fileExtension: fileExtension
        )
        if basic.mSampleRate.isFinite, basic.mSampleRate > 0 {
            probed.sampleRate = Int(exactly: basic.mSampleRate.rounded())
        }
        probed.bitDepth = AppleMusicLocalFileDetailsPolicy.bitDepth(
            codecID: basic.mFormatID,
            bitsPerChannel: basic.mBitsPerChannel,
            formatFlags: basic.mFormatFlags
        )
        let dataRate = try? await track.load(.estimatedDataRate)
        let needsSampleBytes = !(dataRate.map { $0.isFinite && $0 > 0 } ?? false)
        let sampleDataLength = needsSampleBytes ? try? await track.load(.totalSampleDataLength) : nil
        let duration = needsSampleBytes
            ? (try? await asset.load(.duration)).map(CMTimeGetSeconds)
            : nil
        probed.bitRate = AppleMusicLocalFileDetailsPolicy.bitRate(
            estimatedDataRate: dataRate,
            codecID: basic.mFormatID,
            sampleRate: basic.mSampleRate,
            channels: basic.mChannelsPerFrame,
            bitsPerChannel: basic.mBitsPerChannel,
            sampleDataLength: sampleDataLength,
            duration: duration
        )
        return file.libraryDetails.overlaying(probed)
    }

    /// Embedded lyrics, including authored translations. On iOS the media
    /// database's own lyrics field is the fallback when the asset carries none
    /// that AVFoundation can see.
    @concurrent
    static func lyrics(of file: AppleMusicLocalFile) async -> [LyricLine]? {
        let metadata = file.assetURL.isFileURL
            ? await FileMetadataReader.read(from: file.assetURL)
            : await FileMetadataReader.readAssetMetadata(at: file.assetURL)
        // 导进「音乐」App 的文件:来源标签写 Apple Music,而不是笼统的内嵌歌词(#357)。
        if let lines = FileMetadataReader.parsedEmbeddedLyrics(from: metadata), !lines.isEmpty {
            return LyricsDocumentSource.appleMusic.stamped(lines)
        }
        #if os(iOS)
        // MPMediaQuery off the main thread queues behind every other media
        // library read (see `AppleMusicMediaLibraryGate`).
        let text = await AppleMusicMediaLibraryGate.run {
            mediaLibraryLyrics(persistentID: file.persistentID)
        }
        if let text {
            let lines = LyricsParser.parse(text)
            if !lines.isEmpty { return LyricsDocumentSource.appleMusic.stamped(lines) }
        }
        #endif
        return nil
    }

    /// 资料库里 MusicKit 没给封面的歌(多是导入「音乐」App 的文件, 没订阅的用户只有这种歌)
    /// 退到系统那份封面(#77): 先要媒体库条目自己的封面(只有 iOS 有 MPMediaLibrary),
    /// 再读文件里内嵌的封面(资产地址读得开时)。都没有返回 nil。
    @concurrent
    static func artworkData(
        persistentIDs: [UInt64],
        file: AppleMusicLocalFile?,
        maximumPixels: Int
    ) async -> Data? {
        #if os(iOS)
        if !persistentIDs.isEmpty {
            // 跟歌词一样排进媒体库的门, 不和列表冷启动的其它查询同时进去。
            let data = await AppleMusicMediaLibraryGate.run {
                mediaLibraryArtwork(persistentIDs: persistentIDs, maximumPixels: maximumPixels)
            }
            if let data { return data }
        }
        #endif
        guard let file else { return nil }
        let metadata = file.assetURL.isFileURL
            ? await FileMetadataReader.read(from: file.assetURL)
            : await FileMetadataReader.readAssetMetadata(at: file.assetURL)
        return embeddedArtwork(metadata.coverArtData)
    }

    /// 系统资产的图片值有时保留了标签里的图片描述。只接受紧跟短前缀、能完整解码的图片。
    static func embeddedArtwork(_ data: Data?) -> Data? {
        guard let data, !data.isEmpty else { return nil }
        let bytes = data.startIndex == 0 ? data : Data(data)
        if ArtworkImageCompatibility.isCompleteImage(bytes) { return bytes }
        guard let image = FileMetadataReader.normalizedEmbeddedImageData(bytes),
              image.count < bytes.count, ArtworkImageCompatibility.isCompleteImage(image) else { return nil }
        return image
    }

    /// 只读这条资料库记录明确指向的刮削封面。普通 songID 镜像可能是上次同步留下的旧图。
    static func scrapedArtwork(
        for row: PrimuseKit.Song?, songID: String, amID: String, store: MetadataAssetStore = .shared
    ) async -> Data? {
        guard let row, row.id == songID, row.sourceID == AppleMusicLibraryIdentity.sourceID,
              row.filePath == amID, StoredArtworkOrigin.resolve(row.coverArtFileName) == .scraped else { return nil }
        return await store.coverData(named: row.coverArtFileName)
    }

    #if os(iOS)
    private static func mediaLibraryArtwork(persistentIDs: [UInt64], maximumPixels: Int) -> Data? {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return nil }
        let side = CGFloat(max(maximumPixels, 1))
        for persistentID in persistentIDs {
            let query = MPMediaQuery.songs()
            query.addFilterPredicate(MPMediaPropertyPredicate(
                value: NSNumber(value: persistentID),
                forProperty: MPMediaItemPropertyPersistentID
            ))
            // 没有封面的条目这里是 nil, 或者给不出图; 换下一个候选 id。
            guard let artwork = query.items?.first?.artwork,
                  let image = artwork.image(at: CGSize(width: side, height: side)),
                  let data = image.jpegData(compressionQuality: 0.9),
                  !data.isEmpty else { continue }
            return data
        }
        return nil
    }

    private static func mediaLibraryLyrics(persistentID: UInt64) -> String? {
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return nil }
        let query = MPMediaQuery.songs()
        query.addFilterPredicate(MPMediaPropertyPredicate(
            value: NSNumber(value: persistentID),
            forProperty: MPMediaItemPropertyPersistentID
        ))
        let text = query.items?.first?.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }
    #endif
}

/// Probed details survive relaunches so a sync can show real formats at once
/// instead of reopening every imported file. Keyed by persistent ID; a file
/// replaced in Music.app gets a new ID and is probed again.
struct AppleMusicLocalFileDetailsStore {
    private let url: URL

    init(fileManager: FileManager = .default) {
        let directory = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("apple-music-local-files.json")
    }

    func load() -> [UInt64: AppleMusicLocalFileDetails] {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: AppleMusicLocalFileDetails].self, from: data)
        else { return [:] }
        var details: [UInt64: AppleMusicLocalFileDetails] = [:]
        for (key, value) in stored {
            if let persistentID = UInt64(key) { details[persistentID] = value }
        }
        return details
    }

    func save(_ details: [UInt64: AppleMusicLocalFileDetails]) {
        let stored = Dictionary(uniqueKeysWithValues: details.map { (String($0.key), $0.value) })
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
