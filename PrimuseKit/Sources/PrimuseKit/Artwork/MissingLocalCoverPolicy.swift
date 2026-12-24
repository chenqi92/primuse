import CryptoKit
import Foundation

/// 歌记着的封面在封面库里、那个文件却不在本机了,怎么找回来。
///
/// 封面库给自己存的图起名(见 `StoredArtworkOrigin.isLocalFileName`),歌上只记这个名字。文件会没有:空间上限把它清掉了,
/// 或者曲库是从 iCloud、别的设备来的,图没跟着来。音乐源里没有同名的文件,问它没有用;能找回来的地方是这首歌自己的
/// 音频文件,用户自己挑的那张另有一份缩小过的(见 `portableCopy`)。
public enum MissingLocalCoverPolicy {
    /// 从音频文件里读到的图,哪一张算数。
    public enum Replacement: Equatable, Sendable {
        /// 当初是自动挑的:文件里现在是哪张就用哪张。
        case anyCover
        /// 用户自己挑的,或者分不清是不是:只认一模一样的那张。
        case onlySameImage(contentID: String)
        /// 没有可比的,不读。
        case nothing

        public func accepts(_ cover: EmbeddedCoverImage) -> Bool {
            switch self {
            case .anyCover: true
            case .onlySameImage(let contentID): cover.contentID == contentID
            case .nothing: false
            }
        }
    }

    /// 一首最多读这么多字节。图或标签比这还大的不为露一次面去读,等整个文件到了手边(放过、下载过)再取。
    public static let maximumFetchedBytes = Int64(RemoteMetadataReadPolicy.maximumHeadByteCount)

    /// - Parameters:
    ///   - chosen: 用户给这首歌换过封面时记下的那一张(见 `SongTagEdit`)。
    ///   - lostContentID: 丢的是哪一张(内容哈希)。图被空间上限清掉时,指着它的小文件还在,里面写着。
    ///   - userEdited: 用户手改过这首歌。
    public static func replacement(
        for reference: String,
        chosen: SongTagEditCover? = nil,
        lostContentID: @autoclosure () -> String?,
        userEdited: Bool
    ) -> Replacement {
        switch StoredArtworkOrigin.resolve(reference) {
        case .embedded?, .sidecar?, .scraped?:
            return .anyCover
        case .selected?:
            guard let contentID = StoredArtworkOrigin.contentID(reference) else { return .nothing }
            return .onlySameImage(contentID: contentID)
        case nil:
            guard StoredArtworkOrigin.isLocalFileName(reference) else { return .nothing }
            // 更早的文件名不说封面是谁挑的,那时只换封面也不算手改过这首歌。知道丢的是哪一张就只认它:自动读来的,
            // 文件里还是那一张,照样找得回来。
            if let contentID = lostContentID() { return .onlySameImage(contentID: contentID) }
            switch chosen {
            case .image(let original, _)?: return .onlySameImage(contentID: original)
            case .removed?, .sourceFile?: return .nothing
            case nil: return userEdited ? .nothing : .anyCover
            }
        }
    }

    /// 用户挑的封面另有一份缩小过的,和别的设备同步用的就是它。丢的正是那一张时,返回这一份的内容哈希。
    public static func portableCopy(
        of reference: String, chosen: SongTagEditCover?, lostContentID: @autoclosure () -> String?
    ) -> String? {
        guard case .image(let original, let portable?)? = chosen else { return nil }
        let lost: String?
        switch StoredArtworkOrigin.resolve(reference) {
        case .embedded?, .sidecar?, .scraped?:
            return nil
        case .selected?:
            lost = StoredArtworkOrigin.contentID(reference)
        case nil:
            guard StoredArtworkOrigin.isLocalFileName(reference) else { return nil }
            lost = lostContentID()
        }
        // 连指着图的小文件也没了:这首歌记下的封面就是它。
        guard let lost else { return portable }
        return lost == original || lost == portable ? portable : nil
    }

    /// iCloud 送来的图按歌另存着一份(缩小过的)。原图不在时能不能先用它。
    /// 用户自己挑的不能:那一份可能是换之前的图。更早的文件名指的就是按歌存的那一份,没有别的可用。
    public static func acceptsSongCopy(for reference: String) -> Bool {
        switch StoredArtworkOrigin.resolve(reference) {
        case .embedded?, .sidecar?, .scraped?: true
        case .selected?, nil: false
        }
    }
}

/// 从音频文件里读到的一张封面,连同它的内容哈希。
public struct EmbeddedCoverImage: Equatable, Sendable {
    public let data: Data
    public let contentID: String

    /// 不完整、系统解不出来的图不要。
    public init?(_ data: Data?) {
        guard let data, ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else { return nil }
        self.data = data
        contentID = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 为一首歌找封面最多读多少字节。要读的这一段超出剩下的就不读,抛 `Exceeded`。
public final class CoverReadBudget: @unchecked Sendable {
    public struct Exceeded: Error {
        public init() {}
    }

    private let lock = NSLock()
    private var remaining: Int64

    public init(bytes: Int64) {
        remaining = bytes
    }

    public var remainingByteCount: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return remaining
    }

    public func spend(_ byteCount: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard byteCount <= remaining else { throw Exceeded() }
        remaining -= byteCount
    }
}

/// 一首歌此刻的那一份音频文件。找封面按它记账:试过没成就不再试,文件换过才算新的一份。整轨文件的几条分轨是同一份。
public struct MissingCoverFile: Hashable, Sendable {
    public let sourceID: String
    public let filePath: String
    public let fileSize: Int64
    public let revision: String?
    public let lastModified: Date?

    public init(_ song: Song) {
        sourceID = song.sourceID
        filePath = song.filePath
        fileSize = song.fileSize
        revision = song.revision
        lastModified = song.lastModified
    }
}
