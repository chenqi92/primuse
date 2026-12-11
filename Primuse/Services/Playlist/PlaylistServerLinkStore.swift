import Foundation
import PrimuseKit

/// 「保持同步」的关联(`PlaylistServerLink`)存在哪里。
///
/// 关联本身是一份很小的设置(上限见 `PlaylistServerLinkDocument`),本机存在 UserDefaults,
/// 随「设置」这一路 iCloud 键值同步到别的 iPhone、iPad、Mac:做法同专辑分类(`ReleaseCategoryCloudSync`),
/// 云端那份变了就按条取晚改的合进来,本机有云端没有的再推上去。每条关联在这台设备上最近一次
/// 对齐的结果只存在本机。
@MainActor
@Observable
final class PlaylistServerLinkStore {
    private(set) var document: PlaylistServerLinkDocument
    private(set) var statuses: [String: PlaylistServerLinkStatus]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let syncsThroughICloud: Bool
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var isCloudSyncStarted = false
    /// 第一次读到云端之前不推,免得把本机一份旧的当成云端那份盖上去。
    @ObservationIgnored private var isAwaitingCloudRead = true

    init(defaults: UserDefaults = .standard, syncsThroughICloud: Bool = true) {
        self.defaults = defaults
        self.syncsThroughICloud = syncsThroughICloud
        document = PlaylistServerLinkDocument.decode(defaults.data(forKey: Self.localKey)) ?? PlaylistServerLinkDocument()
        statuses = defaults.data(forKey: Self.statusKey)
            .flatMap { try? JSONDecoder().decode([String: PlaylistServerLinkStatus].self, from: $0) } ?? [:]
    }
}

extension PlaylistServerLinkStore {
    static let shared = PlaylistServerLinkStore()
    /// 本机那一份。
    static let localKey = "primuse.playlistServerLinks.local.v1"
    /// 和键值存储互相镜像的那一份(最近一次见到或推出的云端那份)。
    static let cloudKey = "primuse.playlistServerLinks.v1"
    static let statusKey = "primuse.playlistServerLinkStatuses.v1"
    private static let cloudPushDelay: Duration = .seconds(2)

    func startCloudSync() {
        guard syncsThroughICloud, !isCloudSyncStarted else { return }
        isCloudSyncStarted = true
        CloudKVSSync.shared.registerMerging(key: Self.cloudKey) { [weak self] in
            self?.settle()
        }
        Task { @MainActor [weak self] in
            await CloudKVSSync.shared.synchronizePendingChanges()
            self?.isAwaitingCloudRead = false
            self?.settle()
        }
    }

    // MARK: - Reading

    var activeLinks: [PlaylistServerLink] { document.activeLinks }
    var canAddLink: Bool { document.canAddLink }

    func links(forPlaylist playlistID: String) -> [PlaylistServerLink] {
        document.activeLinks(forPlaylist: playlistID)
    }

    func link(id: String) -> PlaylistServerLink? {
        document.links.first { $0.id == id && !$0.isRemoved }
    }

    func status(forLink id: String) -> PlaylistServerLinkStatus? { statuses[id] }

    // MARK: - Editing

    /// 建立关联;开着的已经满了时返回 false,什么都不改。
    @discardableResult
    func add(_ link: PlaylistServerLink) -> Bool {
        guard let next = document.upserting(link) else { return false }
        statuses[link.id] = nil
        saveStatuses()
        save(next)
        return true
    }

    func remove(linkID: String) {
        let next = document.removing(linkID: linkID, at: Date())
        guard next != document else { return }
        statuses[linkID] = nil
        saveStatuses()
        save(next)
    }

    func recordSuccess(linkID: String, added: Int, removed: Int) {
        statuses[linkID] = (statuses[linkID] ?? PlaylistServerLinkStatus()).succeeded(at: Date(), added: added, removed: removed)
        saveStatuses()
    }

    func recordFailure(linkID: String, reason: String) {
        statuses[linkID] = (statuses[linkID] ?? PlaylistServerLinkStatus()).failed(at: Date(), reason: reason)
        saveStatuses()
    }

    // MARK: - Persistence

    private func save(_ next: PlaylistServerLinkDocument) {
        document = next
        defaults.set(next.encoded(), forKey: Self.localKey)
        schedulePush()
    }

    private func saveStatuses() {
        let live = Set(document.activeLinks.map(\.id))
        statuses = statuses.filter { live.contains($0.key) }
        defaults.set(try? JSONEncoder().encode(statuses), forKey: Self.statusKey)
    }

    private func schedulePush() {
        guard syncsThroughICloud else { return }
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.cloudPushDelay)
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    /// 云端那份合进来;合出云端没有的再推上去。
    private func settle() {
        guard syncsThroughICloud, CloudSyncChannel.isEnabled(.settings, defaults: defaults) else { return }
        let remote = PlaylistServerLinkDocument.decode(defaults.data(forKey: Self.cloudKey))
        let merged = PlaylistServerLinkDocument.merged(document, remote ?? PlaylistServerLinkDocument())
        if merged != document {
            document = merged
            defaults.set(merged.encoded(), forKey: Self.localKey)
            plog("☁️ Playlist server links merged from iCloud links=\(merged.activeLinks.count)")
        }
        guard !isAwaitingCloudRead, merged != remote, let data = merged.encoded() else { return }
        defaults.set(data, forKey: Self.cloudKey)
        CloudKVSSync.shared.markChanged(key: Self.cloudKey)
    }
}
