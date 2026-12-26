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

private final class WeakSongSelectionGroupMembership {
    weak var value: SongSelectionGroupMembership?
    init(_ value: SongSelectionGroupMembership) { self.value = value }
}

private final class SongSelectionMemoryObserverBag {
    private let token: NSObjectProtocol
    init(token: NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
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
    @ObservationIgnored private let maxRetainedMemberships: Int
    @ObservationIgnored private let maxRetainedGroupMemberships: Int
    /// Weak table lets mounted rows retaining a membership (`holdsSelectionState`) share one instance while
    /// offscreen rows are automatically reclaimed by ARC instead of growing to library scale.
    @ObservationIgnored private let weakMembershipsByID = NSMapTable<NSString, SongSelectionMembership>.strongToWeakObjects()
    /// Bounded recent ring keeps transiently-read onscreen rows alive for Observation updates.
    @ObservationIgnored private var recentMemberships: [SongSelectionMembership] = []
    @ObservationIgnored private var groupSelectionIndex = LibraryFolderSelectionIndex()
    @ObservationIgnored private var weakGroupMembershipsByNodeID: [
        LibraryFolderNodeID: WeakSongSelectionGroupMembership
    ] = [:]
    @ObservationIgnored private var recentGroupMemberships: [SongSelectionGroupMembership] = []
    @ObservationIgnored private var memoryPressureObserverBag: SongSelectionMemoryObserverBag?

    /// Shift 范围选的锚点。故意不参与 Observation：它只在点击回调里读写，
    /// 让它触发行重建纯属浪费。
    @ObservationIgnored private var anchorID: String?

    /// 页面的批量操作(`songBatchActions`)登记在这里:Mac 上右键点选中的行时,菜单直接调它,
    /// 作用于全部选中的歌(`SongSelectionBatchCommands.swift`)。
    @ObservationIgnored var batchCommandHandler: SongBatchCommandHandler?

    init(
        maxRetainedMemberships: Int = 512,
        maxRetainedGroupMemberships: Int = 128
    ) {
        self.maxRetainedMemberships = max(1, maxRetainedMemberships)
        self.maxRetainedGroupMemberships = max(1, maxRetainedGroupMemberships)
        let token = NotificationCenter.default.addObserver(
            forName: .primuseMemoryPressure,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isActive, !self.hasSelection else { return }
                self.releaseMembershipCaches()
            }
        }
        memoryPressureObserverBag = SongSelectionMemoryObserverBag(token: token)
    }
}

extension SongSelectionModel {
    typealias GroupState = LibraryFolderSelectionState

    var selectedIDs: Set<String> { selectedIDsStorage }
    var isEmpty: Bool { count == 0 }
    var retainedMembershipCount: Int { recentMemberships.count }
    var retainedGroupMembershipCount: Int { recentGroupMemberships.count }
    var registeredFolderGroupCount: Int { groupSelectionIndex.registeredGroupCount }

    /// 这首歌的勾选状态还有没有人留着。
    func keepsMembership(for songID: String) -> Bool {
        weakMembershipsByID.object(forKey: songID as NSString) != nil
    }

    func contains(_ songID: String) -> Bool {
        selectedIDsStorage.contains(songID)
    }

    func membership(for songID: String) -> SongSelectionMembership {
        let key = songID as NSString
        if let existing = weakMembershipsByID.object(forKey: key) {
            existing.setSelected(selectedIDsStorage.contains(songID))
            touchRecentMembership(existing)
            return existing
        }
        let membership = SongSelectionMembership(
            songID: songID,
            isSelected: selectedIDsStorage.contains(songID)
        )
        weakMembershipsByID.setObject(membership, forKey: key)
        touchRecentMembership(membership)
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
        if let existing = weakGroupMembershipsByNodeID[nodeID]?.value {
            existing.apply(snapshot)
            touchRecentGroupMembership(existing)
            return existing
        }
        let membership = SongSelectionGroupMembership(snapshot: snapshot)
        weakGroupMembershipsByNodeID[nodeID] = WeakSongSelectionGroupMembership(membership)
        touchRecentGroupMembership(membership)
        return membership
    }

    private func touchRecentMembership(_ membership: SongSelectionMembership) {
        if let existingIndex = recentMemberships.lastIndex(where: { $0 === membership }) {
            if existingIndex != recentMemberships.count - 1 {
                recentMemberships.remove(at: existingIndex)
                recentMemberships.append(membership)
            }
            return
        }
        recentMemberships.append(membership)
        if recentMemberships.count > maxRetainedMemberships {
            recentMemberships.removeFirst(recentMemberships.count - maxRetainedMemberships)
        }
    }

    private func touchRecentGroupMembership(_ membership: SongSelectionGroupMembership) {
        if let existingIndex = recentGroupMemberships.lastIndex(where: { $0 === membership }) {
            if existingIndex != recentGroupMemberships.count - 1 {
                recentGroupMemberships.remove(at: existingIndex)
                recentGroupMemberships.append(membership)
            }
            return
        }
        recentGroupMemberships.append(membership)
        while recentGroupMemberships.count > maxRetainedGroupMemberships {
            let evictedNodeID: LibraryFolderNodeID = {
                recentGroupMemberships.removeFirst().nodeID
            }()
            if weakGroupMembershipsByNodeID[evictedNodeID]?.value == nil {
                weakGroupMembershipsByNodeID.removeValue(forKey: evictedNodeID)
                groupSelectionIndex.remove(nodeID: evictedNodeID)
            }
        }
        if weakGroupMembershipsByNodeID.count > maxRetainedGroupMemberships * 2 {
            sweepDeadGroupMemberships()
        }
    }

    private func sweepDeadGroupMemberships() {
        var deadNodes: [LibraryFolderNodeID] = []
        for (nodeID, box) in weakGroupMembershipsByNodeID where box.value == nil {
            deadNodes.append(nodeID)
        }
        for nodeID in deadNodes {
            weakGroupMembershipsByNodeID.removeValue(forKey: nodeID)
            groupSelectionIndex.remove(nodeID: nodeID)
        }
    }

    func releaseMembershipCaches() {
        recentMemberships.removeAll(keepingCapacity: false)
        weakMembershipsByID.removeAllObjects()
        recentGroupMemberships.removeAll(keepingCapacity: false)
        weakGroupMembershipsByNodeID.removeAll(keepingCapacity: false)
        groupSelectionIndex.removeAll()
    }

    /// `seed` 是长按/右键进入选择模式时那一行 —— 用户的意图显然是"先选中它"。
    func activate(seed songID: String? = nil) {
        isActive = true
        if let songID {
            replaceSelection(with: [songID])
            anchorID = songID
        }
        SongListPerformanceSignpost.selectionIntent(active: true, count: count)
    }

    /// Mac 上单击一行:只选中这一首,不进入多选(不出批量操作栏)。已经在多选里时同 `selectOnly`。
    func selectQuietly(_ songID: String) {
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
        replaceSelection(with: [])
        anchorID = nil
        releaseMembershipCaches()
        SongListPerformanceSignpost.selectionIntent(active: false, count: 0)
    }

    func toggle(_ songID: String) {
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
            weakMembershipsByID.object(forKey: songID as NSString)?
                .setSelected(selectedIDsStorage.contains(songID))
        }
        for snapshot in groupSelectionIndex.selectionDidChange(
            changedSongIDs: changedSongIDs,
            selectedSongIDs: selectedIDsStorage
        ) {
            if let membership = weakGroupMembershipsByNodeID[snapshot.nodeID]?.value {
                membership.apply(snapshot)
            } else {
                weakGroupMembershipsByNodeID.removeValue(forKey: snapshot.nodeID)
                groupSelectionIndex.remove(nodeID: snapshot.nodeID)
            }
        }
    }

    private func replaceSelection(with selectedIDs: Set<String>) {
        guard selectedIDs != selectedIDsStorage else { return }
        let changedSongIDs = selectedIDsStorage.symmetricDifference(selectedIDs)
        selectedIDsStorage = selectedIDs
        publishSelectionChange(changedSongIDs: changedSongIDs)
    }

    /// 锚点到目标之间整段纳入选中（不取消已选的其它行）。没有锚点时退化成单选。
    func selectRange(to songID: String, in orderedIDs: [String]) {
        guard let anchorID,
              let start = orderedIDs.firstIndex(of: anchorID),
              let end = orderedIDs.firstIndex(of: songID)
        else {
            toggle(songID)
            return
        }
        let range = start <= end ? start...end : end...start
        add(orderedIDs[range])
        self.anchorID = songID
    }

    func selectAll(_ songIDs: [String]) {
        replaceSelection(with: Set(songIDs))
        anchorID = songIDs.last
    }

    /// Folder rows reuse the song selection model so every downstream batch
    /// action keeps the existing queue and deletion boundaries. Selecting an
    /// additional folder unions its descendants; selecting it again removes
    /// only that folder's songs.
    func toggleGroup(_ songIDs: [String]) {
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
        replaceSelection(with: [])
        anchorID = nil
        if !isActive {
            releaseMembershipCaches()
        }
    }

    /// 列表内容变了（歌被删、搜索条件收窄）之后丢弃已经不在列表里的选中项，
    /// 否则批量操作会作用到用户已经看不见的歌上。
    func prune(to available: Set<String>) {
        recentMemberships.removeAll { !available.contains($0.songID) }
        sweepDeadGroupMemberships()
        guard !selectedIDsStorage.isEmpty else { return }
        let kept = selectedIDsStorage.intersection(available)
        guard kept.count != selectedIDsStorage.count else { return }
        replaceSelection(with: kept)
    }

    /// 按列表当前顺序还原成 Song，跟用户看到的顺序一致（加入队列时尤其重要）。
    func orderedSongs(in orderedIDs: [String], resolve: (String) -> Song?) -> [Song] {
        guard !selectedIDsStorage.isEmpty else { return [] }
        return orderedIDs.compactMap { selectedIDsStorage.contains($0) ? resolve($0) : nil }
    }
}
