import CryptoKit
import Foundation

/// 仅在没有可靠变更游标的网盘使用。每份摘要只证明这一层的文件列表相同，不能证明下层没有变化。
public struct CloudListingSnapshot: Sendable {
    private let previous: [String: String]
    public private(set) var current = [String: String]()
    private static let limit = 16_384
    /// .cue 的解析、认行规则改了就加一：列表没变的文件夹平时不再看，里面少掉的那一轨会一直少着。只有带 .cue 的文件夹
    /// 跟着再看一遍，原文有缓存，不用重新下载。
    private static let cueRules = "cue.2"

    public init?(source: MusicSourceType, baseline: SourceSyncState?, deep: Bool) {
        switch source {
        case .aliyunDrive, .pan115, .pan123, .guangya, .drime, .webdav, .infiniCloud, .openList: break
        default: return nil
        }
        if !deep, let baseline, !baseline.requiresDeepScan, !baseline.indexBaselineLost,
           baseline.pendingDirectories.isEmpty, baseline.missingStableKeys.isEmpty, baseline.reconciliation == nil {
            previous = baseline.cursors
        } else {
            previous = [:]
        }
    }

    public struct File: Sendable, Encodable {
        let id: String?
        let path: String
        let name: String
        let parent: String?
        let size: Int64
        let modified: Date?
        let revision: String?

        public init(id: String?, path: String, name: String, parent: String?, size: Int64,
                    modified: Date?, revision: String?) {
            self.id = id
            self.path = path
            self.name = name
            self.parent = parent
            self.size = size
            self.modified = modified
            self.revision = revision
        }
    }

    /// 包含封面、歌词、字幕和 CUE。缺失版本和时间的文件无法判定同大小覆盖。
    public mutating func unchanged(_ directory: String, files: [File]) -> Bool {
        guard !files.isEmpty, current.count < Self.limit,
              files.allSatisfy({ $0.modified != nil || $0.revision?.isEmpty == false }) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard let bytes = try? encoder.encode(file) else { return false }
            hash.update(data: bytes)
        }
        if files.contains(where: { $0.name.lowercased().hasSuffix(".cue") }) { hash.update(data: Data(Self.cueRules.utf8)) }
        let key = "listing.v1." + Data(SHA256.hash(data: Data(directory.utf8))).base64EncodedString()
        let value = Data(hash.finalize()).base64EncodedString()
        current[key] = value
        return previous[key] == value
    }
}
