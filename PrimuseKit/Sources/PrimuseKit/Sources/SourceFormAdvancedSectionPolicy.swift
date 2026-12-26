import Foundation

/// 添加 / 编辑音乐源表单里「高级」那一块有哪几行、整块要不要显示。
/// 「自动连接」开关拿掉以后，新建 SMB、FTP、WebDAV 这类源的高级区块一行都不剩，空区块不显示。
public enum SourceFormAdvancedSectionPolicy {
    /// 单独一行的服务端基础路径（反向代理子路径）。路径写在地址里的类型没有这一行；
    /// 飞牛走 FN Connect 时也没有。
    public static func showsServerBasePath(
        for sourceType: MusicSourceType,
        usesVendorRemoteAccess: Bool
    ) -> Bool {
        sourceType.isServerLibrary
            && !sourceType.supportsEndpointSpecificPath
            && !(sourceType == .fnMusic && usesVendorRemoteAccess)
    }

    /// 记住这台设备（两步验证）。
    public static func showsRememberDevice(for sourceType: MusicSourceType) -> Bool {
        sourceType.supports2FA
    }

    /// 基础路径、记住设备、只读模式、通过 iCloud 同步任一项在，区块就显示。
    public static func isVisible(
        for sourceType: MusicSourceType,
        usesVendorRemoteAccess: Bool,
        showsICloudSync: Bool,
        showsReadOnly: Bool = false
    ) -> Bool {
        showsServerBasePath(for: sourceType, usesVendorRemoteAccess: usesVendorRemoteAccess)
            || showsRememberDevice(for: sourceType)
            || showsICloudSync
            || showsReadOnly
    }
}
