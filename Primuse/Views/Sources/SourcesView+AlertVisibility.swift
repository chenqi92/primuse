import PrimuseKit
import SwiftUI

/// 音乐源页面自己弹的警告框。排号统一走 `sourceAlertQueue(_:waitsUntilUncovered:)`。
enum SourceAlert: Identifiable {
    case download(SourceOfflineDownloadPrompt)
    case appleMusicRemoval(MusicSource)
    #if os(iOS)
    case localImport(SourceLocalImportAlert)
    case managedCopyRemoval(MusicSource)
    #endif

    var id: String {
        switch self {
        case .download(let prompt): prompt.id
        case .appleMusicRemoval(let source): "apple-music-removal-\(source.id)"
        #if os(iOS)
        case .localImport(let alert): "local-import-\(alert.id.uuidString)"
        case .managedCopyRemoval(let source): "managed-copy-removal-\(source.id)"
        #endif
        }
    }

    /// 删除前的确认是刚在这一页点出来的,立刻弹。下载提示和导入结果是自己冒出来的,页面上盖着别的弹出页时要等它收完:
    /// 排上了却弹不出来,后面的证书、明文连接提示会全被堵住。
    var isRemovalConfirmation: Bool {
        switch self {
        case .appleMusicRemoval: return true
        #if os(iOS)
        case .managedCopyRemoval: return true
        case .localImport: return false
        #endif
        case .download: return false
        }
    }
}

#if os(iOS)
struct SourceLocalImportAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}
#endif

/// 导入结果取出来就算给过了,所以页面露在最上面时才取;被盖住、不在屏幕上时留在 `ExistingLocalImportCoordinator` 里,回来再取。
enum SourcesAlertVisibilityPolicy {
    static func canPresentAlert(
        isPageVisible: Bool,
        hasNavigationDestination: Bool,
        hasPresentedSheet: Bool
    ) -> Bool {
        isPageVisible && !hasNavigationDestination && !hasPresentedSheet
    }
}
