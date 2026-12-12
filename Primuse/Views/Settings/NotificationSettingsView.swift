#if os(iOS)
import PrimuseKit
import SwiftUI

/// 设置 › 通知:通知记录、提示音、App 内提示、长任务完成时通知我。
struct NotificationSettingsView: View {
    @AppStorage(UserNotificationService.notifyLongTasksKey)
    private var notifyLongTasks = UserNotificationPolicy.completionNotificationsDefault
    @AppStorage(NoticeSoundChoice.storageKey) private var soundRawValue = NoticeSoundChoice.defaultValue.rawValue
    @AppStorage(NoticeInAppSetting.storageKey) private var inAppNotices = NoticeInAppSetting.defaultValue
    /// 系统通知权限被拒:开关开着也发不出去,告诉用户为什么。
    @State private var notificationStatusDenied = false

    private var store: NoticeRecordStore { .shared }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    NoticeRecordListView()
                } label: {
                    HStack {
                        Label("notice_history", systemImage: "list.bullet.rectangle")
                        Spacer()
                        if store.unreadCount > 0 {
                            Text(verbatim: "\(store.unreadCount)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .settingsAnchor("notifications.history")
            } footer: {
                Text("notice_history_footer")
            }

            Section {
                Picker("notice_sound", selection: $soundRawValue) {
                    ForEach(NoticeSoundChoice.allCases, id: \.rawValue) { choice in
                        Text(verbatim: choice.title).tag(choice.rawValue)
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
            } footer: {
                Text("notice_sound_footer")
            }

            Section {
                Toggle("notice_in_app", isOn: $inAppNotices)
                    .settingsAnchor("notifications.inApp")
            } footer: {
                Text("notice_in_app_footer")
            }

            Section {
                Toggle("notify_backfill_complete", isOn: $notifyLongTasks)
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
            } footer: {
                Text("notify_long_tasks_footer")
            }
        }
        .navigationTitle("notifications_section")
        .task {
            // 用户可能在系统设置里关掉了通知:开关还开着,就提示为什么不生效。
            if notifyLongTasks { notificationStatusDenied = await UserNotificationService.shared.isAuthorizationDenied() }
        }
    }
}

/// 通知记录列表,最新的在前;点进去看详情。
struct NoticeRecordListView: View {
    @State private var confirmsClear = false
    private var store: NoticeRecordStore { .shared }

    var body: some View {
        List {
            if store.records.isEmpty {
                ContentUnavailableView("notice_history_empty", systemImage: "bell.slash")
            }
            ForEach(store.records) { record in
                NavigationLink {
                    NoticeRecordDetailView(recordID: record.id)
                } label: {
                    NoticeRecordRow(record: record)
                }
            }
            .onDelete { offsets in
                for index in offsets { store.remove(store.records[index].id) }
            }
        }
        .navigationTitle("notice_history")
        .toolbar {
            if !store.records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("notice_history_clear", role: .destructive) { confirmsClear = true }
                }
            }
        }
        .confirmationDialog("notice_history_clear_confirm", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("notice_history_clear", role: .destructive) { store.removeAll() }
            Button("cancel", role: .cancel) {}
        }
    }
}

/// 一条记录的详情(从列表点进来)。打开即算看过。
struct NoticeRecordDetailView: View {
    let recordID: UUID

    var body: some View {
        ScrollView {
            if let record = NoticeRecordStore.shared.record(id: recordID) {
                NoticeRecordDetailContent(record: record) { action in
                    NoticeActionPerformer.perform(action)
                }
                .padding()
            } else {
                ContentUnavailableView("notice_record_missing", systemImage: "bell.slash")
            }
        }
        .navigationTitle(Text(verbatim: NoticeRecordStore.shared.record(id: recordID)?.title ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { NoticeRecordStore.shared.markRead(recordID) }
    }
}
#endif
