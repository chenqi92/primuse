import Foundation

public enum EmbeddedTitleSource: Int, Equatable, Sendable {
    case common = 0
    case iTunesSongName
    case quickTimeMetadataTitle
    case quickTimeMetadataDisplayName
    case quickTimeUserDataFullName
    case quickTimeUserDataTrackName
}

public struct EmbeddedTitleCandidate: Equatable, Sendable {
    public let value: String
    public let source: EmbeddedTitleSource

    public init(value: String, source: EmbeddedTitleSource) {
        self.value = value
        self.source = source
    }
}

public enum MetadataTitleResolutionPolicy {
    /// 仅用于完整读取后没有描述性标签的文件。旧曲库可能只留下了第一个点前的曲号。
    /// 返回 nil 时没有可靠的检索词，保留原来的显示标题。
    public static func untaggedScrapeTitle(fileStem: String, song: Song?) -> String? {
        let stored = song?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if song?.userMetadataEditedAt != nil || song?.isCueTrack == true || song?.isDiscImageTrack == true {
            return stored.isEmpty ? nil : stored
        }
        let stem = fileStem.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = stem.prefix { $0.isASCII && $0.isNumber }
        let original = stored.isEmpty ? stem : stored
        guard (1...3).contains(digits.count), stored.isEmpty || stored == stem || stored == digits else {
            return original
        }

        if let (_, title) = TagCleanupPolicy.leadingTrackNumber(in: stem) {
            // 「03-01 - 歌名」的碟号和曲号要一起剥离。
            if let pair = MediaMetadataTextRepair.fileNameIdentity(fromBaseName: stem),
               MediaMetadataTextRepair.isTrackNumberLabel(pair.artist) {
                return pair.title
            }
            return title
        }
        // 只拦下无其他署名佐证的补零序号。普通数字歌名和「02 - 1994」中的歌名照常可搜。
        if digits.count >= 2, digits.first == "0",
           stem.dropFirst(digits.count).allSatisfy({ $0.isWhitespace || ".-_、．".contains($0) }),
           song?.artistName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return nil
        }
        return original
    }

    /// A duplicated artist tag is not enough evidence by itself: the filename
    /// must independently identify that artist at one end of a separated pair.
    public static func titleCorrectingDuplicatedArtist(
        title: String?,
        artist: String?,
        fileStem: String?
    ) -> String? {
        duplicatedArtistCorrection(title: title, artist: artist, fileStem: fileStem)?.title
    }

    /// Download tools that rename duplicates write the copy counter into both
    /// tags ("王样例 (1)"). When the filename confirms the bare artist, the
    /// counter is dropped from the artist too; otherwise the tag stays as-is.
    public static func artistCorrectingDuplicatedArtist(
        title: String?,
        artist: String?,
        fileStem: String?
    ) -> String? {
        duplicatedArtistCorrection(title: title, artist: artist, fileStem: fileStem)?.artist
    }

    private static func duplicatedArtistCorrection(
        title: String?,
        artist: String?,
        fileStem: String?
    ) -> (title: String, artist: String?)? {
        guard let title = MediaMetadataTextRepair.repaired(title),
              let artist = MediaMetadataTextRepair.repaired(artist),
              let stem = MediaMetadataTextRepair.repaired(fileStem),
              !artist.isEmpty,
              equivalent(title, artist),
              !MediaMetadataTextRepair.isSuspicious(artist),
              !MediaMetadataTextRepair.isSuspicious(stem) else { return nil }

        let bareArtist = strippingCopyCounter(artist)
        let separators = stem.ranges(of: /\s+[-–—_]\s+/)
        for separator in separators {
            let left = String(stem[..<separator.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(stem[separator.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate: String
            let matchedArtist: String
            if let match = [artist, bareArtist].compactMap({ $0 }).first(where: { equivalent(left, $0) }) {
                candidate = right
                matchedArtist = match
            } else if let match = [artist, bareArtist].compactMap({ $0 }).first(where: { equivalent(right, $0) }) {
                candidate = left
                matchedArtist = match
            } else {
                continue
            }
            guard !candidate.isEmpty,
                  !candidate.allSatisfy(\.isNumber),
                  !equivalent(candidate, artist),
                  !equivalent(candidate, matchedArtist) else { continue }
            return (candidate, matchedArtist == artist ? nil : matchedArtist)
        }
        return nil
    }

    /// "王样例 (1)" → "王样例"; one- or two-digit counters only, so a year such as
    /// "(1994)" is never mistaken for a copy number.
    static func strippingCopyCounter(_ value: String) -> String? {
        guard let match = value.wholeMatch(of: /(.+?)\s*[(（]\d{1,2}[)）]/) else { return nil }
        let base = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? nil : base
    }

    private static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
    }

    public static func preferredEmbeddedTitle(
        from candidates: [EmbeddedTitleCandidate]
    ) -> String? {
        candidates.enumerated().compactMap { index, candidate -> (
            value: String,
            isSuspicious: Bool,
            sourcePriority: Int,
            index: Int
        )? in
            let trimmed = candidate.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let repaired = MediaMetadataTextRepair.repaired(trimmed) ?? trimmed
            return (
                value: repaired,
                isSuspicious: MediaMetadataTextRepair.isSuspicious(repaired),
                sourcePriority: candidate.source.rawValue,
                index: index
            )
        }.min { lhs, rhs in
            if lhs.isSuspicious != rhs.isSuspicious {
                return !lhs.isSuspicious
            }
            if lhs.sourcePriority != rhs.sourcePriority {
                return lhs.sourcePriority < rhs.sourcePriority
            }
            return lhs.index < rhs.index
        }?.value
    }

    public static func shouldReinspectFileNameFallback(
        currentTitle: String,
        filePath: String,
        userEdited: Bool,
        isCueTrack: Bool
    ) -> Bool {
        guard !userEdited, !isCueTrack else { return false }
        let title = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return true }
        if MediaMetadataTextRepair.isSuspicious(title) { return true }

        let component = (filePath as NSString).lastPathComponent
        let rawStem = (component as NSString).deletingPathExtension
        let inferredTitle = MediaMetadataTextRepair.fileNameTitle(from: filePath)
        return [rawStem, inferredTitle].compactMap { $0 }.contains { candidate in
            title.compare(
                candidate,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
            ) == .orderedSame
        }
    }

    public struct LocalTitleRepairPlan: Equatable, Sendable {
        public let runsRepair: Bool
        public let marksCompletedImmediately: Bool
        public let marksCompletedAfterScan: Bool

        public init(
            runsRepair: Bool,
            marksCompletedImmediately: Bool,
            marksCompletedAfterScan: Bool
        ) {
            self.runsRepair = runsRepair
            self.marksCompletedImmediately = marksCompletedImmediately
            self.marksCompletedAfterScan = marksCompletedAfterScan
        }
    }

    /// Plans the one-time legacy format-title migration for a local directory scan.
    /// A brand-new directory (`existingRegularCount == 0`) has no pre-migration rows;
    /// marking it completed up front keeps follow-up watcher rescans from parsing
    /// every track a second time alongside `MetadataBackfillService`.
    public static func localTitleRepairPlan(
        regularFileCount: Int,
        existingRegularCount: Int,
        alreadyCompleted: Bool
    ) -> LocalTitleRepairPlan {
        guard !alreadyCompleted, regularFileCount > 0 else {
            return LocalTitleRepairPlan(
                runsRepair: false,
                marksCompletedImmediately: false,
                marksCompletedAfterScan: false
            )
        }
        if existingRegularCount <= 0 {
            return LocalTitleRepairPlan(
                runsRepair: false,
                marksCompletedImmediately: true,
                marksCompletedAfterScan: false
            )
        }
        if existingRegularCount < regularFileCount {
            return LocalTitleRepairPlan(
                runsRepair: false,
                marksCompletedImmediately: false,
                marksCompletedAfterScan: false
            )
        }
        return LocalTitleRepairPlan(
            runsRepair: true,
            marksCompletedImmediately: false,
            marksCompletedAfterScan: true
        )
    }

    /// Bare non-video rows (`duration <= 0`) were created by bare discovery and
    /// still await `MetadataBackfillService`; legacy pre-backfill rows always
    /// recorded a positive duration.
    public static func shouldRepairLegacyLocalFileTitle(
        currentTitle: String,
        filePath: String,
        duration: TimeInterval,
        isStandaloneVideo: Bool,
        userEdited: Bool,
        isCueTrack: Bool
    ) -> Bool {
        guard isStandaloneVideo || duration > 0 else { return false }
        return shouldReinspectFileNameFallback(
            currentTitle: currentTitle,
            filePath: filePath,
            userEdited: userEdited,
            isCueTrack: isCueTrack
        )
    }
}
