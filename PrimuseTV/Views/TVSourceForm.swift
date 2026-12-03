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
}
#endif
