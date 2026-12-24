import Foundation

/// 资料库入口上「播客」那一行的本机单集小封面。
public enum LocalPodcastPreviewPolicy {
    public static let limit = 3

    /// 按库内顺序,每档节目只取它最先出现的那一集,至多 `limit` 集;没有节目归属的不算。
    public static func previewIDs(
        _ orderedIDs: some Sequence<String>,
        showID: (String) -> String?,
        limit: Int = LocalPodcastPreviewPolicy.limit
    ) -> [String] {
        guard limit > 0 else { return [] }
        var seenShows = Set<String>()
        var previewIDs: [String] = []
        previewIDs.reserveCapacity(limit)
        for id in orderedIDs {
            guard let show = showID(id), seenShows.insert(show).inserted else { continue }
            previewIDs.append(id)
            if previewIDs.count >= limit { break }
        }
        return previewIDs
    }
}

/// 首页「播客」那一块画什么。它有两个来源:订阅的节目(单集),和资料库里的节目(自己的文件标成播客的、
/// Audiobookshelf 这类媒体服务的播客库)。两边都有时并在一起,都没有时才是邀请卡。
public enum HomePodcastShelfPolicy {
    /// 一次至多读多少档资料库节目:自由首页的横向列表最多放这么多。
    public static let maximumLibraryShows = 32

    public enum Content: Equatable, Sendable {
        /// 还没读完,暂时说不准有没有。
        case loading
        /// 一档都没订,资料库里也没有节目。
        case invitation
        /// 订了节目,最近的都听完了。
        case caughtUp
        case cards
    }

    /// - Parameter libraryShowCount: 资料库里的节目有几档;还没读到时传 nil(不能当成没有,否则启动时会先闪一下邀请卡)。
    public static func content(
        subscriptionsLoaded: Bool, hasSubscriptions: Bool, episodeCount: Int, libraryShowCount: Int?
    ) -> Content {
        if episodeCount > 0 || (libraryShowCount ?? 0) > 0 { return .cards }
        guard subscriptionsLoaded else { return .loading }
        if hasSubscriptions { return .caughtUp }
        return libraryShowCount == nil ? .loading : .invitation
    }

    /// 至多 `limit` 张里两边各放几张。放得下就都放;放不下时资料库节目至少占三分之一,订阅那边用不完的也归它。
    public static func split(subscribed: Int, library: Int, limit: Int) -> (subscribed: Int, library: Int) {
        let subscribed = max(0, subscribed)
        let library = max(0, library)
        guard limit > 0 else { return (0, 0) }
        guard subscribed + library > limit else { return (subscribed, library) }
        let reserved = limit > 1 ? max(1, limit / 3) : (subscribed > 0 ? 0 : 1)
        let shownLibrary = min(library, max(reserved, limit - subscribed))
        return (min(subscribed, limit - shownLibrary), shownLibrary)
    }

    /// 并好的一排里的一格:指向两边各自列表里的第几个。
    public enum Slot: Equatable, Sendable {
        case subscribed(Int)
        case library(Int)
    }

    /// 两边各自从新到旧的列表按日期并成一排,各自的先后不变;日期一样时订阅的在前,没有日期的靠后。
    public static func merged(subscribedDates: [Date?], libraryDates: [Date?], limit: Int) -> [Slot] {
        let counts = split(subscribed: subscribedDates.count, library: libraryDates.count, limit: limit)
        var slots: [Slot] = []
        slots.reserveCapacity(counts.subscribed + counts.library)
        var subscribed = 0
        var library = 0
        while subscribed < counts.subscribed || library < counts.library {
            let takesSubscribed: Bool
            if library >= counts.library {
                takesSubscribed = true
            } else if subscribed >= counts.subscribed {
                takesSubscribed = false
            } else {
                takesSubscribed = order(subscribedDates[subscribed]) >= order(libraryDates[library])
            }
            if takesSubscribed {
                slots.append(.subscribed(subscribed))
                subscribed += 1
            } else {
                slots.append(.library(library))
                library += 1
            }
        }
        return slots
    }

    private static func order(_ date: Date?) -> TimeInterval {
        date?.timeIntervalSinceReferenceDate ?? -.infinity
    }
}
