import SwiftUI
import PrimuseKit

/// 编辑页「高级」里的「通过 iCloud 同步」。说明收在圈问号里;iCloud 设置里「音乐源」同步
/// 整体关着时照样能改,下面一行说明它要等那边打开才起作用。
struct SourceICloudSyncToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsInfoLabel("source_syncs_via_icloud") {
                Text("source_syncs_via_icloud_info")
            }
        }
        if !CloudSyncChannel.isEnabled(.sources) {
            Text("source_syncs_via_icloud_channel_off")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// 音乐源「只读模式（禁止修改远端文件）」开关。开启后所有远端写入、替换、删除、重命名与移动
/// 都会在发起网络请求前被拦截，编辑仅保存在 Primuse。
struct SourceReadOnlyToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsInfoLabel("source_read_only_mode") {
                Text("source_read_only_mode_info")
            }
        }
    }
}

#if os(macOS)
/// Mac 编辑页的同一行,照 `macToggleRow` 的样子,标题旁挂圈问号。
struct MacSourceICloudSyncRow: View {
    @Binding var isOn: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("source_syncs_via_icloud")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(PMColor.text)
                    SettingsInfoButton { Text("source_syncs_via_icloud_info") }
                }
                Spacer(minLength: 20)
                Toggle("", isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            .overlay(alignment: .top) {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
            }
            if !CloudSyncChannel.isEnabled(.sources) {
                Text("source_syncs_via_icloud_channel_off")
                    .font(.system(size: 11.5))
                    .foregroundStyle(PMColor.textFaint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) {
                        Rectangle().fill(PMColor.divider).frame(height: 0.5)
                    }
            }
        }
    }
}

/// Mac 编辑页的「只读模式」开关行,与 `MacSourceICloudSyncRow` 保持一致布局。
struct MacSourceReadOnlyRow: View {
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Text("source_read_only_mode")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                SettingsInfoButton { Text("source_read_only_mode_info") }
            }
            Spacer(minLength: 20)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .overlay(alignment: .top) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
        }
    }
}
#endif
