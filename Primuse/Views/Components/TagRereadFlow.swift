import PrimuseKit
import SwiftUI

/// 「重新读取文件标签」从点下去到开始读:读不读得了、有几首、要不要先问一声。文件夹、整个音乐源、专辑和多选共用。
/// 读不了的入口照样点得动,点了说原因。读的进度在音乐源页、文件夹页和标签检查页(`TagRereadProgressRow`)。
@MainActor
struct TagRereadFlow {
    let library: MusicLibrary
    let sourcesStore: SourcesStore
    let sourceManager: SourceManager
    let backfill: MetadataBackfillService

    enum Target {
        case source(MusicSource)
        /// 连同子文件夹。音乐源的根就是整个源。
        case folder(LibraryFolderNode, LibraryFolderIndex?)
        case album(Album)
        /// 选中的几首,只要 id:全选时可能有几十万首。
        case songs([String])
    }

    /// 挑好、数好的一次。
    struct Plan {
        /// 文件夹、音乐源的名字;选中的几首没有。
        let name: String?
        /// 一个音乐源一份:同一张专辑的歌可能在两个源里。
        let orders: [TagRereadOrder]
        /// 在这个范围里、但读不了的(CUE 分轨、流地址、标签由服务器给的)。
        let leftOut: Int
        let asksFirst: Bool

        var songCount: Int { orders.reduce(0) { $0 + $1.ids.count } }
    }

    enum Outcome {
        case ready(Plan)
        case tagsComeFromTheServer(MusicSource)
        case turnedOff(MusicSource)
        case offline(MusicSource)
        /// 同一处点过、还没读完。哪个音乐源的那一批。
        case alreadyReading(sourceID: String)
        case nothingToRead
        /// 曲库此刻读不出来,不是「没有歌」。
        case unanswered
    }

    // MARK: Planning

    func plan(_ target: Target) async -> Outcome {
        var name: String?
        var requests: [Request] = []
        var picked: (ids: [String], origin: String)?
        // 文件夹、整个源不知道有多少首:数清楚、点头了才读。
        var asksFirst = false
        switch target {
        case .source(let source):
            name = source.name
            requests = [Request(source: source, origin: Self.wholeSource, scope: .source)]
            asksFirst = true
        case .folder(let node, let index):
            name = HomeDiscoveryText.folderTitle(node)
            guard let source = sourcesStore.source(id: node.sourceID) else { return .nothingToRead }
            asksFirst = true
            if node.kind == .source {
                requests = [Request(source: source, origin: Self.wholeSource, scope: .source)]
            } else {
                guard let index else { return .unanswered }
                let origin = "folder:\(node.id.kind.rawValue):\(node.id.normalizedRelativePath)"
                requests = [Request(source: source, origin: origin, scope: .folder(node.id, index))]
            }
        case .album(let album):
            name = album.displayTitle
            guard let songs = await library.albumSongsOffTheMain(album.id) else { return .unanswered }
            picked = (songs.map(\.id), "album:\(album.id)")
        case .songs(let ids):
            let fingerprint = await Self.fingerprint(of: ids)
            picked = (ids, "songs:\(fingerprint)")
        }
        var leftOut = 0
        if let picked {
            guard let split = await library.songIDsBySource(picked.ids) else { return .unanswered }
            leftOut = picked.ids.count
            for part in split {
                // 认不出音乐源的(系统资料库里的)没有文件可读。
                guard let source = sourcesStore.source(id: part.sourceID) else { continue }
                requests.append(Request(source: source, origin: picked.origin, scope: .songs(part.ids)))
                leftOut -= part.ids.count
            }
        }

        var readable: [Request] = []
        var refusal: Outcome?
        for request in requests {
            let source = request.source
            let answer = TagRereadPolicy.answer(
                for: source.type, isEnabled: source.isEnabled, isOffline: sourceManager.isSourceManuallyOffline(source)
            )
            let reason: Outcome
            switch answer {
            case .readable:
                readable.append(request)
                continue
            case .tagsComeFromTheServer: reason = .tagsComeFromTheServer(source)
            case .turnedOff: reason = .turnedOff(source)
            case .offline: reason = .offline(source)
            }
            if refusal == nil { refusal = reason }
            if case .songs(let ids) = request.scope { leftOut += ids.count }
        }
        guard !readable.isEmpty else { return refusal ?? .nothingToRead }
        if readable.allSatisfy({ backfill.isTagRereadListed(origin: $0.origin, sourceID: $0.source.id) }) {
            return .alreadyReading(sourceID: readable[0].source.id)
        }

        var orders: [TagRereadOrder] = []
        var alreadyListed = 0
        for request in readable {
            let sourceID = request.source.id
            guard let selection = await library.tagRereadSelection(
                in: request.scope, sourceID: sourceID, journal: backfill.tagRereadJournal,
                pending: backfill.pendingTagRereadParts(sourceID: sourceID)
            ) else { return .unanswered }
            leftOut += selection.tally.withoutOwnTags
            alreadyListed += selection.tally.alreadyListed
            if selection.ids.count > 0 {
                orders.append(TagRereadOrder(sourceID: sourceID, origin: request.origin, ids: selection.ids))
            }
        }
        guard !orders.isEmpty else {
            return alreadyListed > 0 ? .alreadyReading(sourceID: readable[0].source.id) : .nothingToRead
        }
        return .ready(Plan(
            name: name, orders: orders, leftOut: leftOut,
            asksFirst: asksFirst || orders.contains(where: \.isLarge)
        ))
    }

    /// 交给服务读。返回 false:这一会儿里同一处已经点过了。
    @discardableResult
    func start(_ plan: Plan) -> Bool {
        var started = false
        for order in plan.orders where backfill.enqueueTagReread(order) { started = true }
        return started
    }

    private struct Request {
        let source: MusicSource
        let origin: String
        let scope: LibraryTagRereadScope
    }

    private static let wholeSource = "source"

    /// 同样的几首再点一次认得出来,不看先后。
    nonisolated private static func fingerprint(of ids: [String]) async -> Int {
        ids.reduce(0) { $0 ^ $1.hashValue }
    }
}

// MARK: - 界面

extension TagRereadFlow {
    private static let toastKey = "tags.reread"
    private static var current: Task<Void, Never>?

    /// 菜单里点了「重新读取文件标签」。前一次还在数的换成这一次。`started`:真的开始读了才调。
    static func run(_ target: Target, started: @escaping @MainActor () -> Void = {}) {
        let services = AppServices.shared
        let flow = TagRereadFlow(
            library: services.musicLibrary, sourcesStore: services.sourcesStore,
            sourceManager: services.sourceManager, backfill: services.metadataBackfill
        )
        current?.cancel()
        current = Task { await flow.perform(target, started: started) }
    }

    /// 启动时装一次:一批读完了说一声;上次退出 App 时没读完的,等启动忙完了接着读。
    static func attach(to backfill: MetadataBackfillService) {
        backfill.tagRereadFinishedHandler = { [weak backfill] sourceID, batch in
            backfill?.markUserTagRereadResultAnnounced(sourceID: sourceID)
            show(
                TagRereadText.status(batch, hold: nil),
                systemImage: batch.failed > 0 ? "exclamationmark.triangle" : "checkmark.circle", duration: 6
            )
        }
        backfill.library.onUsable { [weak backfill] in
            Task { await backfill?.restoreTagRereads(after: .seconds(10)) }
        }
    }

    private func perform(_ target: Target, started: @escaping @MainActor () -> Void) async {
        // 几十万首要数一会儿;很快就数完的不闪这一下。
        let counting = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            PMToastPresenter.shared.show(PMToastItem(
                key: Self.toastKey, message: String(localized: "tag_reread_counting"), showsProgress: true, duration: nil
            ))
        }
        let outcome = await plan(target)
        counting.cancel()
        PMToastPresenter.shared.dismiss(key: Self.toastKey)
        guard !Task.isCancelled else { return }
        switch outcome {
        case .ready(let plan) where plan.asksFirst:
            await ask(String(localized: "reread_song_tags"), TagRereadText.confirmation(plan), actions: [
                SystemPrompt.Action(title: String(localized: "start_scrape")) { begin(plan, started: started) },
                SystemPrompt.Action(title: String(localized: "cancel"), role: .cancel),
            ])
        case .ready(let plan):
            begin(plan, started: started)
        case .tagsComeFromTheServer(let source):
            await explain(String(format: String(localized: "tag_reread_server_tags_format"), source.name))
        case .turnedOff(let source):
            await explain(source.name + "\n" + String(localized: "playback_error_source_disabled"))
        case .offline(let source):
            await askToGoOnline(source) { Self.run(target, started: started) }
        case .alreadyReading(let sourceID):
            sayAlreadyListed(sourceID)
        case .nothingToRead:
            await explain(String(localized: "tag_reread_nothing_to_read"))
        case .unanswered:
            LibraryReadFailureNotice.show()
        }
    }

    private func begin(_ plan: Plan, started: @MainActor () -> Void) {
        guard let sourceID = plan.orders.first?.sourceID else { return }
        guard start(plan) else { return sayAlreadyListed(sourceID) }
        started()
        guard let batch = backfill.userTagReread(forSource: sourceID) else { return }
        Self.show(TagRereadText.status(batch, hold: backfill.currentTagRereadHold(sourceID: sourceID)), systemImage: "tag")
    }

    /// 同一处又点了一次。正读着就说在读;暂停着的说停在第几首,不说成在读。
    private func sayAlreadyListed(_ sourceID: String) {
        let batch = backfill.userTagReread(forSource: sourceID)
        Self.show(
            batch.flatMap { $0.phase == .paused ? TagRereadText.status($0, hold: nil) : nil }
                ?? String(localized: "tag_reread_already_listed"),
            systemImage: "tag"
        )
    }

    private func askToGoOnline(_ source: MusicSource, then proceed: @escaping @MainActor () -> Void) async {
        let isGlobal = sourceManager.isGlobalOfflineMode
        let title = String(localized: "source_card_status_offline_mode")
        let goOnline = isGlobal
            ? String(localized: "offline_mode_turn_off_global") : String(localized: "offline_mode_go_online_source")
        await ask(title, String(localized: "offline_mode_desc"), actions: [
            SystemPrompt.Action(title: goOnline) {
                // 全局和单源两个开关任一开着都算离线,只关一个还是读不了。
                if isGlobal { sourceManager.setGlobalOfflineMode(false) }
                sourceManager.setSourceManuallyOffline(false, sourceID: source.id)
                proceed()
            },
            SystemPrompt.Action(title: String(localized: "cancel"), role: .cancel),
        ])
    }

    private func explain(_ message: String) async {
        await ask(String(localized: "reread_song_tags"), message, actions: [
            SystemPrompt.Action(title: String(localized: "ok"), role: .cancel),
        ])
    }

    /// 刚点的那个菜单收完再弹,不和它抢。
    private func ask(_ title: String, _ message: String, actions: [SystemPrompt.Action]) async {
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        SystemPrompt.present(title: title, message: message, actions: actions)
    }

    private static func show(_ message: String, systemImage: String, duration: TimeInterval = 4) {
        PMToastPresenter.shared.show(PMToastItem(
            key: toastKey, message: message, systemImage: systemImage, duration: duration
        ))
    }
}

/// 菜单里的「重新读取文件标签」。自己不读环境:工具栏菜单、长按菜单的内容在另一个宿主里求值,拿不到。
struct TagRereadMenuButton: View {
    let target: TagRereadFlow.Target

    var body: some View {
        Button { TagRereadFlow.run(target) } label: {
            Label("reread_song_tags", systemImage: "tag")
        }
        .accessibilityIdentifier("tags.reread")
    }
}

// MARK: - 文字与进度

enum TagRereadText {
    /// 开始之前说清楚:哪里、几首、读什么、什么不会变。
    @MainActor
    static func confirmation(_ plan: TagRereadFlow.Plan) -> String {
        let songs = LibraryCountText.songs(plan.songCount)
        var parts = [
            [plan.name, songs].compactMap { $0 }.joined(separator: " · "),
            String(localized: "tag_reread_confirm_message"),
        ]
        if plan.leftOut > 0 {
            parts.append(String(format: String(localized: "tag_reread_left_out_format"), LibraryCountText.songs(plan.leftOut)))
        }
        if plan.orders.contains(where: \.isLarge) { parts.append(String(localized: "tag_reread_large_note")) }
        return parts.joined(separator: "\n\n")
    }

    /// 这一批读到哪里。停着等的时候说在等什么。
    static func status(_ batch: MetadataTagRereadQueue, hold: TagRereadHold?) -> String {
        switch batch.phase {
        case .cancelled:
            return String(format: String(localized: "metadata_reread_cancelled_format"), Int64(batch.completed))
        case .finished:
            return String(
                format: String(localized: "metadata_status_reread_result_format"),
                Int64(batch.completed), Int64(batch.failed), Int64(batch.skipped)
            )
        case .paused:
            return String(
                format: String(localized: "metadata_reread_paused_format"), Int64(batch.processed), Int64(batch.total)
            )
        case .running, .suspended:
            let progress = String(
                format: String(localized: "metadata_status_reread_progress_format"),
                Int64(batch.processed), Int64(batch.total)
            )
            return [hold.flatMap(text(for:)), progress].compactMap { $0 }.joined(separator: " · ")
        }
    }

    private static func text(for hold: TagRereadHold) -> String? {
        switch hold {
        case .waitingForWiFi: String(localized: "backfill_waiting_for_wifi")
        case .offlineMode: String(localized: "source_card_status_offline_mode")
        case .sourceTurnedOff: String(localized: "source_disabled_on_this_device")
        case .sourceUnreachable: String(localized: "metadata_status_state_source_unavailable")
        case .libraryNotReady: nil
        }
    }
}

/// 一个音乐源正在重读的那一批:读到第几首、在等什么,暂停、继续、取消。
struct TagRereadProgressRow: View {
    let sourceID: String

    @Environment(MetadataBackfillService.self) private var backfill

    var body: some View {
        if let batch = backfill.userTagReread(forSource: sourceID) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(verbatim: TagRereadText.status(batch, hold: backfill.tagRereadHolds[sourceID]))
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    controls(batch)
                }
                if batch.isActive, batch.total > 0 {
                    ProgressView(value: Double(batch.processed), total: Double(max(1, batch.total)))
                        .progressViewStyle(.linear)
                }
                if backfill.userTagRereadStoppedByItself(forSource: sourceID) {
                    Text("tag_reread_stopped_note")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// 在读: 暂停 / 取消; 暂停了: 继续 / 取消; 结束或取消了: 收起这张卡片。
    /// 被系统打断(退到后台)的仍按在读显示, 回到前台会自己接着读。
    @ViewBuilder
    private func controls(_ batch: MetadataTagRereadQueue) -> some View {
        if batch.isActive {
            if batch.phase == .paused {
                Button("metadata_reread_resume") { backfill.resumeUserTagReread(sourceID: sourceID) }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
            } else {
                Button("pause") { backfill.pauseUserTagReread(sourceID: sourceID) }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
            }
            Button("cancel") { backfill.cancelUserTagReread(sourceID: sourceID) }
                .buttonStyle(.borderless)
                .font(.caption.weight(.semibold))
        } else {
            Button {
                backfill.dismissUserTagReread(sourceID: sourceID)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("close"))
        }
    }
}

/// 文件夹页、音乐源页上的同一条:只在读着、停着的时候有,读完了由提示条说。
struct TagRereadStrip: View {
    let sourceID: String

    @Environment(MetadataBackfillService.self) private var backfill

    var body: some View {
        if backfill.userTagReread(forSource: sourceID)?.isActive == true {
            TagRereadProgressRow(sourceID: sourceID)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .accessibilityIdentifier("tags.reread.progress")
        }
    }
}
