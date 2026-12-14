#if os(iOS)
import PrimuseKit
import SwiftUI

/// 设置 › 通知：设置项说明全部收进圈问号，下方直接以大卡片展示通知记录与操作按钮。
struct NotificationSettingsView: View {
    @AppStorage(UserNotificationService.notifyLongTasksKey)
    private var notifyLongTasks = UserNotificationPolicy.completionNotificationsDefault
    @AppStorage(NoticeSoundChoice.storageKey) private var soundRawValue = NoticeSoundChoice.defaultValue.rawValue
    @AppStorage(NoticeInAppSetting.storageKey) private var inAppNotices = NoticeInAppSetting.defaultValue
    @State private var notificationStatusDenied = false
    @State private var confirmsClear = false

    private var store: NoticeRecordStore { .shared }

    var body: some View {
        List {
            Section {
                Picker(selection: $soundRawValue) {
                    ForEach(NoticeSoundChoice.allCases, id: \.rawValue) { choice in
                        Text(verbatim: choice.title).tag(choice.rawValue)
                    }
                } label: {
                    SettingsInfoLabel("notice_sound") {
                        Text("notice_sound_footer")
                    }
                }
                .settingsAnchor("notifications.sound")

                if soundRawValue == NoticeSoundChoice.primuse.rawValue, NoticeSoundPreview.isAvailable {
                    Button {
                        NoticeSoundPreview.play()
                    } label: {
                        Label("notice_sound_preview", systemImage: "speaker.wave.2")
                    }
                }

                Toggle(isOn: $inAppNotices) {
                    SettingsInfoLabel("notice_in_app") {
                        Text("notice_in_app_footer")
                    }
                }
                .settingsAnchor("notifications.inApp")

                Toggle(isOn: $notifyLongTasks) {
                    SettingsInfoLabel("notify_backfill_complete") {
                        Text("notify_long_tasks_footer")
                    }
                }
                .settingsAnchor("storage.notifyBackfill")
                .onChange(of: notifyLongTasks) { _, on in
                    guard on else { return }
                    Task { notificationStatusDenied = await !UserNotificationService.shared.requestAuthorizationIfNeeded() }
                }

                if notifyLongTasks && notificationStatusDenied {
                    Label("notify_permission_denied_hint", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                if store.records.isEmpty {
                    Label("notice_history_empty", systemImage: "bell.slash")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.records) { record in
                        NoticeRecordCard(record: record)
                            .padding(14)
                            .background(
                                Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                            )
                            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button {
                                    store.remove(record.id)
                                } label: {
                                    Label("delete", systemImage: "trash")
                                }
                                .tint(.red)
                            }
                    }
                }
            } header: {
                HStack {
                    SettingsInfoHeader("notice_history") {
                        Text("notice_history_footer")
                    }
                    Spacer()
                    if !store.records.isEmpty {
                        Button("notice_history_clear", role: .destructive) {
                            confirmsClear = true
                        }
                        .font(.caption)
                        .textCase(nil)
                    }
                }
            }
            .settingsAnchor("notifications.history")
        }
        .navigationTitle("notifications_section")
        .confirmationDialog("notice_history_clear_confirm", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("notice_history_clear", role: .destructive) { store.removeAll() }
            Button("cancel", role: .cancel) {}
        }
        .task {
            if notifyLongTasks { notificationStatusDenied = await UserNotificationService.shared.isAuthorizationDenied() }
        }
    }
}
#endif
