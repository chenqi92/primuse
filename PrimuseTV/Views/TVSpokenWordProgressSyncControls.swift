import PrimuseKit
import SwiftUI

struct TVSpokenWordProgressSyncControls: View {
    let source: MusicSource
    @Environment(TVStore.self) private var store

    var body: some View {
        let sync = store.tingReaderProgressSync
        Toggle(PMString("ting_reader_progress_auto_sync"), isOn: Binding(
            get: { sync.isEnabled(for: source.id) },
            set: { enabled in
                sync.setEnabled(enabled, for: source.id)
                if enabled { Task { await sync.refresh(sourceID: source.id) } }
            }
        ))
        .disabled(!source.isEnabled)
        Button(PMString("ting_reader_progress_sync_now")) {
            Task { await sync.refresh(sourceID: source.id, manual: true) }
        }
        .disabled(!source.isEnabled || sync.refreshingSourceIDs.contains(source.id))
        if sync.failedSourceIDs.contains(source.id) {
            Text(PMString("ting_reader_progress_sync_failed"))
                .foregroundStyle(TVColor.textMuted)
        }
    }
}
