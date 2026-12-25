import Foundation

/// 一首歌此刻在资料库里看不看得见:它的源没停用,它的文件夹也没标成「不放进资料库」。按 id 取来的、已经在手上的歌过这一道,
/// 与目录的可见范围(`LibrarySongScope.visible`)答案相同。一次取好可以带到主线程外,成批判的不必逐首去问。
public struct LibrarySongVisibility: Sendable {
    public let disabledSourceIDs: Set<String>
    /// 有「不放进资料库」的标签时才有值;绝大多数曲库是 nil,这时只看源。
    public let exclusions: SpokenWordFolderRules?

    public init(disabledSourceIDs: Set<String> = [], exclusions: SpokenWordFolderRules? = nil) {
        self.disabledSourceIDs = disabledSourceIDs
        self.exclusions = exclusions.flatMap { $0.hasExclusions ? $0 : nil }
    }

    public func shows(_ song: Song) -> Bool {
        guard !disabledSourceIDs.contains(song.sourceID) else { return false }
        return exclusions.map { !$0.excludes(song) } ?? true
    }

    /// 没有停用的源、也没有这种标签:哪首都看得见,不必逐首核对。
    public var showsEverything: Bool { disabledSourceIDs.isEmpty && exclusions == nil }
}

extension LibrarySongVisibility: Equatable {
    /// 对哪首歌都给同一个答案。标签按指纹比,不逐条比。
    public static func == (lhs: LibrarySongVisibility, rhs: LibrarySongVisibility) -> Bool {
        lhs.disabledSourceIDs == rhs.disabledSourceIDs && lhs.exclusions?.fingerprint == rhs.exclusions?.fingerprint
    }
}
