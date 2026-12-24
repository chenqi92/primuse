import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

// Mac 列表的多选:⌘ 点、⇧ 点进入多选,右键点选中的行时菜单作用于全部选中的歌,⌘A 全选。
// 选择本身仍是 `SongSelectionModel`;批量动作仍由页面的 `songBatchActions` 做(它管着弹窗、确认框),
// 这里只是把它登记到选择模型上,让行的右键菜单也能调到。

/// 右键菜单在多选时给的批量动作(以单曲菜单里已有的为准)。
enum SongBatchCommand: Hashable, CaseIterable, Sendable {
    case play
    case insertNext
    case addToQueue
    case addToPlaylist
    case like
    case removeFromPlaylist
    case deselectAll

    var titleKey: LocalizedStringKey {
        switch self {
        case .play: "play"
        case .insertNext: "insert_next"
        case .addToQueue: "add_to_queue"
        case .addToPlaylist: "add_to_playlist"
        case .like: "a11y_like"
        case .removeFromPlaylist: "remove_from_playlist"
        case .deselectAll: "batch_deselect_all"
        }
    }

    var localizedTitle: String {
        switch self {
        case .play: String(localized: "play")
        case .insertNext: String(localized: "insert_next")
        case .addToQueue: String(localized: "add_to_queue")
        case .addToPlaylist: String(localized: "add_to_playlist")
        case .like: String(localized: "a11y_like")
        case .removeFromPlaylist: String(localized: "remove_from_playlist")
        case .deselectAll: String(localized: "batch_deselect_all")
        }
    }

    var systemImage: String {
        switch self {
        case .play: "play.fill"
        case .insertNext: "text.line.first.and.arrowtriangle.forward"
        case .addToQueue: "text.line.last.and.arrowtriangle.forward"
        case .addToPlaylist: "text.badge.plus"
        case .like: LikeSymbolStyle.current.outline
        case .removeFromPlaylist: "minus.circle"
        case .deselectAll: "circle.dashed"
        }
    }

    /// 菜单里分几段:播放与入队一段,歌单与喜欢一段,移除一段,取消选择最后。
    var menuSection: Int {
        switch self {
        case .play, .insertNext, .addToQueue: 0
        case .addToPlaylist, .like: 1
        case .removeFromPlaylist: 2
        case .deselectAll: 3
        }
    }
}

/// 页面登记给选择模型的批量动作。`token` 认出是哪一次登记:页面消失时只撤自己登记的那一份。
struct SongBatchCommandHandler {
    let token: UUID
    let available: Set<SongBatchCommand>
    /// Mac 右键菜单「添加到歌单」直接展开歌单时,点一个歌单把选中的歌加进去。
    var quickAdd: SongBatchQuickAdd?
    let perform: @MainActor (SongBatchCommand) -> Void
}

/// Mac 列表里点一行该做什么(同 Finder、「音乐」App 与 Spotify)。
///
/// 「单击歌曲」设为选中(默认,`SongRowClickBehavior.select`)时:单击只选中这一首、不进多选,⌘ 点增减、
/// ⇧ 点从锚点连选,选到两首及以上才进多选;双击播放。设为播放时照旧:单击就播放,⌘ 点、⇧ 点进入多选并选中这一行。
/// 多选中两种设置一样:单击只选这一行、⌘ 点增减、⇧ 点连选,双击播放。
enum SongSelectionDesktopClick: Equatable, Sendable {
    /// 行自己的动作,一般是播放。
    case rowAction
    case beginSelection
    case selectOnly
    /// 只选中这一首,不进多选。
    case selectQuietly
    case toggle
    case extendRange
    /// 什么也不做:「单击就播放」时双击的第二下,第一下已经开播了。
    case ignore

    static func resolve(
        isSelecting: Bool,
        command: Bool,
        shift: Bool,
        clickSelects: Bool = false,
        clickCount: Int = 1
    ) -> Self {
        if clickCount >= 2, !command, !shift {
            return isSelecting || clickSelects ? .rowAction : .ignore
        }
        if isSelecting || clickSelects {
            if shift { return .extendRange }
            if command { return .toggle }
            return isSelecting ? .selectOnly : .selectQuietly
        }
        return command || shift ? .beginSelection : .rowAction
    }
}

@MainActor
extension SongSelectionModel {
    /// 选中的超过这么多首时,批量动作按 id 交给播放器、曲库(它们在主线程外筛、读),或先在主线程外把歌读出来,
    /// 不在主线程逐首同步读目录。
    static let offMainResolutionThreshold = 200

    /// 选中的歌按列表的先后排好的 id。只在内存里比 id,不读目录;不在列表里的选中项不算。
    func orderedSelectedIDs(in orderedIDs: [String]) -> [String] {
        guard !isEmpty else { return [] }
        var result: [String] = []
        result.reserveCapacity(min(count, orderedIDs.count))
        var seen = Set<String>()
        for id in orderedIDs where contains(id) && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    /// 右键点在这一行上时菜单要不要换成「所选的几首」那一组:多选中、选了不止一首、这一行就在选中的里面。
    func batchMenuApplies(to songID: String) -> Bool {
        isActive && count > 1 && contains(songID) && batchCommandHandler != nil
    }

    var availableBatchCommands: [SongBatchCommand] {
        guard let handler = batchCommandHandler else { return [] }
        return SongBatchCommand.allCases.filter { handler.available.contains($0) }
    }

    func performBatchCommand(_ command: SongBatchCommand) {
        guard let handler = batchCommandHandler, handler.available.contains(command) else { return }
        handler.perform(command)
    }

    func registerBatchCommands(_ handler: SongBatchCommandHandler) {
        batchCommandHandler = handler
    }

    /// 只撤自己登记的那一份(同一个选择模型可能先后挂在两层页面上)。
    func unregisterBatchCommands(token: UUID) {
        guard batchCommandHandler?.token == token else { return }
        batchCommandHandler = nil
    }

    /// 按 `SongSelectionDesktopClick` 改选择。`rowAction` 不动选择,返回 false 交给行自己处理。
    @discardableResult
    func apply(_ click: SongSelectionDesktopClick, songID: String, orderedIDs: () -> [String]) -> Bool {
        switch click {
        case .rowAction:
            return false
        case .ignore:
            break
        case .beginSelection:
            activate(seed: songID)
        case .selectOnly:
            selectOnly(songID)
        case .selectQuietly:
            selectQuietly(songID)
        case .toggle:
            toggle(songID)
            promoteToBatchIfNeeded()
        case .extendRange:
            selectRange(to: songID, in: orderedIDs())
            promoteToBatchIfNeeded()
        }
        return true
    }
}

/// 页面批量操作登记给选择模型的那一份:页面自己做的几件(入队带回执、加入歌单、从歌单移除)交进来,
/// 播放、喜欢按 id 直接做(主线程外筛、读)。只按页面的上下文定给哪几项,不在建菜单时读歌。
@MainActor
struct SongBatchCommandRouting {
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]
    let library: MusicLibrary
    let player: AudioPlayerService
    let insertNext: () -> Void
    let addToQueue: () -> Void
    let addToPlaylist: () -> Void
    let removeFromPlaylist: (() -> Void)?

    /// 给哪几项:都给,只有「从歌单移除」要页面能从这张歌单移除。
    static func availableCommands(removesFromPlaylist: Bool) -> Set<SongBatchCommand> {
        var commands: Set<SongBatchCommand> = [.play, .insertNext, .addToQueue, .addToPlaylist, .like, .deselectAll]
        if removesFromPlaylist { commands.insert(.removeFromPlaylist) }
        return commands
    }

    func handler(token: UUID) -> SongBatchCommandHandler {
        SongBatchCommandHandler(
            token: token, available: Self.availableCommands(removesFromPlaylist: removeFromPlaylist != nil),
            quickAdd: SongBatchQuickAdd(library: library) { [selection, orderedIDs, library] playlist in
                PlaylistQuickAdd.add(songIDs: selection.orderedSelectedIDs(in: orderedIDs()), to: playlist, library: library)
            }
        ) { command in perform(command) }
    }

    func perform(_ command: SongBatchCommand) {
        switch command {
        case .play:
            let ids = selection.orderedSelectedIDs(in: orderedIDs())
            guard !ids.isEmpty else { return }
            Task { await player.play(queueIDs: ids) }
        case .insertNext: insertNext()
        case .addToQueue: addToQueue()
        case .addToPlaylist: addToPlaylist()
        case .like:
            let ids = selection.orderedSelectedIDs(in: orderedIDs())
            if !ids.isEmpty { library.likeSongs(ids) }
        case .removeFromPlaylist: removeFromPlaylist?()
        case .deselectAll: selection.clear()
        }
    }
}

/// 批量动作要的「选中的歌」。少的时候当场按页面的 `resolve` 取(原来的做法);超过
/// `offMainResolutionThreshold` 首时先在主线程里按列表先后排好 id(只比 id),再在主线程外从曲库目录分批读,
/// 读完回到主线程交给 `body`——不在主线程逐首同步读目录。目录此刻读不了时提示一句,不当成「没有歌」。
@MainActor
enum SongBatchSelectionResolver {
    static func isLarge(_ selection: SongSelectionModel) -> Bool {
        selection.count > SongSelectionModel.offMainResolutionThreshold
    }

    /// 选中的多时按列表先后排好的 id(交给按 id 的入队、播放接口);不多或为空时 nil,照原来逐首取歌。
    static func largeSelectionIDs(_ selection: SongSelectionModel, orderedIDs: () -> [String]) -> [String]? {
        guard isLarge(selection) else { return nil }
        let ids = selection.orderedSelectedIDs(in: orderedIDs())
        return ids.isEmpty ? nil : ids
    }

    /// 移除前按歌筛一遍(与操作条只列可做的几项同一口径):Apple Music 资料库的歌不从本机移除,
    /// 文件分段(CUE 分轨)不只从资料库移除。删源文件另有自己的分拣。
    static func eligibleForRemoval(_ songs: [Song], mode: SongBatchRemovalService.Mode) -> [Song] {
        switch mode {
        case .libraryOnly:
            songs.filter { $0.sourceID != AppleMusicLibraryIdentity.sourceID && !SourceFileDeletionPolicy.isFileSegment($0) }
        case .deviceLocal:
            songs.filter { $0.sourceID != AppleMusicLibraryIdentity.sourceID }
        case .sourceFiles:
            songs
        }
    }

    /// 服务端曲库的封面由服务器管,刮削不换它们:给的全是这种歌时不列「替换已有封面」。
    static func canReplaceCovers(_ songs: [Song], in sources: SourcesStore) -> Bool {
        songs.contains { sources.source(id: $0.sourceID)?.type.isServerLibrary != true }
    }

    static func withSongs(
        selection: SongSelectionModel,
        orderedIDs: () -> [String],
        resolve: (String) -> Song?,
        library: MusicLibrary,
        _ body: @escaping @MainActor ([Song]) -> Void
    ) {
        guard isLarge(selection), let reader = library.readableCatalogReader else {
            let songs = selection.orderedSongs(in: orderedIDs(), resolve: resolve)
            if !songs.isEmpty { body(songs) }
            return
        }
        let ids = selection.orderedSelectedIDs(in: orderedIDs())
        guard !ids.isEmpty else { return }
        Task { @MainActor in
            let songs = try? await reader.songsChunked(ids: ids, scope: .visible)
            guard let songs else {
                LibraryReadFailureNotice.show()
                return
            }
            if !songs.isEmpty { body(songs) }
        }
    }
}

/// 行的右键菜单:Mac 上多选中右键点在选中的行上(且选了不止一首)时给「所选的几首」那一组,否则给这一行自己的菜单
/// (iPhone、iPad 照旧是这一行自己的)。单独成一个视图,选择的计数只在建菜单时读,不让每一行都跟着选择变化重画。
struct SongSelectionAwareContextMenu<Single: View>: View {
    let selection: SongSelectionModel?
    let songID: String
    @ViewBuilder let single: () -> Single

    var body: some View {
        #if os(macOS)
        if let selection, selection.batchMenuApplies(to: songID) {
            SongSelectionContextMenuItems(selection: selection)
        } else {
            single()
        }
        #else
        single()
        #endif
    }
}

#if os(macOS)

/// Mac 多选时钉在页面顶上的操作条(原来写在 `SongBatchActionsModifier` 里,搬出来内容不变)。
struct MacSongBatchActionBar<MoreActions: View>: View {
    let selection: SongSelectionModel
    let queueFeedback: String?
    let orderedIDs: () -> [String]
    let onAddToPlaylist: () -> Void
    let onInsertNext: () -> Void
    let onAddToQueue: () -> Void
    @ViewBuilder let moreActions: () -> MoreActions

    var body: some View {
        HStack(spacing: 10) {
            Button {
                selection.deactivate()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .background(PMColor.glassBtn, in: .circle)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("done"))

            Text(verbatim: String(
                format: String(localized: "batch_selected_count_format"),
                selection.count
            ))
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .contentTransition(.numericText(value: Double(selection.count)))
            .pmAnimation(.control, value: selection.count)

            Button("batch_select_all") {
                selection.selectAll(orderedIDs())
            }
            .buttonStyle(.borderless)
            .controlSize(.small)

            if !selection.isEmpty {
                Button("batch_deselect_all") {
                    selection.clear()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }

            Divider()
                .frame(height: 20)

            Button(action: onAddToPlaylist) {
                Label("add_to_playlist", systemImage: "text.badge.plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("batchAction.addToPlaylist")

            Button {
                onInsertNext()
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("batchAction.insertNext")

            Button {
                onAddToQueue()
            } label: {
                Label {
                    queueFeedback.map { Text(verbatim: $0) } ?? Text("add_to_queue")
                } icon: {
                    Image(systemName: queueFeedback == nil
                          ? "text.line.last.and.arrowtriangle.forward"
                          : "checkmark")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("batchAction.addToQueue")

            Menu {
                moreActions()
            } label: {
                Label("more", systemImage: "ellipsis")
            }
            .menuStyle(.button)
            .controlSize(.small)
            .disabled(selection.isEmpty)
            .accessibilityLabel(Text("a11y_more_actions"))

            Spacer(minLength: 0)

            Text("Esc")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(PMColor.textFaint)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 4))
                .accessibilityHidden(true)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

/// SwiftUI 右键菜单里「已选择 N 首」那一组(歌单、专辑、艺人、风格、搜索结果、文件夹的行)。
struct SongSelectionContextMenuItems: View {
    let selection: SongSelectionModel

    var body: some View {
        let commands = selection.availableBatchCommands
        Section {
            ForEach(commands.filter { $0.menuSection == 0 }, id: \.self) { button($0) }
        } header: {
            Text(verbatim: String(format: String(localized: "batch_selected_count_format"), selection.count))
        }
        Section {
            ForEach(commands.filter { $0.menuSection == 1 }, id: \.self) { button($0) }
        }
        let removals = commands.filter { $0.menuSection == 2 }
        if !removals.isEmpty {
            Section {
                ForEach(removals, id: \.self) { button($0) }
            }
        }
        Section {
            ForEach(commands.filter { $0.menuSection == 3 }, id: \.self) { button($0) }
        }
    }

    @ViewBuilder
    private func button(_ command: SongBatchCommand) -> some View {
        if command == .addToPlaylist, let quickAdd = selection.batchCommandHandler?.quickAdd {
            MacBatchPlaylistQuickAddMenuContent(quickAdd: quickAdd) { selection.performBatchCommand(.addToPlaylist) }
        } else {
            Button(role: command == .removeFromPlaylist ? .destructive : nil) {
                selection.performBatchCommand(command)
            } label: {
                Label(command.titleKey, systemImage: command.systemImage)
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

/// 歌曲页原生表格(`MacSongNativeTableView`)右键菜单的同一组,NSMenu 版。
@MainActor
enum SongSelectionBatchMenu {
    static func make(selection: SongSelectionModel) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem(
            title: String(format: String(localized: "batch_selected_count_format"), selection.count),
            action: nil, keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)
        var section: Int?
        for command in selection.availableBatchCommands {
            if let section, section != command.menuSection { menu.addItem(.separator()) }
            section = command.menuSection
            if command == .addToPlaylist, let quickAdd = selection.batchCommandHandler?.quickAdd {
                menu.addItem(MacPlaylistQuickAddMenu.batchItem(quickAdd: quickAdd) {
                    [weak selection] in selection?.performBatchCommand(.addToPlaylist)
                })
                continue
            }
            let item = SongSelectionBatchMenuItem(command: command, selection: selection)
            menu.addItem(item)
        }
        return menu
    }
}

@MainActor
private final class SongSelectionBatchMenuItem: NSMenuItem {
    private let command: SongBatchCommand
    private weak var selection: SongSelectionModel?

    init(command: SongBatchCommand, selection: SongSelectionModel) {
        self.command = command
        self.selection = selection
        super.init(title: command.localizedTitle, action: #selector(run), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: command.systemImage, accessibilityDescription: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func run() {
        selection?.performBatchCommand(command)
    }
}

/// ⌘A 全选这一页的歌。只在这个窗口里、没有在文本框里打字、焦点不在原生表格上(表格自己处理 ⌘A)时接手;
/// 这一页没有可选的歌时不吞掉按键。
struct MacSongSelectAllShortcut: ViewModifier {
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]

    @State private var monitor = MacSongSelectAllMonitor()

    func body(content: Content) -> some View {
        content
            .background(MacSongSelectAllWindowProbe(monitor: monitor))
            .onAppear {
                monitor.install { [selection, orderedIDs] in
                    let ids = orderedIDs()
                    guard !ids.isEmpty else { return false }
                    if !selection.isActive { selection.activate() }
                    selection.selectAll(ids)
                    return true
                }
            }
            .onDisappear { monitor.uninstall() }
    }
}

@MainActor
final class MacSongSelectAllMonitor {
    weak var window: NSWindow?
    private var token: Any?

    func install(_ selectAll: @escaping @MainActor () -> Bool) {
        uninstall()
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // 本地监视器在主线程的事件循环里同步回调,只是 SDK 没把回调标成主线程隔离。
            let input = MacSelectAllEventBox(event)
            let output: MacSelectAllEventBox? = MainActor.assumeIsolated {
                let event = input.event
                guard let self, let window = self.window, event.window === window,
                      Self.isSelectAll(event),
                      !(window.firstResponder is NSText),
                      !(window.firstResponder is NSTableView),
                      !MacKeyboardShortcutStore.isEditingText(in: window) else { return input }
                return selectAll() ? nil : input
            }
            return output?.event
        }
    }

    func uninstall() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }

    static func isSelectAll(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            == .command && event.charactersIgnoringModifiers?.lowercased() == "a"
    }
}

private final class MacSelectAllEventBox: @unchecked Sendable {
    let event: NSEvent

    init(_ event: NSEvent) {
        self.event = event
    }
}

private struct MacSongSelectAllWindowProbe: NSViewRepresentable {
    let monitor: MacSongSelectAllMonitor

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.monitor = monitor
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.monitor = monitor
        monitor.window = nsView.window
    }

    final class ProbeView: NSView {
        weak var monitor: MacSongSelectAllMonitor?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            monitor?.window = window
        }
    }
}
#endif
