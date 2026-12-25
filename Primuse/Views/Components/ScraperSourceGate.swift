import SwiftUI
import PrimuseKit
#if os(macOS)
import AppKit
#endif

struct OpenScraperSettingsAction: Sendable {
    private let handler: @MainActor @Sendable () -> Void

    init(_ handler: @escaping @MainActor @Sendable () -> Void) {
        self.handler = handler
    }

    @MainActor
    func callAsFunction() {
        handler()
    }
}

private struct OpenScraperSettingsActionKey: EnvironmentKey {
    static let defaultValue = OpenScraperSettingsAction {
        #if os(macOS)
        SettingsWindowController.shared.show(tab: .scrape)
        #endif
    }
}

extension EnvironmentValues {
    var openScraperSettings: OpenScraperSettingsAction {
        get { self[OpenScraperSettingsActionKey.self] }
        set { self[OpenScraperSettingsActionKey.self] = newValue }
    }
}

/// 刮削源可用性判断的单一出口。UI 用 `ScraperSettingsStore` 做响应式判断,
/// 后台任务用 `hasEnabledSource(for:)` 直读持久化设置。默认开着的 AMLL 只在只找
/// 歌词的请求里算数,见 `ScraperSourceGatePolicy`。
enum ScraperAvailability {
    /// 后台 / 非 View 上下文用。UI 请改用 store,以便开关变化时自动刷新。
    nonisolated static func hasEnabledSource(for parts: ScrapeParts) -> Bool {
        ScraperSettings.load().gateSourceCount(for: parts) > 0
    }
}

extension ScraperSettingsStore {
    /// 整套刮削(标签、封面、歌词)能不能开始。
    var hasEnabledSource: Bool { hasEnabledSource(for: .all) }

    func hasEnabledSource(for parts: ScrapeParts) -> Bool {
        gateSourceCount(for: parts) > 0
    }

    /// 同 `ScraperSettings.userRequestedSourceCount(for:)`，界面读这一份以便开关变化时刷新。
    func userRequestedSourceCount(for parts: ScrapeParts) -> Int {
        snapshot().userRequestedSourceCount(for: parts)
    }

    func performSingleSongScrapeAction(
        from entryPoint: SingleSongScrapeEntryPoint,
        onProceed: () -> Void,
        onRequireSource: () -> Void
    ) {
        SingleSongScrapeGatePolicy.perform(
            from: entryPoint,
            enabledSourceCount: userRequestedSourceCount(for: entryPoint.requestedParts),
            onProceed: onProceed,
            onRequireSource: onRequireSource
        )
    }
}

/// 等确认的一次「替换已有封面」。换掉的封面找不回来,动手前先说清楚换几首、写不写进音乐源。
struct CoverReplacementRequest {
    /// 真的会换的那几首:服务端曲库的封面由服务器管,刮削不换它们。
    let songs: [Song] // crash-pattern: allow library-array-property bounded selected songs awaiting the replacement confirmation
    let skipsServerSongs: Bool

    @MainActor
    init(selected: [Song], in sources: SourcesStore) {
        let serverSources = Set(sources.allSources.filter { $0.type.isServerLibrary }.map(\.id))
        songs = selected.filter { !serverSources.contains($0.sourceID) }
        skipsServerSongs = songs.count < selected.count
    }

    var message: String {
        var parts: [String] = []
        if !songs.isEmpty {
            parts.append(String(format: String(localized: "scrape_replace_covers_message_format"), songs.count))
            if MusicScraperService.sidecarSettings().coverEnabled {
                parts.append(String(localized: "scrape_replace_covers_writes_source"))
            }
        }
        if skipsServerSongs { parts.append(String(localized: "scrape_replace_covers_server_songs")) }
        return parts.joined(separator: "\n\n")
    }
}

/// 批量刮削动手之前要说的话,一次只有一种。
enum ScrapeStartNotice {
    case noSource
    case replaceCovers(CoverReplacementRequest)
}

/// 点了批量刮削却没开始时说一声:正在刮别的、正好在切到后台都会被挡下来,以前什么都不说,看着像点了没反应。
@MainActor
enum ScrapeStartFeedback {
    /// 这一轮开始了没有(在等用户确认歌词写不写进文件的也算)。
    @discardableResult
    static func began(_ result: MusicScraperService.BatchScrapeStartResult) -> Bool {
        switch result {
        case .started, .awaitingConfirmation:
            return true
        case .busy, .deferred:
            PMToastPresenter.shared.show(PMToastItem(
                key: "scrape.notStarted", message: String(localized: "batch_scrape_start_failed"),
                systemImage: "exclamationmark.triangle"
            ))
            return false
        case .empty, .readFailed, .noScraperSource:
            // 没有歌;读不出来的已经提示过;没有启用刮削源的动手之前就问过。
            return false
        }
    }
}

/// 没有启用刮削源的提示和换封面前的确认共用一个弹窗,不给页面多套一层。
private struct ScrapeStartAlert: ViewModifier {
    @Binding var notice: ScrapeStartNotice?
    let replaceCovers: ([Song]) -> Void
    @Environment(\.openScraperSettings) private var openScraperSettings

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        ), presenting: notice) { notice in
            switch notice {
            case .noSource:
                Button("scraper_no_source_open_settings") {
                    openScraperSettings()
                }
                Button("cancel", role: .cancel) {}
            case .replaceCovers(let request):
                Button("cancel", role: .cancel) {}
                if !request.songs.isEmpty {
                    Button("scrape_replace_covers_confirm", role: .destructive) {
                        replaceCovers(request.songs)
                    }
                }
            }
        } message: { notice in
            message(for: notice)
        }
    }

    private var title: LocalizedStringKey {
        if case .replaceCovers? = notice { return "scrape_replace_covers" }
        return "scraper_no_source_title"
    }

    private func message(for notice: ScrapeStartNotice) -> Text {
        switch notice {
        case .noSource: Text("scraper_no_source_message")
        case .replaceCovers(let request): Text(verbatim: request.message)
        }
    }
}

extension View {
    /// 未启用任何刮削源时的统一提示 —— 说明原因并给出「前往设置」入口。
    func scraperSourceRequiredAlert(isPresented: Binding<Bool>) -> some View {
        scrapeStartAlert(Binding(
            get: { isPresented.wrappedValue ? .noSource : nil },
            set: { isPresented.wrappedValue = $0 != nil }
        )) { _ in }
    }

    /// 同上,另外能在替换已有封面之前问一声;用户确认后才拿那几首歌调 `replaceCovers`。
    func scrapeStartAlert(
        _ notice: Binding<ScrapeStartNotice?>, replaceCovers: @escaping ([Song]) -> Void
    ) -> some View {
        modifier(ScrapeStartAlert(notice: notice, replaceCovers: replaceCovers))
    }
}
