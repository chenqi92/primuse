import Foundation
import Observation
import PrimuseKit
import UniformTypeIdentifiers

enum RadioBatchImportEntry: String, CaseIterable, Identifiable {
    case paste, file, url
    var id: String { rawValue }
    var titleKey: String.LocalizationValue {
        switch self {
        case .paste: "radio_batch_entry_paste"
        case .file: "radio_batch_entry_file"
        case .url: "radio_batch_entry_url"
        }
    }
    var icon: String {
        switch self {
        case .paste: "doc.on.clipboard"
        case .file: "doc.text"
        case .url: "link"
        }
    }
}

/// 这一批电台归到哪里。`manifestGroups` 是清单自带的 `group-title` / `#EXTGRP:`:一份几百条的清单,
/// 它自己的分组比任何事后整理都准。
enum RadioBatchImportDestination: Hashable {
    case ungrouped, manifestGroups, folder(String)
}

/// 跨 iOS 与 macOS 共用的电台批量导入视图模型：统一粘贴防抖解析、后台文件解码、
/// 远端清单抓取、订阅/文件夹目标映射与入库逻辑。
@MainActor
@Observable
final class RadioBatchImportModel {
    var entry: RadioBatchImportEntry = .paste
    var pastedText = ""
    var candidates: [RadioImportCandidate] = []
    var selection: Set<RadioImportCandidate.ID> = []
    var errorMessage: String?
    var isAdding = false
    var destination: RadioBatchImportDestination = .ungrouped
    var showFolderNamePrompt = false
    var folderNameDraft = ""
    var playlistURLString = "" {
        didSet {
            guard entry == .url, playlistURLString != oldValue else { return }
            cancelPlaylistFetch()
            candidates = []
            selection = []
            fetchedPlaylistURL = nil
            subscribesToList = false
            errorMessage = nil
        }
    }
    var isFetchingPlaylist = false
    var insecurePlaylistHost: String?
    /// 当前结果表是从哪个清单地址取回的。只有「清单链接」这条路有它:粘贴和文件没有可以回头再取的地址,
    /// 也就没法订阅。
    var fetchedPlaylistURL: String?
    var subscribesToList = false
    var showingManagedSubscription = false
    var routedText = ""
    var showsPlaylistImport = false
    var showsPodcastImport = false

    @ObservationIgnored private var fetchGeneration = 0
    @ObservationIgnored var playlistFetchTask: Task<Void, Never>?
    @ObservationIgnored var pasteDebounceTask: Task<Void, Never>?
    @ObservationIgnored var fileLoadTask: Task<Void, Never>?

    init() {}
}

extension RadioBatchImportModel {
    static let pasteDebounceDuration: Duration = .milliseconds(180)

    static var allowedFileContentTypes: [UTType] {
        var types: [UTType] = [.text, .plainText, .data]
        for ext in ["pls", "m3u8", "m3u"] {
            if let type = UTType(filenameExtension: ext) { types.insert(type, at: 0) }
        }
        return types
    }

    var playableCount: Int { candidates.filter(\.isPlayable).count }
    var duplicateCount: Int { candidates.filter { $0.status == .duplicate }.count }
    var invalidCount: Int { candidates.filter { $0.status == .invalid }.count }

    var subscriptionListURL: String? { entry == .url ? fetchedPlaylistURL : nil }

    /// 这个地址已经订阅过了。
    var existingSubscription: RadioSubscription? {
        subscriptionListURL
            .flatMap(RadioSubscriptionIdentity.subscriptionID(listURL:))
            .flatMap { RadioSubscriptionsStore.shared.subscription(id: $0) }
    }

    var showsSubscriptionCard: Bool {
        subscriptionListURL != nil && candidates.contains {
            $0.status != .invalid && RadioImportParser.streamIdentityKey($0.urlString) != nil
        }
    }

    /// 这一次是「订阅并添加」而不是一次性导入。
    var isSubscribing: Bool {
        subscribesToList && showsSubscriptionCard && existingSubscription == nil
    }

    /// 订阅时一个都不勾也可以:以后清单新增的照样会加进来。
    var canAdd: Bool { !selection.isEmpty || isSubscribing }

    var addButtonTitle: String {
        if isSubscribing {
            return selection.isEmpty
                ? String(localized: "radio_subscription_subscribe_only")
                : String(format: String(localized: "radio_subscription_add_count %lld"), selection.count)
        }
        return selection.isEmpty
            ? String(localized: "radio_batch_add_none")
            : String(format: String(localized: "radio_batch_add_count %lld"), selection.count)
    }

    var manifestGroups: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for candidate in candidates {
            guard let group = candidate.groupTitle else { continue }
            guard seen.insert(RadioStationOrganization.comparisonKey(group)).inserted else { continue }
            result.append(group)
        }
        return result
    }

    func destinationLabel(ungroupedLocalizationKey: String.LocalizationValue) -> String {
        switch destination {
        case .ungrouped: String(localized: ungroupedLocalizationKey)
        case .manifestGroups: String(localized: "radio_batch_import_by_group")
        case .folder(let name): name
        }
    }

    var destinationIcon: String {
        switch destination {
        case .ungrouped: "tray"
        case .manifestGroups: "square.grid.3x1.folder.badge.plus"
        case .folder: "folder"
        }
    }

    /// 订阅时「重复」的条目不可勾选:它们要么已在电台库,要么是清单里的重复行。
    func isSelectable(_ candidate: RadioImportCandidate) -> Bool {
        switch candidate.status {
        case .invalid: false
        case .duplicate: !isSubscribing
        case .playable: true
        }
    }

    func folderName(for candidate: RadioImportCandidate) -> String? {
        switch destination {
        case .ungrouped: nil
        case .manifestGroups: candidate.groupTitle
        case .folder(let name): name
        }
    }

    /// 换入口就清空上一批结果,还在读的文件也不要了,免得它的结果落到新入口里。
    func selectEntry(_ next: RadioBatchImportEntry) {
        guard entry != next else { return }
        cancelTasks()
        errorMessage = nil
        entry = next; candidates = []; selection = []; fetchedPlaylistURL = nil; subscribesToList = false
    }

    func clearPastedText() {
        pasteDebounceTask?.cancel(); pasteDebounceTask = nil
        pastedText = ""; candidates = []; selection = []
    }

    func toggle(_ candidate: RadioImportCandidate) {
        guard isSelectable(candidate) else { return }
        if selection.contains(candidate.id) { selection.remove(candidate.id) } else { selection.insert(candidate.id) }
    }

    func selectAllPlayable() { selection = Set(candidates.filter(\.isPlayable).map(\.id)) }

    func syncSelectionForSubscriptionToggle(_ isOn: Bool) {
        guard isOn else { return }
        selection.formIntersection(Set(candidates.filter(isSelectable).map(\.id)))
    }

    private func cancelPlaylistFetch() {
        fetchGeneration &+= 1
        playlistFetchTask?.cancel()
        playlistFetchTask = nil
        isFetchingPlaylist = false
        insecurePlaylistHost = nil
    }

    func cancelTasks() {
        cancelPlaylistFetch()
        pasteDebounceTask?.cancel(); pasteDebounceTask = nil
        fileLoadTask?.cancel(); fileLoadTask = nil
    }

    func applyPastedClipboardText(_ text: String, existing: [RadioStation]) {
        pasteDebounceTask?.cancel(); pasteDebounceTask = nil
        pastedText = text
        if entry == .paste { loadImportText(text, existing: existing) }
    }

    func schedulePastedTextParse(
        _ text: String, existing: [RadioStation],
        debounce: Duration = RadioBatchImportModel.pasteDebounceDuration
    ) {
        guard entry == .paste else { return }
        pasteDebounceTask?.cancel(); pasteDebounceTask = nil
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates = []; selection = []; return
        }
        pasteDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: debounce) } catch { return }
            guard let self, !Task.isCancelled, self.entry == .paste, self.pastedText == text else { return }
            self.pasteDebounceTask = nil
            self.loadImportText(text, existing: existing)
        }
    }

    nonisolated static func readDecodedPlaylistText(from url: URL) throws -> String? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return RadioPlaylistText.decode(try Data(contentsOf: url))
    }

    func startLoadingFile(at url: URL, existing: [RadioStation]) {
        fileLoadTask?.cancel()
        fileLoadTask = Task { @MainActor [weak self] in await self?.loadFile(at: url, existing: existing) }
    }

    func loadFile(at url: URL, existing: [RadioStation]) async {
        do {
            let decoded = try await Task.detached(priority: .userInitiated) { try Self.readDecodedPlaylistText(from: url) }.value
            guard !Task.isCancelled else { return }
            guard let text = decoded else { errorMessage = String(localized: "radio_batch_file_unreadable"); return }
            guard !routeOtherMedia(text) else { return }
            if RadioImportParser.containsPlaylistLinks(text) {
                loadPlaylistLinks(text, existing: existing)
            } else {
                let parsed = await Self.parse(text, existing: existing)
                guard !Task.isCancelled else { return }
                applyCandidates(parsed)
            }
            if candidates.isEmpty && !isFetchingPlaylist && !showsPlaylistImport && !showsPodcastImport {
                errorMessage = String(localized: "radio_batch_file_no_entries")
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    /// 歌单、播客清单转到各自的页面去导入。`sourceURL` 只在内容是从这个网址取回来时给:播客那一页拿网址
    /// 就能重新取;选中的本机文件没有网址可给,转过去的是文件里的文字。
    @discardableResult
    func routeOtherMedia(_ text: String, sourceURL: URL? = nil) -> Bool {
        switch MediaImportText.destination(for: text) {
        case .playlist:
            if sourceURL != nil, MediaImportText.fileExtension(for: text) == "m3u" { return false }
            routedText = text
            showsPlaylistImport = true
            return true
        case .podcast:
            routedText = sourceURL?.absoluteString ?? text
            showsPodcastImport = true
            return true
        default:
            return false
        }
    }

    func reparse(_ text: String, existing: [RadioStation]) {
        applyCandidates(RadioImportParser.parse(text, existing: existing))
    }

    func loadImportText(_ text: String, existing: [RadioStation]) {
        if routeOtherMedia(text) { return }
        guard RadioImportParser.containsPlaylistLinks(text) else {
            reparse(text, existing: existing)
            return
        }
        loadPlaylistLinks(text, existing: existing)
    }

    private func loadPlaylistLinks(_ text: String, existing: [RadioStation]) {
        playlistURLString = RadioImportParser.playlistURL(in: text) ?? text
        entry = .url
        candidates = []
        selection = []
        fetchedPlaylistURL = nil
        subscribesToList = false
        fetchPlaylist(existing: existing)
    }

    func applyCandidates(_ next: [RadioImportCandidate]) {
        candidates = next
        selection = Set(next.filter(\.isPlayable).map(\.id))
        // 清单自带分组时默认就按它分;换了一批没有分组的清单再退回不分组,免得标签停在一个空选项上。
        let hasGroups = next.contains { $0.groupTitle != nil }
        switch destination {
        case .ungrouped where hasGroups:
            destination = .manifestGroups
        case .manifestGroups where !hasGroups:
            destination = .ungrouped
        default:
            break
        }
    }

    private static func parse(
        _ text: String, existing: [RadioStation], baseURL: URL? = nil
    ) async -> [RadioImportCandidate] {
        await Task.detached(priority: .userInitiated) {
            RadioImportParser.parse(text, existing: existing, baseURL: baseURL)
        }.value
    }

    func fetchPlaylist(existing: [RadioStation]) {
        guard entry == .url, !isFetchingPlaylist else { return }
        let address = playlistURLString
        if routeOtherMedia(address) { return }
        fetchGeneration &+= 1
        let generation = fetchGeneration
        isFetchingPlaylist = true
        errorMessage = nil
        playlistFetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.fetchGeneration == generation
                    && self.entry == .url && self.playlistURLString == address
            }
            defer {
                if self.fetchGeneration == generation {
                    self.isFetchingPlaylist = false
                    self.playlistFetchTask = nil
                }
            }
            guard isCurrent() else { return }
            do {
                let result: RadioPlaylistDownloader.ImportResult
                if let url = RadioImportParser.playlistURL(in: address) {
                    let document = try await RadioPlaylistDownloader.fetchDocument(url)
                    guard isCurrent() else { return }
                    if self.routeOtherMedia(document.text, sourceURL: document.url) { return }
                    result = .init(
                        candidates: await Self.parse(document.text, existing: existing, baseURL: document.url),
                        subscriptionURL: MediaImportText.isHLS(document.text) ? nil : document.url.absoluteString
                    )
                } else if RadioImportParser.containsPlaylistLinks(address) {
                    result = try await RadioPlaylistDownloader.importCandidates(address, existing: existing)
                } else if RadioImportParser.detectSource(address) != .plainText || MediaImportText.lines(address).count > 1 {
                    result = .init(candidates: await Self.parse(address, existing: existing), subscriptionURL: nil)
                } else {
                    let inputURL = MediaImportText.singleURL(in: address).map(MediaImportText.rawContentURL)?.absoluteString ?? address
                    let document = try await RadioPlaylistDownloader.fetchDocument(inputURL)
                    guard isCurrent() else { return }
                    if self.routeOtherMedia(document.text, sourceURL: document.url) { return }
                    result = .init(
                        candidates: await Self.parse(document.text, existing: existing, baseURL: document.url),
                        subscriptionURL: MediaImportText.isHLS(document.text) ? nil : document.url.absoluteString
                    )
                }
                guard isCurrent() else { return }
                self.applyCandidates(result.candidates)
                self.fetchedPlaylistURL = result.subscriptionURL
                self.subscribesToList = false
                if self.candidates.isEmpty {
                    self.errorMessage = String(localized: "radio_batch_file_no_entries")
                }
            } catch is CancellationError {
                return
            } catch let error as TrustedHTTPTransportError {
                guard isCurrent() else { return }
                // 明文 http 的清单地址跟电台流一样,得先问过用户再连。
                guard case .permissionRequired(let host) = error else {
                    self.errorMessage = error.localizedDescription
                    return
                }
                self.insecurePlaylistHost = host
            } catch {
                guard isCurrent() else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 订阅并添加。首轮合并直接用已经取回的这批候选,不再下载一遍;用户没勾的可用条目记成排除,
    /// 以后清单更新也不会加进来。选了某个文件夹时只放这一批,以后新加入的按订阅设置走。
    func commitSubscription(store: RadioStationsStore) -> [RadioStation]? {
        guard !isAdding, let listURL = subscriptionListURL else { return nil }
        isAdding = true
        defer { isAdding = false }

        let excludedKeys = Set(candidates.compactMap { candidate -> String? in
            guard candidate.isPlayable, !selection.contains(candidate.id) else { return nil }
            return RadioImportParser.streamIdentityKey(candidate.urlString)
        })
        guard let result = RadioSubscriptionService.shared.subscribe(
            listURL: listURL,
            candidates: candidates,
            excludedEntryKeys: excludedKeys,
            usesListGroupsAsFolders: destination == .manifestGroups
        ) else {
            errorMessage = String(localized: "radio_subscription_error_empty")
            return nil
        }
        if case .folder(let name) = destination, !result.addedStationIDs.isEmpty {
            store.setFolder(name, forStationIDs: result.addedStationIDs)
        }
        let added = store.stations(withIDs: result.addedStationIDs)
        for name in Set(added.compactMap(\.folderName)) {
            store.createFolder(name)
        }
        return added
    }

    func commitSelection(store: RadioStationsStore) -> [RadioStation]? {
        guard !isAdding else { return nil }
        isAdding = true
        defer { isAdding = false }

        var nextRank = RadioStationOrdering.appendedRank(after: store.allStations)
        let added = candidates.compactMap { candidate -> RadioStation? in
            guard selection.contains(candidate.id), candidate.status != .invalid,
                  RadioStationValidation.isValid(name: candidate.name, urlString: candidate.urlString),
                  let url = RadioStationValidation.normalizedURLString(candidate.urlString) else { return nil }
            defer { nextRank = nextRank.map { RadioStationOrdering.rank(after: $0) } }
            return RadioStation(
                name: RadioStationValidation.normalizedName(candidate.name), streamURL: url,
                streamFormat: URL(string: url).map { RadioStreamFormat.inferred(from: $0) } ?? .automatic,
                sortOrder: nextRank, homepageURL: candidate.homepageURLString, remoteLogoURL: candidate.logoURLString,
                remoteLogoSource: candidate.logoSource, folderName: folderName(for: candidate)
            )
        }
        guard !added.isEmpty else { return nil }
        store.applyStationChanges(added)
        // 清单分组也记进文件夹清单,这样即使用户随后把里面的台都移走,文件夹本身还在。
        for name in Set(added.compactMap(\.folderName)) { store.createFolder(name) }
        return added
    }
}
