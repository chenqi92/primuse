import Foundation
import PrimuseKit

extension LocalImportService {
    /// 导入是一个目录一个目录走下来的, 所以带语言后缀的字幕索引、文件名和 CUE 只按"当前目录"
    /// 读一次。让每个文件各列一次目录, 大文件夹的开销就是平方级的。
    struct LanguageTaggedSidecarCache {
        private var directoryPath: String?
        private var cached = LanguageTaggedLyricsIndex(fileNames: [])
        /// 去掉扩展名的文件名(NFC、小写)→ 叫这个名字的文件。
        private var fileNamesByStem: [String: [String]] = [:]
        private var cueDirectoryPath: String?
        private var cachedSiblingNames: [String] = []
        private var cachedCueSheets: [(url: URL, sheet: CueSheet)] = []

        mutating func index(for directory: URL) -> LanguageTaggedLyricsIndex {
            let path = directory.standardizedFileURL.path
            guard directoryPath != path else { return cached }
            directoryPath = path
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            cached = LanguageTaggedLyricsIndex(fileNames: names)
            fileNamesByStem = Dictionary(grouping: names) { Self.stemKey(($0 as NSString).deletingPathExtension) }
            return cached
        }

        /// 和音频同名、只是大小写或 Unicode 写法不同的文件(Song.LRC、分解写法的「が」)。按给定扩展名的顺序找。
        mutating func sidecar(for audioURL: URL, extensions: [String]) -> URL? {
            let directory = audioURL.deletingLastPathComponent()
            _ = index(for: directory)
            let names = fileNamesByStem[Self.stemKey(audioURL.deletingPathExtension().lastPathComponent)] ?? []
            for ext in extensions {
                if let name = names.first(where: {
                    ($0 as NSString).pathExtension.lowercased() == ext && $0 != audioURL.lastPathComponent
                        && !EmbeddedMediaTrackInventory.isStemFileName($0)
                }) { return directory.appendingPathComponent(name) }
            }
            return nil
        }

        private static func stemKey(_ stem: String) -> String {
            stem.precomposedStringWithCanonicalMapping.lowercased()
        }

        mutating func cueSheets(in directory: URL) -> (siblingNames: [String], sheets: [(url: URL, sheet: CueSheet)]) {
            let path = directory.standardizedFileURL.path
            guard cueDirectoryPath != path else { return (cachedSiblingNames, cachedCueSheets) }
            cueDirectoryPath = path
            let siblings = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]
            )) ?? []
            cachedSiblingNames = siblings.compactMap {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? $0.lastPathComponent : nil
            }
            cachedCueSheets = siblings.compactMap { cueURL in
                guard cueURL.pathExtension.caseInsensitiveCompare("cue") == .orderedSame,
                      let size = try? cueURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1024 * 1024,
                      let data = try? Data(contentsOf: cueURL), let sheet = CueSheetParser.parse(data: data) else { return nil }
                return (cueURL, sheet)
            }
            return (cachedSiblingNames, cachedCueSheets)
        }
    }

    /// 把音频同目录的歌词/封面 sidecar 一并带进沙箱 —— 否则导入后
    /// SidecarMetadataLoader 在沙箱里按名找不到, 歌词/封面/MV 全丢。复用它的查找
    /// 规则(同名 .lrc; 同名 MV; 同名 / `<曲名>-cover` / 目录级 cover.jpg 三档封面)定位
    /// 源文件, 统一改名成目标音频的 base(歌词→`<base>.lrc`, 封面→
    /// `<base>-cover.<原扩展>`, MV→`<base>.<原扩展>`), 这样即便音频重名被追加了序号 sidecar 仍能命中。
    static func copySidecarsAtomically(
        forAudio srcURL: URL,
        audioDest: URL,
        transaction: LocalImportFileTransaction,
        taggedSidecars: inout LanguageTaggedSidecarCache
    ) -> [LocalImportFileTransaction.CommittedFile] {
        let fm = FileManager.default
        let destDir = audioDest.deletingLastPathComponent()
        let destBase = audioDest.deletingPathExtension().lastPathComponent
        var copied: [LocalImportFileTransaction.CommittedFile] = []

        func importSidecar(_ source: URL, destinationName: String) {
            let destination = destDir.appendingPathComponent(destinationName)
            guard !fm.fileExists(atPath: destination.path) else { return }
            switch coordinatedStageCopy(
                from: source,
                transaction: transaction,
                options: [],
                fallbackReason: .copyFailed,
                itemOrdinal: -1
            ) {
            case .success(let staged):
                do {
                    copied.append(try transaction.commit(
                        staged,
                        suggestedFileName: destinationName
                    ))
                } catch {
                    transaction.discard(staged)
                    plog("⚠️ LocalImport: sidecar commit failed for \(source.lastPathComponent): \(error.localizedDescription)")
                }
            case .failure(let failure):
                plog("⚠️ LocalImport: sidecar copy failed for \(failure.fileName): \(failure.detail ?? failure.reason.rawValue)")
            }
        }

        let sourceDirectory = srcURL.deletingLastPathComponent()
        let sourceBase = srcURL.deletingPathExtension().lastPathComponent
        let index = taggedSidecars.index(for: sourceDirectory)
        if let lyrics = SidecarMetadataLoader.findLyrics(for: srcURL)
            ?? taggedSidecars.sidecar(for: srcURL, extensions: PrimuseConstants.readableLyricsExtensions)
            ?? SidecarMetadataLoader.findLanguageTaggedLyrics(for: srcURL, index: index) {
            // Preserve language suffixes when a duplicate audio name is renamed during import.
            let suffix = lyrics.lastPathComponent.dropFirst(sourceBase.count)
            importSidecar(lyrics, destinationName: destBase + suffix)
            if let name = index.translationTrack(forPrimary: lyrics.lastPathComponent, baseName: sourceBase) {
                importSidecar(sourceDirectory.appendingPathComponent(name),
                            destinationName: destBase + name.dropFirst(sourceBase.count))
            }
        }
        if let cover = SidecarMetadataLoader.findCoverArt(for: srcURL) {
            importSidecar(cover, destinationName: "\(destBase)-cover.\(cover.pathExtension)")
        }
        if let mv = SidecarMetadataLoader.findMusicVideo(for: srcURL)
            ?? taggedSidecars.sidecar(for: srcURL, extensions: PrimuseConstants.supportedMusicVideoExtensions) {
            importSidecar(mv, destinationName: "\(destBase).\(mv.pathExtension)")
        }
        guard srcURL.lastPathComponent == audioDest.lastPathComponent else { return copied }
        let cueSnapshot = taggedSidecars.cueSheets(in: sourceDirectory)
        for (cueURL, cue) in cueSnapshot.sheets {
            guard cue.filesForScanning(sheetFileName: cueURL.lastPathComponent).contains(where: {
                cue.resolveAudioFileName(
                    for: $0, sheetFileName: cueURL.lastPathComponent, siblingFileNames: cueSnapshot.siblingNames
                )?.fileName.caseInsensitiveCompare(srcURL.lastPathComponent) == .orderedSame
            }) else { continue }
            importSidecar(cueURL, destinationName: cueURL.lastPathComponent)
        }
        return copied
    }
}
