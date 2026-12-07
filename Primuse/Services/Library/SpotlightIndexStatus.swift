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
