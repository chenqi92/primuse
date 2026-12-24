import AppIntents
import CoreSpotlight
import CryptoKit
import Darwin
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// 写入进度与系统查询确认分开保存，待更新的封面不会算作搜索缺项。
@MainActor
@Observable
final class SpotlightIndexStatus {
    private(set) var coverage: SpotlightIndexCoverage?
    private(set) var activity: Activity = .idle
    /// 上一次该建时设备过热或开着低电量模式,停着没建。
    private(set) var isHeldByDevice = false
    /// 曲库里的歌多于能收录的上限,只收录其中一部分。
    private(set) var exceedsSongLimit = false
}

extension SpotlightIndexStatus {
    enum Activity: Equatable {
        case idle
        case measuring
        case indexing
    }

    func report(_ coverage: SpotlightIndexCoverage, isIndexing: Bool, exceedsSongLimit: Bool) {
        self.coverage = coverage
        self.exceedsSongLimit = exceedsSongLimit
        activity = isIndexing ? .indexing : .idle
        if isIndexing { isHeldByDevice = false }
    }

    /// 只写了变过的那几条：要收录的都在了，不为这几条再去系统索引里查一遍。`total` 为 nil 时按 `added` 算总数。
    func reportUpToDate(total: Int?, added: Int, exceedsSongLimit: Bool) {
        guard let coverage else { return }
        let total = total ?? coverage.total + added
        self.coverage = SpotlightIndexCoverage(total: total, indexed: total, awaitingArtwork: 0, isVerified: coverage.isVerified)
        self.exceedsSongLimit = exceedsSongLimit
    }

    /// 量到一半开始建了：还没有数时先用量到的，总比空着好。
    func fillIn(_ coverage: SpotlightIndexCoverage?, exceedsSongLimit: Bool) {
        guard self.coverage == nil, let coverage else { return }
        self.coverage = coverage
        self.exceedsSongLimit = exceedsSongLimit
    }

    func holdByDevice() {
        isHeldByDevice = true
        if activity == .indexing { activity = .idle }
    }

    func beginIndexing() {
        activity = .indexing
        isHeldByDevice = false
    }

    func finishIndexing() {
        if activity == .indexing { activity = .idle }
    }

    /// 已经在量或在建时不再量。
    func beginMeasuring() -> Bool {
        guard activity == .idle else { return false }
        activity = .measuring
        return true
    }

    func finishMeasuring(_ coverage: SpotlightIndexCoverage?, exceedsSongLimit: Bool) {
        // 量的时候开始建了:以建的那边报的为准。
        guard activity == .measuring else { return }
        activity = .idle
        if let coverage { self.coverage = coverage }
        self.exceedsSongLimit = exceedsSongLimit
    }
}
