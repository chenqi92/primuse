import AVFoundation
import PrimuseKit
import SwiftUI

/// 通知卡片上的操作按钮：继续扫描、重新扫描、重新登录、打开音乐源、去存储或 iCloud 设置。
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
        case .restoreSource: String(localized: "restore")
        }
    }

    static func symbolName(for action: NoticeAction) -> String {
        switch action {
        case .openSource: "externaldrive.connected.to.line.below"
        case .resumeScan: "play.fill"
        case .rescan: "arrow.clockwise"
        case .signIn: "person.crop.circle.badge.checkmark"
        case .openStorageSettings: "internaldrive"
        case .openCloudSettings: "icloud"
        case .restoreSource: "arrow.uturn.backward"
        }
    }

    static func isRunningScan(_ action: NoticeAction) -> Bool {
        switch action {
        case .resumeScan(let sourceID), .rescan(let sourceID):
            AppServices.shared.scanService.scanningSourceIDs.contains(sourceID)
        default:
            false
        }
    }

    static func perform(_ action: NoticeAction) {
        let services = AppServices.shared
        switch action {
        case .openSource(let sourceID):
            #if os(macOS)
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
        case .restoreSource(let sourceID):
            // 已经在别处恢复过,或者从「最近删除」里清掉了:只打开音乐源那一页。
            guard services.sourcesStore.source(id: sourceID)?.isDeleted == true else { return perform(.openSource(sourceID: sourceID)) }
            services.restoreSource(id: sourceID)
        case .signIn(let sourceID):
            NotificationCenter.default.post(name: .primuseSourceAuthFailed, object: nil, userInfo: [
                "sourceID": sourceID, "message": String(localized: "notice_scan_signin_body"), "opensSignIn": true,
            ])
        }
    }
}

/// 设置里试听 Primuse 提示音。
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
    var bannerText: String { subtitle.isEmpty ? title : "\(title) · \(subtitle)" }

    /// 兼容旧存档：旧记录在 `whatHappened` 里存了带进度的单句摘要，新记录直接用精简后的 `body`。
    var cardBody: String {
        let trimmedWhat = whatHappened.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedWhat.isEmpty ? body : trimmedWhat
    }

    var iconColor: Color {
        switch category.urgency {
        case .needsAction, .failed: .orange
        case .paused: .accentColor
        case .completed: .green
        }
    }

    var emphasizesPrimaryAction: Bool {
        switch category.urgency {
        case .needsAction, .failed, .paused: true
        case .completed: false
        }
    }
}

/// 通知记录大卡片：直接展示完整内容与操作按钮（如「继续扫描」），无需再点进二级详情页。
struct NoticeRecordCard: View {
    let record: NoticeRecord
    var onDelete: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            if !record.cardBody.isEmpty {
                Text(verbatim: record.cardBody)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !record.actions.isEmpty {
                actionsRow
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            if !record.isRead { NoticeRecordStore.shared.markRead(record.id) }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: record.category.symbolName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(record.iconColor)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: record.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if record.occurrences > 1 {
                        Text(verbatim: "×\(record.occurrences)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    if !record.isRead {
                        Circle()
                            .fill(.tint)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                }
                if !record.subtitle.isEmpty {
                    Text(verbatim: record.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(record.updatedAt, format: .dateTime.month().day().hour().minute())
                .font(.caption)
                .foregroundStyle(.tertiary)
            if let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(4)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("delete"))
            }
        }
    }

    private var actionsRow: some View {
        HStack(spacing: 8) {
            ForEach(Array(record.actions.enumerated()), id: \.element) { index, action in
                actionButton(action, isPrimary: index == 0 && record.emphasizesPrimaryAction)
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func actionButton(_ action: NoticeAction, isPrimary: Bool) -> some View {
        let scanning = NoticeActionPerformer.isRunningScan(action)
        let label = HStack(spacing: 5) {
            if scanning {
                ProgressView().controlSize(.small)
                Text("scanning")
            } else {
                Image(systemName: NoticeActionPerformer.symbolName(for: action))
                Text(verbatim: NoticeActionPerformer.title(for: action))
            }
        }
        if isPrimary {
            Button {
                NoticeRecordStore.shared.markRead(record.id)
                NoticeActionPerformer.perform(action)
            } label: {
                label
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(scanning)
        } else {
            Button {
                NoticeRecordStore.shared.markRead(record.id)
                NoticeActionPerformer.perform(action)
            } label: {
                label
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(scanning)
        }
    }
}

/// 场景根上：显示 App 内提示（有主操作时直接给出操作按钮，否则跳通知记录），点系统通知时直接打开通知记录卡片页。
struct NoticePresentationModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onChange(of: NoticeRouting.shared.pendingBanner, initial: true) { _, pending in
                guard pending != nil, let record = NoticeRouting.shared.consumeBanner() else { return }
                let toastAction: PMToastItem.Action
                if let primary = record.actions.first {
                    toastAction = PMToastItem.Action(title: NoticeActionPerformer.title(for: primary)) {
                        NoticeRecordStore.shared.markRead(record.id)
                        NoticeActionPerformer.perform(primary)
                    }
                } else {
                    toastAction = PMToastItem.Action(title: String(localized: "notice_banner_view")) {
                        NoticeRecordStore.shared.markRead(record.id)
                        SettingsNavigation.shared.open("notifications.history")
                    }
                }
                PMToastPresenter.shared.show(PMToastItem(
                    key: "notice", message: record.bannerText, systemImage: record.category.symbolName,
                    duration: record.category == .sourceRemovedElsewhere ? 20 : 6,
                    action: toastAction
                ))
            }
            .onChange(of: NoticeRouting.shared.pendingDetail, initial: true) { _, pending in
                guard pending != nil, NoticeRouting.shared.consumeDetail() != nil else { return }
                SettingsNavigation.shared.open("notifications.history")
            }
    }
}
