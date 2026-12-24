import Foundation
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 「保持同步」的关联在这台设备上对齐服务端歌单。
///
/// 什么时候对:本地歌单成员一变(等约 5 秒、把连着的几次改动并成一次)、App 回到前台、启动完成之后。
/// 怎么对:本地成员经 `PlaylistEntryMatcher` 只取有把握对上的、换成那台服务器上的歌,和服务端歌单
/// 此刻的成员比(`ServerPlaylistMirrorReconciliation`),缺的加上,「镜像」模式下多的删掉。
/// 几台设备同时对也不会错:加歌、删歌两步连接器都会先重读一次服务端成员,已经有的不再加、
/// 已经没了的不再删。失败(离线、401、服务器出错)不弹窗,只在关联上记下原因和时间,下次触发时再试。
///
/// 曲库此刻读不了时什么都不做,也不记成失败 —— 读不到的成员不能当成「没有」,镜像模式会据此把
/// 服务器上的歌删光。
@MainActor
final class PlaylistServerLinkSync {
    static let shared = PlaylistServerLinkSync()
    static let changeDebounce: Duration = .seconds(5)
    static let launchDelay: Duration = .seconds(8)
    /// 回到前台的整轮对齐最多这么久一次。
    static let foregroundCooldown: TimeInterval = 60

    private let store: PlaylistServerLinkStore
    private var library: MusicLibrary?
    private var sourcesStore: SourcesStore?
    private var sourceManager: SourceManager?
    private var observers: [NSObjectProtocol] = []
    private var pendingLinkIDs = Set<String>()
    private var debounceTask: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var lastFullPassAt: Date?

    init(store: PlaylistServerLinkStore = .shared) {
        self.store = store
    }

    func start(library: MusicLibrary, sourcesStore: SourcesStore, sourceManager: SourceManager) {
        guard self.library == nil else { return }
        self.library = library
        self.sourcesStore = sourcesStore
        self.sourceManager = sourceManager
        store.startCloudSync()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .primusePlaylistsDidChange, object: nil, queue: nil) { [weak self] note in
            let ids = note.userInfo?["ids"] as? [String]
            Task { @MainActor in self?.playlistsDidChange(ids) }
        })
        #if os(iOS)
        let becameActive = UIApplication.didBecomeActiveNotification
        #else
        let becameActive = NSApplication.didBecomeActiveNotification
        #endif
        observers.append(center.addObserver(forName: becameActive, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.applicationDidBecomeActive() }
        })
        // 在后台启动的留到第一次打开;期间改了成员的歌单照常马上对(`playlistsDidChange`)。
        Task { @MainActor [weak self] in
            await ForegroundLaunchWork.shared.run("playlist links") { self?.enqueueAllLinks(after: Self.launchDelay) }
        }
    }

    /// 刚建立的关联马上对一次(关联到已有歌单、选了镜像时要删掉服务器上多的)。
    func reconcileSoon(linkID: String) {
        enqueue([linkID], after: .zero)
    }

    // MARK: - Triggers

    private func playlistsDidChange(_ ids: [String]?) {
        let links = store.activeLinks
        guard !links.isEmpty else { return }
        let changed = ids.map(Set.init)
        let affected = links.filter { changed?.contains($0.playlistID) ?? true }.map(\.id)
        guard !affected.isEmpty else { return }
        enqueue(Set(affected), after: Self.changeDebounce)
    }

    private func applicationDidBecomeActive() {
        if let lastFullPassAt, Date().timeIntervalSince(lastFullPassAt) < Self.foregroundCooldown { return }
        enqueueAllLinks(after: .seconds(2))
    }

    private func enqueueAllLinks(after delay: Duration) {
        let ids = Set(store.activeLinks.map(\.id))
        guard !ids.isEmpty else { return }
        lastFullPassAt = Date()
        enqueue(ids, after: delay)
    }

    private func enqueue(_ ids: Set<String>, after delay: Duration) {
        pendingLinkIDs.formUnion(ids)
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            self?.drain()
        }
    }

    /// 一次只对一条:同一条关联不会两轮交叉着改服务端歌单。对的时候又排进来的,这一轮接着对。
    private func drain() {
        guard worker == nil else { return }
        worker = Task { @MainActor [weak self] in
            guard let self else { return }
            while let id = self.pendingLinkIDs.popFirst() {
                await self.reconcile(linkID: id)
            }
            self.worker = nil
        }
    }

    // MARK: - Reconciling

    private func reconcile(linkID: String) async {
        guard let link = store.link(id: linkID),
              let library, let sourcesStore, let sourceManager else { return }
        // 别的设备建的关联、这台设备上没有那个源:不归这台设备管。
        guard let source = sourcesStore.source(id: link.sourceID), !source.isDeleted else { return }
        guard source.isEnabled, ServerPlaylistWritebackPolicy.supports(source.type) else {
            store.recordFailure(linkID: linkID, reason: String(localized: "playlist_server_link_source_unavailable"))
            return
        }
        if !library.isUsable { await library.whenUsable() }
        // 本地歌单还没到这台设备(「不喜欢」还没标过、iCloud 还没同步来)时不对:空的不等于「都删了」。
        guard let playlist = library.playlist(id: link.playlistID), !playlist.isDeleted else { return }
        guard let plans = await ServerPlaylistCopyService.plansIfReadable(
            for: [link.playlistID], target: source, library: library
        ), let plan = plans.first else { return }
        guard store.link(id: linkID) != nil else { return }

        var local: [String] = []
        var songsByItemID: [String: Song] = [:]
        for entry in plan.entries {
            guard let song = entry.match,
                  let itemID = ServerPlaylistWritebackPolicy.songID(fromConnectorPath: song.filePath, sourceType: source.type)
            else { continue }
            local.append(itemID)
            if songsByItemID[itemID] == nil { songsByItemID[itemID] = song }
        }
        let supportsRemoving = ServerPlaylistWritebackPolicy.supportsRemoving(source.type)
        let mode = PlaylistServerLinkPolicy.effectiveMode(link.mode, supportsRemoving: supportsRemoving)
        // 这台设备看全了本地成员才删:还有 iCloud 同步来、没对上的身份,或者有成员此刻看不见
        // (所在的源停用了),就不知道它们在服务器上对应哪首,这一轮只加不删。
        let localIsComplete = library.pendingSongIdentities(forPlaylist: link.playlistID).isEmpty
            && plan.entries.count >= library.rawSongIDs(forPlaylist: link.playlistID).count
        let context = "Playlist server link playlist=\(LogRedactionPolicy.digest(link.playlistID)) source=\(LogRedactionPolicy.digest(source.id)) mode=\(mode.rawValue)"
        do {
            // 能删歌的服务器(Subsonic 系)先按原样读一次服务端成员;只能追加的不用读 ——
            // 加歌那一步连接器自己会先读一次、跳过已经有的。
            let server = supportsRemoving
                ? try await sourceManager.serverPlaylistForReordering(id: link.serverPlaylistID, source: source).trackIDs
                : []
            guard let reconciled = ServerPlaylistMirrorReconciliation.plan(
                local: local, server: server, mode: mode, localIsComplete: localIsComplete
            ) else { return }
            var added = 0
            var removed = 0
            let songs = reconciled.toAdd.compactMap { songsByItemID[$0] }
            if !songs.isEmpty {
                let (refreshed, skipped) = try await sourceManager.appendSongs(
                    songs, toServerPlaylist: link.serverPlaylistID, source: source
                )
                ServerPlaylistMirror.applyAppended(refreshed, source: source, library: library)
                added = songs.count - skipped
            }
            if !reconciled.toRemove.isEmpty {
                switch try await sourceManager.removeItems(
                    Set(reconciled.toRemove), fromServerPlaylist: link.serverPlaylistID, source: source
                ) {
                case .updated(let refreshed):
                    ServerPlaylistMirror.applyAppended(refreshed, source: source, library: library)
                    removed = reconciled.toRemove.count
                case .readOnly(let current):
                    ServerPlaylistMirror.applyAppended(current, source: source, library: library)
                    throw ServerPlaylistAppendError.readOnly
                }
            }
            plog("\(context) stage=reconcile result=complete added=\(added) removed=\(removed) complete=\(localIsComplete)")
            guard store.link(id: linkID) != nil else { return }
            store.recordSuccess(linkID: linkID, added: added, removed: removed)
        } catch is CancellationError {
            plog("\(context) stage=reconcile result=cancelled")
        } catch {
            plog("\(context) stage=reconcile result=failed \(LogRedactionPolicy.errorSummary(error))")
            guard store.link(id: linkID) != nil else { return }
            store.recordFailure(linkID: linkID, reason: SourceErrorPresentation.userFacingDescription(error))
        }
    }
}
