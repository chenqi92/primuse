#if os(tvOS)
import Foundation
import PrimuseKit

/// 表单的 Identifiable 载体:editing == nil 为新增(可带内网发现预填的 host/port/name)。
struct TVSourceForm: Identifiable {
    let id = UUID()
    var editing: MusicSource?
    var type: MusicSourceType
    var prefillHost: String? = nil
    var prefillPort: Int? = nil
    var prefillName: String? = nil
    var prefillUseSsl: Bool? = nil
    var prefillPalveniConnect: PalveniConnectBinding? = nil

    init(
        editing: MusicSource?,
        type: MusicSourceType,
        prefillHost: String? = nil,
        prefillPort: Int? = nil,
        prefillName: String? = nil,
        prefillUseSsl: Bool? = nil,
        prefillPalveniConnect: PalveniConnectBinding? = nil
    ) {
        self.editing = editing
        self.type = type
        self.prefillHost = prefillHost
        self.prefillPort = prefillPort
        self.prefillName = prefillName
        self.prefillUseSsl = prefillUseSsl
        self.prefillPalveniConnect = prefillPalveniConnect
    }

    init(prefill: PalveniConnectSourcePrefill) {
        self.init(
            editing: nil,
            type: prefill.sourceType,
            prefillName: prefill.name,
            prefillPalveniConnect: prefill.binding
        )
    }
}
#endif
