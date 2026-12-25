import Foundation
import Observation
import os
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

enum SongListPerformanceSignpost {
    static let signposter = OSSignposter(
        subsystem: "com.primuse.performance",
        category: "SongList"
    )
    static let logger = Logger(
        subsystem: "com.primuse.performance",
        category: "SongList"
    )

    @MainActor
    static func selectionIntent(active: Bool, count: Int) {
        signposter.emitEvent(
            "SelectionIntent",
            "active: \(active, privacy: .public), count: \(count, privacy: .public)"
        )
        logger.info(
            "SelectionIntent active=\(active, privacy: .public) count=\(count, privacy: .public)"
        )
        #if canImport(UIKit)
        SongListDisplayTickRecorder(active: active).start()
        #endif
    }

    @MainActor
    static func sortSelection(current: String, requested: String, accepted: Bool) {
        signposter.emitEvent(
            "SortSelection",
            "current: \(current, privacy: .public), requested: \(requested, privacy: .public), accepted: \(accepted, privacy: .public)"
        )
        logger.info(
            "SortSelection current=\(current, privacy: .public) requested=\(requested, privacy: .public) accepted=\(accepted, privacy: .public)"
        )
    }

    @MainActor
    static func sortIntent(generation: Int, count: Int, order: String) {
        signposter.emitEvent(
            "SortIntent",
            "generation: \(generation, privacy: .public), count: \(count, privacy: .public), order: \(order, privacy: .public)"
        )
        logger.info(
            "SortIntent generation=\(generation, privacy: .public) count=\(count, privacy: .public) order=\(order, privacy: .public)"
        )
    }

    @MainActor
    static func sortDispatched(generation: Int, order: String) {
        signposter.emitEvent(
            "SortDispatched",
            "generation: \(generation, privacy: .public), order: \(order, privacy: .public)"
        )
        logger.info(
            "SortDispatched generation=\(generation, privacy: .public) order=\(order, privacy: .public)"
        )
    }

    @MainActor
    static func sortFeedbackScheduled(generation: Int, order: String) {
        signposter.emitEvent(
            "SortFeedbackScheduled",
            "generation: \(generation, privacy: .public), order: \(order, privacy: .public)"
        )
        logger.info(
            "SortFeedbackScheduled generation=\(generation, privacy: .public) order=\(order, privacy: .public)"
        )
    }

    @MainActor
    static func sortFeedbackShown(generation: Int, order: String, updated: Bool) {
        if updated {
            signposter.emitEvent(
                "SortFeedbackUpdated",
                "generation: \(generation, privacy: .public), order: \(order, privacy: .public)"
            )
        } else {
            signposter.emitEvent(
                "SortFeedbackShown",
                "generation: \(generation, privacy: .public), order: \(order, privacy: .public)"
            )
        }
        logger.info(
            "SortFeedbackShown generation=\(generation, privacy: .public) order=\(order, privacy: .public) updated=\(updated, privacy: .public)"
        )
    }

    @MainActor
    static func sortWaitingForPublication(generation: Int, order: String) {
        signposter.emitEvent(
            "SortWaitingForPublication",
            "generation: \(generation, privacy: .public), order: \(order, privacy: .public)"
        )
        logger.info(
            "SortWaitingForPublication generation=\(generation, privacy: .public) order=\(order, privacy: .public)"
        )
    }

    @MainActor
    static func sortCancelled(generation: Int, order: String) {
        signposter.emitEvent(
            "SortCancelled",
            "generation: \(generation, privacy: .public), order: \(order, privacy: .public)"
        )
        logger.info(
            "SortCancelled generation=\(generation, privacy: .public) order=\(order, privacy: .public)"
        )
    }

    @MainActor
    static func sortPublished(generation: Int, count: Int, order: String) {
        signposter.emitEvent(
            "SortPublished",
            "generation: \(generation, privacy: .public), count: \(count, privacy: .public), order: \(order, privacy: .public)"
        )
        logger.info(
            "SortPublished generation=\(generation, privacy: .public) count=\(count, privacy: .public) order=\(order, privacy: .public)"
        )
        #if canImport(UIKit)
        SongListDisplayTickRecorder(sortGeneration: generation).start()
        #endif
    }
}

#if canImport(UIKit)
@MainActor
private final class SongListDisplayTickRecorder: NSObject {
    private enum Kind {
        case selection(active: Bool)
        case sort(generation: Int)
    }

    private let kind: Kind
    private var displayLink: CADisplayLink?

    init(active: Bool) {
        kind = .selection(active: active)
    }

    init(sortGeneration: Int) {
        kind = .sort(generation: sortGeneration)
    }

    func start() {
        let displayLink = CADisplayLink(target: self, selector: #selector(recordTick))
        self.displayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func recordTick() {
        displayLink?.invalidate()
        displayLink = nil
        switch kind {
        case .selection(let active):
            SongListPerformanceSignpost.signposter.emitEvent(
                "SelectionFirstDisplayTick",
                "active: \(active, privacy: .public)"
            )
            SongListPerformanceSignpost.logger.info(
                "SelectionFirstDisplayTick active=\(active, privacy: .public)"
            )
        case .sort(let generation):
            SongListPerformanceSignpost.signposter.emitEvent(
                "SortFirstDisplayTick",
                "generation: \(generation, privacy: .public)"
            )
            SongListPerformanceSignpost.logger.info(
                "SortFirstDisplayTick generation=\(generation, privacy: .public)"
            )
        }
    }
}
#endif

/// A row observes only its own membership object. Toggling one ID therefore
/// does not invalidate every instantiated row that happens to share this model.
@MainActor
@Observable
final class SongSelectionMembership {
    let songID: String
    private(set) var isSelected: Bool

    init(songID: String, isSelected: Bool) {
        self.songID = songID
        self.isSelected = isSelected
    }

    fileprivate func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
    }
}

/// Folder rows observe one aggregate snapshot instead of the ignored global
/// selection set. The backing index updates this object once per affected
/// folder, even when a single action changes thousands of songs.
@MainActor
@Observable
final class SongSelectionGroupMembership {
    let nodeID: LibraryFolderNodeID
    private(set) var snapshot: LibraryFolderSelectionSnapshot

    init(snapshot: LibraryFolderSelectionSnapshot) {
        nodeID = snapshot.nodeID
        self.snapshot = snapshot
    }

    fileprivate func apply(_ snapshot: LibraryFolderSelectionSnapshot) {
        guard self.snapshot != snapshot else { return }
        self.snapshot = snapshot
    }
}

/// 列表多选态。选中 ID 的集合不参与 Observation；行只观察自己的
/// `SongSelectionMembership`，计数和批量操作各自走独立的观察边界。
@MainActor
@Observable
final class SongSelectionModel {

    private(set) var isActive = false
    private(set) var count = 0
    private(set) var selectionRevision: UInt64 = 0
    /// 有没有选中的歌。Mac 上单击只选中一首、不进多选(`selectQuietly`)时 `isActive` 仍是 false,
    /// 行靠它知道要不要画选中底色;只在「一首没选 ↔ 选了」之间变,选中项增减不让每一行重算。
    private(set) var hasSelection = false

    @ObservationIgnored private var selectedIDsStorage: Set<String> = []
    @ObservationIgnored private var membershipsByID: [String: SongSelectionMembership] = [:]
    @ObservationIgnored private var groupSelectionIndex = LibraryFolderSelectionIndex()
    @ObservationIgnored private var groupMembershipsByNodeID: [
        LibraryFolderNodeID: SongSelectionGroupMembership
    ] = [:]

    /// Shift 范围选的锚点。故意不参与 Observation：它只在点击回调里读写，
    /// 让它触发行重建纯属浪费。
    @ObservationIgnored private var anchorID: String?
    /// 进入连续 Shift 范围选择前的基础选区，反向收缩时据此替换锚定区间而不丢失 ⌘ 选中的其它行。
    @ObservationIgnored private var rangeBaseIDs: Set<String>?

    /// 页面的批量操作(`songBatchActions`)登记在这里:Mac 上右键点选中的行时,菜单直接调它,
    /// 作用于全部选中的歌(`SongSelectionBatchCommands.swift`)。
    @ObservationIgnored var batchCommandHandler: SongBatchCommandHandler?
    /// 目录列表在异步加载或受物化上限约束时的「全选」异步解析回调，避免待加载态点全选静默无响应。
    @ObservationIgnored var selectAllResolver: (@MainActor (@escaping @MainActor ([String]) -> Void) -> Void)?

}

extension SongSelectionModel {
    typealias GroupState = LibraryFolderSelectionState

    var selectedIDs: Set<String> { selectedIDsStorage }
    var isEmpty: Bool { count == 0 }
    var hasAnchor: Bool { anchorID != nil }
    var anchorSongID: String? { anchorID }

    func contains(_ songID: String) -> Bool {
        selectedIDsStorage.contains(songID)
    }

    func membership(for songID: String) -> SongSelectionMembership {
        if let membership = membershipsByID[songID] {
            return membership
        }
        let membership = SongSelectionMembership(
            songID: songID,
            isSelected: selectedIDsStorage.contains(songID)
        )
        membershipsByID[songID] = membership
        return membership
    }

    func groupMembership(
        for nodeID: LibraryFolderNodeID,
        version: LibraryFolderSelectionVersion,
        songIDs: [String]
    ) -> SongSelectionGroupMembership {
        let snapshot = groupSelectionIndex.register(
            nodeID: nodeID,
            version: version,
            songIDs: songIDs,
            selectedSongIDs: selectedIDsStorage
        )
        if let membership = groupMembershipsByNodeID[nodeID] {
            membership.apply(snapshot)
            return membership
        }
        let membership = SongSelectionGroupMembership(snapshot: snapshot)
        groupMembershipsByNodeID[nodeID] = membership
        return membership
    }

    /// `seed` 是长按/右键进入选择模式时那一行 —— 用户的意图显然是"先选中它"。
    func activate(seed songID: String? = nil) {
        isActive = true
        rangeBaseIDs = nil
        if let songID {
            replaceSelection(with: [songID])
            anchorID = songID
        }
        SongListPerformanceSignpost.selectionIntent(active: true, count: count)
    }

    /// Mac 上单击一行:只选中这一首,不进入多选(不出批量操作栏)。已经在多选里时同 `selectOnly`。
    func selectQuietly(_ songID: String) {
        rangeBaseIDs = nil
        replaceSelection(with: [songID])
        anchorID = songID
    }

    /// 没进多选时 ⌘ 点、⇧ 点选到两首及以上,就进入多选,出批量操作栏。
    func promoteToBatchIfNeeded() {
        guard !isActive, count >= 2 else { return }
        isActive = true
        SongListPerformanceSignpost.selectionIntent(active: true, count: count)
    }

    func deactivate() {
        isActive = false
        rangeBaseIDs = nil
        replaceSelection(with: [])
        anchorID = nil
        SongListPerformanceSignpost.selectionIntent(active: false, count: 0)
    }

    func toggle(_ songID: String) {
        rangeBaseIDs = nil
        if selectedIDsStorage.remove(songID) == nil {
            selectedIDsStorage.insert(songID)
        }
        publishSelectionChange(changedSongIDs: [songID])
        anchorID = songID
    }

    /// Desktop lists use a plain click to replace the current selection, while
    /// Command-click toggles and Shift-click extends a range.
    func selectOnly(_ songID: String) {
        isActive = true
        rangeBaseIDs = nil
        replaceSelection(with: [songID])
        anchorID = songID
    }

    private func add<S: Sequence>(_ songIDs: S) where S.Element == String {
        var changedSongIDs = Set<String>()
        for songID in songIDs where selectedIDsStorage.insert(songID).inserted {
            changedSongIDs.insert(songID)
        }
        publishSelectionChange(changedSongIDs: changedSongIDs)
    }

    private func remove<S: Sequence>(_ songIDs: S) where S.Element == String {
        var changedSongIDs = Set<String>()
        for songID in songIDs where selectedIDsStorage.remove(songID) != nil {
            changedSongIDs.insert(songID)
        }
        publishSelectionChange(changedSongIDs: changedSongIDs)
    }

    private func publishSelectionChange(changedSongIDs: Set<String>) {
        guard !changedSongIDs.isEmpty else { return }
        count = selectedIDsStorage.count
        if hasSelection != !selectedIDsStorage.isEmpty {
            hasSelection = !selectedIDsStorage.isEmpty
        }
        selectionRevision &+= 1
        for songID in changedSongIDs {
            membershipsByID[songID]?.setSelected(selectedIDsStorage.contains(songID))
        }
        for snapshot in groupSelectionIndex.selectionDidChange(
            changedSongIDs: changedSongIDs,
            selectedSongIDs: selectedIDsStorage
        ) {
            groupMembershipsByNodeID[snapshot.nodeID]?.apply(snapshot)
        }
    }

    private func replaceSelection(with selectedIDs: Set<String>) {
        guard selectedIDs != selectedIDsStorage else { return }
        let changedSongIDs = selectedIDsStorage.symmetricDifference(selectedIDs)
        selectedIDsStorage = selectedIDs
        publishSelectionChange(changedSongIDs: changedSongIDs)
    }

    /// 锚点到目标之间整段选中（替换本轮 Shift 锚定区间，保留此前非区间选中行），锚点保持固定不随目标漂移。
    func selectRange(to songID: String, in orderedIDs: [String]) {
        guard let anchorID,
              let start = orderedIDs.firstIndex(of: anchorID),
              let end = orderedIDs.firstIndex(of: songID)
        else {
            toggle(songID)
            return
        }
        let base = rangeBaseIDs ?? selectedIDsStorage
        rangeBaseIDs = base
        let range = start <= end ? start...end : end...start
        replaceSelection(with: base.union(orderedIDs[range]))
    }

    func selectAll(_ songIDs: [String]) {
        if let resolver = selectAllResolver,
           songIDs.isEmpty || Set(songIDs) == selectedIDsStorage {
            resolver { [weak self] resolved in
                guard let self, self.isActive else { return }
                self.rangeBaseIDs = nil
                self.replaceSelection(with: Set(resolved))
                self.anchorID = resolved.last
            }
            return
        }
        rangeBaseIDs = nil
        replaceSelection(with: Set(songIDs))
        anchorID = songIDs.last
    }

    /// Folder rows reuse the song selection model so every downstream batch
    /// action keeps the existing queue and deletion boundaries. Selecting an
    /// additional folder unions its descendants; selecting it again removes
    /// only that folder's songs.
    func toggleGroup(_ songIDs: [String]) {
        rangeBaseIDs = nil
        let group = Set(songIDs)
        guard !group.isEmpty else { return }
        if group.isSubset(of: selectedIDsStorage) {
            remove(group)
        } else {
            add(group)
        }
        anchorID = songIDs.last
    }

    func clear() {
        rangeBaseIDs = nil
        replaceSelection(with: [])
        anchorID = nil
    }

    /// 列表内容变了（歌被删、搜索条件收窄）之后丢弃已经不在列表里的选中项，
    /// 否则批量操作会作用到用户已经看不见的歌上。
    func prune(to available: Set<String>) {
        guard !selectedIDsStorage.isEmpty else { return }
        let kept = selectedIDsStorage.intersection(available)
        guard kept.count != selectedIDsStorage.count else { return }
        rangeBaseIDs = nil
        replaceSelection(with: kept)
    }

    /// 按列表当前顺序还原成 Song，跟用户看到的顺序一致（加入队列时尤其重要）。
    func orderedSongs(in orderedIDs: [String], resolve: (String) -> Song?) -> [Song] {
        guard !selectedIDsStorage.isEmpty else { return [] }
        return orderedIDs.compactMap { selectedIDsStorage.contains($0) ? resolve($0) : nil }
    }
}
