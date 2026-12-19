import Foundation
import PrimuseKit

extension Bundle {
    /// 应用版本号 (跟 xcconfig 的 MARKETING_VERSION 一致, 来自 Info.plist
    /// 的 CFBundleShortVersionString)。
    var appVersion: String {
        (object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    /// Build 号 (跟 xcconfig 的 CURRENT_PROJECT_VERSION 一致, 来自 Info.plist
    /// 的 CFBundleVersion)。
    var appBuildNumber: String {
        (object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
    }

    /// 这份包是 Xcode 构建、TestFlight 测试包, 还是 App Store 正式版。
    /// 只读收据文件名, 不做收据校验 —— 判定规则与理由见 `AppDistributionChannel`。
    var distributionChannel: AppDistributionChannel {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        return AppDistributionChannel.resolve(
            isDebugBuild: isDebugBuild,
            receiptFileName: appStoreReceiptURL?.lastPathComponent
        )
    }

    /// 界面上能不能写「TestFlight」:只认确实的证据。Ad Hoc 与开发签名的 iPhone / iPad / Apple TV 包拿到的收据也叫
    /// `sandboxReceipt`,但包里带着 `embedded.mobileprovision`;TestFlight 与 App Store 的包里这份描述文件被拿掉了。
    /// 只管这一处文字,诊断入口、导出日志、帧率浮层照旧按 `distributionChannel`(Ad Hoc 包仍算测试渠道)。
    var isTestFlightInstall: Bool {
        guard distributionChannel == .testFlight else { return false }
        #if os(iOS) || os(tvOS)
        return path(forResource: "embedded", ofType: "mobileprovision") == nil
        #else
        return true
        #endif
    }
}
