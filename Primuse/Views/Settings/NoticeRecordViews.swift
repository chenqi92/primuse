import AVFoundation
import PrimuseKit
import SwiftUI

/// 记录详情里的按钮:打开音乐源、继续 / 重新扫描、重新登录、去存储或 iCloud 设置。
@MainActor
enum NoticeActionPerformer {
    static func title(for action: NoticeAction) -> String {
        switch action {
        case .openSource: String(localized: "notice_action_open_source")
        case .resumeScan: String(localized: "resume_scan")
        case .rescan: String(localized: "rescan")
        case .signIn: String(localized: "notice_action_sign_in")
        case .openStorageSettings: String(localized: "notice_action_open_storage")
        case .openCloudSettings: String(localized: "notice_action_open_icloud")
        }
    }

    static func symbolName(for action: NoticeAction) -> String {
        switch action {
        case .openSource: "externaldrive.connected.to.line.below"
        case .resumeScan: "play.circle"
        case .rescan: "arrow.clockwise"
        case .signIn: "person.crop.circle.badge.checkmark"
        case .openStorageSettings: "internaldrive"
        case .openCloudSettings: "icloud"
        }
    }

    static func perform(_ action: NoticeAction) {
        let services = AppServices.shared
        switch action {
        case .openSource(let sourceID):
            #if os(macOS)
            // Mac 的音乐源在主窗口侧栏里,不在设置窗口。
            let exists = services.sourcesStore.source(id: sourceID) != nil
            PrimuseAppDelegate.shared?.openMainWindow()
            NotificationCenter.default.post(name: .primuseSelectRoute, object: exists ? MacRoute.source(sourceID) : MacRoute.sources)
            #else
            SettingsNavigation.shared.open(SettingsPage.sources.id)
            #endif
        case .openStorageSettings:
            SettingsNavigation.shared.open(SettingsPage.storage.id)
        case .openCloudSettings:
            SettingsNavigation.shared.open(SettingsPage.cloud.id)
        case .resumeScan(let sourceID), .rescan(let sourceID):
            guard let source = services.sourcesStore.source(id: sourceID) else { return }
            services.scanService.scanSource(
                source, sourceManager: services.sourceManager, library: services.musicLibrary,
                sourceStore: services.sourcesStore, scraperService: services.scraperService
            )
        case .signIn(let sourceID):
            // 用户已经点了「重新登录」:直接打开这个源的登录表单,不再弹一次登录失效的提问。
            NotificationCenter.default.post(name: .primuseSourceAuthFailed, object: nil, userInfo: [
                "sourceID": sourceID, "message": String(localized: "notice_scan_signin_body"), "opensSignIn": true,
            ])
        }
    }
}

/// 设置里试听 Primuse 提示音(只在用户点「试听」时播;系统默认声没有可以直接播的接口)。
@MainActor
enum NoticeSoundPreview {
    private static var player: AVAudioPlayer?

    static var isAvailable: Bool { url != nil }

    static func play() {
        guard let url, let sound = try? AVAudioPlayer(contentsOf: url) else { return }
        player = sound
        sound.play()
    }

    private static var url: URL? {
        let name = NoticeSoundChoice.primuseSoundFileName
        return Bundle.main.url(forResource: (name as NSString).deletingPathExtension,
                               withExtension: (name as NSString).pathExtension)
    }
}

extension NoticeSoundChoice {
    var title: String {
        switch self {
        case .primuse: String(localized: "notice_sound_primuse")
        case .system: String(localized: "notice_sound_system")
        case .silent: String(localized: "notice_sound_silent")
        }
    }
}

extension NoticeRecord {
    var deliveryText: String {
        switch delivery {
        case .systemNotification(let sound, let isPassive):
            isPassive || sound == .silent
                ? String(localized: "notice_delivery_system_quiet") : String(localized: "notice_delivery_system")
        case .inAppBanner: String(localized: "notice_delivery_in_app")
        case .recordOnly: String(localized: "notice_delivery_record")
        }
    }

    var bannerText: String { subtitle.isEmpty ? title : "\(title) · \(subtitle)" }
}

/// 列表里的一行:图标、标题、副标题、时间,没看过的带一个圆点。
struct NoticeRecordRow: View {
    let record: NoticeRecord

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: record.category.symbolName)
                .font(.body)
                .foregroundStyle(.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: record.title)
                    .font(.subheadline.weight(record.isRead ? .regular : .semibold))
                    .lineLimit(2)
                Text(verbatim: record.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(record.updatedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if !record.isRead {
                Circle().fill(.tint).frame(width: 8, height: 8).padding(.top, 6)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// 一条记录的内容:标题、时间、发生了什么 / 为什么 / 现在怎么办、可以点的操作、通知方式。两端共用。
struct NoticeRecordDetailContent: View {
    let record: NoticeRecord
    var onAction: (NoticeAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(verbatim: record.title).font(.title3.weight(.semibold))
                } icon: {
                    Image(systemName: record.category.symbolName).foregroundStyle(.tint)
                }
                Text(verbatim: record.subtitle).font(.subheadline).foregroundStyle(.secondary)
                Text(record.updatedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
                if record.occurrences > 1 {
                    Text(verbatim: String(
                        format: String(localized: "notice_occurrences_format"),
                        Int64(record.occurrences), record.updatedAt.formatted(date: .omitted, time: .shortened)
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            section("notice_detail_what", record.whatHappened)
            section("notice_detail_why", record.why)
            section("notice_detail_next", record.whatNext)
            if !record.actions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(record.actions, id: \.self) { action in
                        Button {
                            onAction(action)
                        } label: {
                            Label(NoticeActionPerformer.title(for: action), systemImage: NoticeActionPerformer.symbolName(for: action))
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            section("notice_detail_delivery", record.deliveryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func section(_ titleKey: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titleKey).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(verbatim: text).font(.body).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 点系统通知或 App 内提示的「查看」之后弹出的那一页。记录已被清掉时打开记录列表。
struct NoticeRecordDetailSheet: View {
    let recordID: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(iOS)
        NavigationStack {
            Group {
                if let record = recordID.flatMap({ NoticeRecordStore.shared.record(id: $0) }) {
                    ScrollView {
                        NoticeRecordDetailContent(record: record) { perform($0) }.padding()
                    }
                } else {
                    NoticeRecordListView()
                }
            }
            .navigationTitle(Text("notice_history"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
        #else
        VStack(spacing: 0) {
            HStack {
                Text("notice_history").font(.headline)
                Spacer()
                Button("done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()
            ScrollView {
                if let record = recordID.flatMap({ NoticeRecordStore.shared.record(id: $0) }) {
                    NoticeRecordDetailContent(record: record) { perform($0) }.padding(18)
                } else {
                    MacNoticeRecordList(selection: { _ in }).padding(18)
                }
            }
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 420, idealHeight: 520)
        #endif
    }

    private func perform(_ action: NoticeAction) {
        dismiss()
        Task { @MainActor in
            // 等这一页收起再跳转,免得新的页面或提示被这一页挡住。
            try? await Task.sleep(for: .milliseconds(400))
            NoticeActionPerformer.perform(action)
        }
    }
}

/// 场景根上:显示 App 内提示(点「查看」进详情),点系统通知时弹出那一条记录的详情。
struct NoticePresentationModifier: ViewModifier {
    @State private var detail: NoticeRouting.PendingDetail?

    func body(content: Content) -> some View {
        content
            .onChange(of: NoticeRouting.shared.pendingBanner, initial: true) { _, pending in
                guard pending != nil, let record = NoticeRouting.shared.consumeBanner() else { return }
                PMToastPresenter.shared.show(PMToastItem(
                    key: "notice", message: record.bannerText, systemImage: record.category.symbolName, duration: 6,
                    action: PMToastItem.Action(title: String(localized: "notice_banner_view")) {
                        NoticeRouting.shared.open(record.id, from: .banner)
                    }
                ))
            }
            .onChange(of: NoticeRouting.shared.pendingDetail, initial: true) { _, pending in
                guard pending != nil, let next = NoticeRouting.shared.consumeDetail() else { return }
                detail = next
            }
            .sheet(item: $detail) { pending in
                NoticeRecordDetailSheet(recordID: pending.recordID)
            }
    }
}
