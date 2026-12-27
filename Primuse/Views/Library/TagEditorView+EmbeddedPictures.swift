import Foundation
import PrimuseKit

/// 换掉的内嵌图片写不进文件时，Primuse 里留得下的那一张。
struct KeptEmbeddedPicture: Equatable, Sendable {
    let cover: Data
    let notice: String

    /// 音乐源不让写，换的又正好是歌曲显示的那张图：和只改标签一样存在 Primuse。换的是封底、内页这类图时
    /// Primuse 没有地方放，不能拿它当封面，返回 nil，由编辑页说明没写成、不关闭。
    init?(error: any Error, stagedPictures: [String: Data], shownPictureID: String?) {
        guard MetadataWriteFailurePolicy.allowsLocalSave(error), stagedPictures.count == 1,
              let shownPictureID, let cover = stagedPictures[shownPictureID] else { return nil }
        self.cover = cover
        if case SourceFileMutationError.readOnly = error {
            notice = String(localized: "save_location_tags_read_only_source")
        } else {
            notice = MetadataWriteFailurePolicy.localSaveNotice
        }
    }
}

extension SourceWriteRefusalMemory {
    /// 用户自己开了「只读模式」的源不算被拒。
    static func recordRefusal(by source: MusicSource?) {
        guard let source, !source.isReadOnly else { return }
        recordRefusal(sourceID: source.id)
    }
}

extension Song {
    /// 文件改写过之后的新身份。
    mutating func takeFileIdentity(from written: Song) {
        filePath = written.filePath
        fileSize = written.fileSize
        lastModified = written.lastModified
        revision = written.revision
    }
}
