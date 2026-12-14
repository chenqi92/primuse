#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 设置 › 通知：说明全部收进圈问号，通知记录直接以大卡片展示内容与操作按钮。
struct MacNotificationSettingsView: View {
    @AppStorage(UserNotificationService.notifyLongTasksKey)
    private var notifyLongTasks = UserNotificationPolicy.completionNotificationsDefault
    @AppStorage(NoticeSoundChoice.storageKey) private var soundRawValue = NoticeSoundChoice.defaultValue.rawValue
    @AppStorage(NoticeInAppSetting.storageKey) private var inAppNotices = NoticeInAppSetting.defaultValue
    @State private var notificationStatusDenied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacSTSection(String(localized: "notifications_section")) {
                MacSTGroup {
                    MacSTRow(String(localized: "notice_sound"), help: String(localized: "notice_sound_footer"), divider: false) {
                        HStack(spacing: 8) {
                            if soundRawValue == NoticeSoundChoice.primuse.rawValue, NoticeSoundPreview.isAvailable {
                                MacSTButton(title: String(localized: "notice_sound_preview"), systemImage: "speaker.wave.2") {
                                    NoticeSoundPreview.play()
                                }
                            }
                            MacSTPicker(
                                selection: $soundRawValue,
                                options: NoticeSoundChoice.allCases.map { (value: $0.rawValue, label: $0.title) },
                                width: 180
                            )
                        }
                    }
                    .settingsAnchor("notifications.sound")
                    MacSTRow(String(localized: "notice_in_app"), help: String(localized: "notice_in_app_footer")) {
                        MacSTToggle(isOn: $inAppNotices)
                    }
                    .settingsAnchor("notifications.inApp")
                    MacSTRow(
                        String(localized: "notify_backfill_complete"),
                        hint: notifyLongTasks && notificationStatusDenied
                            ? String(localized: "notify_permission_denied_hint") : nil,
                        help: String(localized: "notify_long_tasks_footer"),
                        hintLineLimit: 3
                    ) {
                        MacSTToggle(isOn: $notifyLongTasks)
                    }
                    .settingsAnchor("storage.notifyBackfill")
                }
            }

            MacSTSection(String(localized: "notice_history"), help: String(localized: "notice_history_footer")) {
                MacNoticeRecordList()
            }
            .settingsAnchor("notifications.history")
        }
        .onChange(of: notifyLongTasks) { _, on in
            guard on else { return }
            Task { notificationStatusDenied = await !UserNotificationService.shared.requestAuthorizationIfNeeded() }
        }
        .task {
            if notifyLongTasks { notificationStatusDenied = await UserNotificationService.shared.isAuthorizationDenied() }
        }
    }
}

/// Mac 上的通知记录卡片列表：每条直接以大卡片展示完整内容与操作按钮。
struct MacNoticeRecordList: View {
    @State private var confirmsClear = false
    private var store: NoticeRecordStore { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.records.isEmpty {
                Text("notice_history_empty")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textFaint)
                    .padding(.horizontal, 14)
            } else {
                ForEach(store.records) { record in
                    NoticeRecordCard(record: record) {
                        store.remove(record.id)
                    }
                    .padding(14)
                    .background(PMColor.bgElev, in: .rect(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                    }
                }
                HStack {
                    Spacer()
                    MacSTButton(title: String(localized: "notice_history_clear"), destructive: true) { confirmsClear = true }
                }
            }
        }
        .confirmationDialog(Text("notice_history_clear_confirm"), isPresented: $confirmsClear) {
            Button("notice_history_clear", role: .destructive) { store.removeAll() }
            Button("cancel", role: .cancel) {}
        }
    }
}
#endif
