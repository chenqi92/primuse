import PrimuseKit
import SwiftUI

/// 设置里串烧那一组的「记录串烧收听时长」,紧跟每首时长(`MedleyListeningRecordPolicy`)。默认关。
struct MedleyListeningRecordToggle: View {
    @AppStorage(MedleyListeningRecordPolicy.recordsListeningKey)
    private var recordsListening = MedleyListeningRecordPolicy.recordsListeningByDefault

    var body: some View {
        Toggle(isOn: $recordsListening) {
            SettingsInfoLabel("medley_records_listening") {
                Text("medley_records_listening_hint")
            }
        }
    }
}

#if os(macOS)
struct MacMedleyListeningRecordRow: View {
    @AppStorage(MedleyListeningRecordPolicy.recordsListeningKey)
    private var recordsListening = MedleyListeningRecordPolicy.recordsListeningByDefault

    var body: some View {
        MacSTRow(
            String(localized: "medley_records_listening"),
            hint: String(localized: "medley_records_listening_hint"),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $recordsListening)
        }
    }
}
#endif
