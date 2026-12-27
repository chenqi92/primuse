#if os(macOS)
import Foundation

extension SourcesStore {
    /// 旧版本经 CloudKit 把 iPhone 上的本地源抄到了 Mac 上:路径还是 iOS 的容器,不是这台 Mac 的文件夹。
    /// 外置硬盘没接上的源不算,它的路径在 /Volumes 下。
    nonisolated static func isForeignIOSContainerPath(_ path: String?) -> Bool {
        guard let path else { return false }
        return path.hasPrefix("/var/mobile/") || path.hasPrefix("/private/var/mobile/")
            || path == "/var/mobile" || path == "/private/var/mobile"
    }
}
#endif
