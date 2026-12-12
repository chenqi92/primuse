#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 设置 › 通知:提示音、App 内提示、长任务完成时通知我,以及通知记录(点开在本窗口弹出详情)。
struct MacNotificationSettingsView: View {
    @AppStorage(UserNotificationService.notifyLongTasksKey)
    private var notifyLongTasks = UserNotificationPolicy.completionNotificationsDefault
    @AppStorage(NoticeSoundChoice.storageKey) private var soundRawValue = NoticeSoundChoice.defaultValue.rawValue
    @AppStorage(NoticeInAppSetting.storageKey) private var inAppNotices = NoticeInAppSetting.defaultValue
    @State private var notificationStatusDenied = false
    @State private var openedRecord: OpenedRecord?

    private struct OpenedRecord: Identifiable {
        let id: UUID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacSTSection(String(localized: "notifications_section"), hint: String(localized: "notify_long_tasks_footer")) {
                MacSTGroup {
                    MacSTRow(String(localized: "notice_sound"), hint: String(localized: "notice_sound_footer"), divider: false) {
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
                    MacSTRow(String(localized: "notice_in_app"), hint: String(localized: "notice_in_app_footer"), hintLineLimit: 3) {
                        MacSTToggle(isOn: $inAppNotices)
                    }
                    .settingsAnchor("notifications.inApp")
                    MacSTRow(
                        String(localized: "notify_backfill_complete"),
                        hint: notifyLongTasks && notificationStatusDenied
                            ? String(localized: "notify_permission_denied_hint") : nil,
                        hintLineLimit: 3
                    ) {
                        MacSTToggle(isOn: $notifyLongTasks)
                    }
                    .settingsAnchor("storage.notifyBackfill")
                }
            }

            MacSTSection(String(localized: "notice_history"), hint: String(localized: "notice_history_footer")) {
                MacNoticeRecordList { openedRecord = OpenedRecord(id: $0) }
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
        .sheet(item: $openedRecord) { opened in
            NoticeRecordDetailSheet(recordID: opened.id)
                .onAppear { NoticeRecordStore.shared.markRead(opened.id) }
        }
    }
}

/// Mac 上的通知记录列表(设置页里、点开的详情页找不到记录时都用它)。
struct MacNoticeRecordList: View {
    var selection: (UUID) -> Void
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
                MacSTGroup {
                    ForEach(Array(store.records.enumerated()), id: \.element.id) { index, record in
                        VStack(spacing: 0) {
                            if index > 0 { Rectangle().fill(PMColor.divider).frame(height: 0.5) }
                            Button {
                                selection(record.id)
                            } label: {
                                NoticeRecordRow(record: record)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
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
