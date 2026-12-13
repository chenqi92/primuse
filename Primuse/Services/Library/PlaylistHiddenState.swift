import Foundation
import Observation
import PrimuseKit
#if canImport(LocalAuthentication) && (os(iOS) || os(macOS))
import LocalAuthentication
#endif
#if os(iOS)
import UIKit
#endif

/// 歌单页「隐藏」(#589)此刻的状态,整个 App 共用一份:藏起来的引用(`PlaylistVisibility`),以及判断「所在分组藏没藏」
/// 要用的分组(`PlaylistGrouping`,歌单页自己用 `@AppStorage` 读写)。两样都存在 UserDefaults,随 iCloud 键值同步、
/// 设置备份与扫码直传一起走(`InterfaceLayoutSync`)。分组的键带点号,侧栏、首页拿 `@AppStorage` 读它会去听整个
/// UserDefaults 的变更通知(#344);这里只听一次,值真变了才通知读过它的视图。车机建列表时也从这里读。电视暂不读。
/// 查看隐藏歌单和隐藏分组前通过系统设备验证(Face ID / Touch ID / 密码)解锁,切到后台后自动重新锁定;
/// 设置里可以关掉这一步(`requiresAuthentication`,只存在这台设备上)。藏起来的歌单也不进 App 内搜索和系统 Spotlight。
@MainActor
@Observable
final class PlaylistHiddenState {
    private(set) var visibility: PlaylistVisibility
    private(set) var grouping: PlaylistGrouping
    /// 上面两样每变一次加一:首页、车机拿它当重建歌单列表的信号。
    private(set) var revision = 0
    private(set) var isHiddenAccessUnlocked = false
    private(set) var isAuthenticatingHiddenAccess = false
    /// 查看藏起来的歌单前要不要先验证。只存在这台设备上(不随 iCloud、设置备份走),默认要。
    private(set) var requiresAuthentication: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let evaluateHiddenAccess: @Sendable (String) async -> Bool
    @ObservationIgnored private var visibilityRawValue: String
    @ObservationIgnored private var groupingRawValue: String
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard,
        evaluateHiddenAccess: @escaping @Sendable (String) async -> Bool = PlaylistHiddenState.evaluateDeviceOwnerAuthentication
    ) {
        self.defaults = defaults
        self.evaluateHiddenAccess = evaluateHiddenAccess
        visibilityRawValue = defaults.string(forKey: PlaylistVisibility.storageKey) ?? ""
        groupingRawValue = defaults.string(forKey: PlaylistGrouping.storageKey) ?? ""
        visibility = PlaylistVisibility.decode(visibilityRawValue)
        grouping = PlaylistGrouping.decode(groupingRawValue)
        requiresAuthentication = defaults.object(forKey: Self.requiresAuthenticationKey) as? Bool ?? true
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // 变更通知在写偏好的那条线程上同步送达;不在主线程上时只投递过去,不等。
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.reload() }
            } else {
                Task { @MainActor in self?.reload() }
            }
        }
        #if os(iOS)
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.lockHiddenAccess() }
        }
        #endif
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }
}

extension PlaylistHiddenState {
    static let shared = PlaylistHiddenState()
    static let requiresAuthenticationKey = "primuse.playlists.hiddenRequiresAuthentication"

    /// 藏起来的歌单此刻看得见:不用验证,或这一次已经解开。
    var hiddenContentAccessible: Bool {
        !requiresAuthentication || isHiddenAccessUnlocked
    }

    /// 这张歌单打开前要不要先验证:要验证,且它本身或所在分组藏着。
    func isProtected(_ reference: String) -> Bool {
        requiresAuthentication && isHidden(reference)
    }

    /// 设置里的开关。打开马上生效(已经解开的这一次也锁上);关掉之前先验证一次本人,
    /// 免得拿到解锁手机的人顺手关掉。返回值:改成了没有。
    func setRequiresAuthentication(_ enabled: Bool) async -> Bool {
        guard enabled != requiresAuthentication else { return true }
        if !enabled {
            guard !isAuthenticatingHiddenAccess else { return false }
            isAuthenticatingHiddenAccess = true
            let authenticated = await evaluateHiddenAccess(String(localized: "playlist_hidden_auth_disable_reason"))
            isAuthenticatingHiddenAccess = false
            guard authenticated else { return false }
        }
        requiresAuthentication = enabled
        isHiddenAccessUnlocked = false
        defaults.set(enabled, forKey: Self.requiresAuthenticationKey)
        return true
    }

    /// 打开「已隐藏的歌单」前用系统 Face ID / Touch ID / 密码核验设备主人身份。
    func authenticateHiddenAccess(reason: String = String(localized: "playlist_hidden_auth_reason")) async -> Bool {
        if hiddenContentAccessible { return true }
        guard !isAuthenticatingHiddenAccess else { return false }
        isAuthenticatingHiddenAccess = true
        defer { isAuthenticatingHiddenAccess = false }
        let authenticated = await evaluateHiddenAccess(reason)
        if authenticated {
            isHiddenAccessUnlocked = true
        }
        return authenticated
    }

    /// 从搜索、收藏或深链直接打开某张藏起来的歌单时单独核验,不把整页「已隐藏的歌单」一起解锁。
    func authenticateHiddenDetail(reason: String = String(localized: "playlist_hidden_auth_reason")) async -> Bool {
        if hiddenContentAccessible { return true }
        guard !isAuthenticatingHiddenAccess else { return false }
        isAuthenticatingHiddenAccess = true
        defer { isAuthenticatingHiddenAccess = false }
        return await evaluateHiddenAccess(reason)
    }

    func lockHiddenAccess() {
        isHiddenAccessUnlocked = false
    }

    #if canImport(LocalAuthentication) && (os(iOS) || os(macOS))
    nonisolated static func evaluateDeviceOwnerAuthentication(reason: String) async -> Bool {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return isPasscodeNotSetError(policyError)
        }
        let authenticated = await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
                if success || isPasscodeNotSetError(error as NSError?) {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
        withExtendedLifetime(context) {}
        return authenticated
    }

    private nonisolated static func isPasscodeNotSetError(_ error: NSError?) -> Bool {
        guard let error, error.domain == LAError.errorDomain else { return false }
        return error.code == LAError.Code.passcodeNotSet.rawValue
    }
    #else
    nonisolated static func evaluateDeviceOwnerAuthentication(reason: String) async -> Bool {
        true
    }
    #endif

    /// 这张歌单(或智能歌单)此刻列不列:本身藏起来、或所在的分组藏起来时不列。
    func isHidden(_ reference: String) -> Bool {
        visibility.isHidden(reference, in: grouping)
    }

    /// 侧栏、首页、车机列的歌单:去掉藏起来的,先后不变。
    func visible(_ playlists: [Playlist]) -> [Playlist] {
        let visibility = visibility
        guard !visibility.isEmpty else { return playlists }
        return visibility.visible(playlists, grouping: grouping)
    }

    func visible(_ smartPlaylists: [SmartPlaylist]) -> [SmartPlaylist] {
        let visibility = visibility
        guard !visibility.isEmpty else { return smartPlaylists }
        return visibility.visible(smartPlaylists, grouping: grouping)
    }

    /// 长按、右键菜单与多选栏里的「隐藏」「取消隐藏」。写之前顺手清掉已经解散的分组的引用(分组照此刻存着的那份);
    /// 这台设备上还没有分组那一份(新装、还没同步过来)时不清:答不出「在不在」不当成「不在」。
    func setHidden(_ hidden: Bool, _ references: [String]) {
        var updated = visibility
        if hidden { updated.hide(references) } else { updated.unhide(references) }
        let groupingRaw = defaults.string(forKey: PlaylistGrouping.storageKey) ?? ""
        if !groupingRaw.isEmpty { updated.pruneGroups(notIn: PlaylistGrouping.decode(groupingRaw)) }
        guard updated != visibility else { return }
        let rawValue = updated.encoded()
        visibilityRawValue = rawValue
        visibility = updated
        revision += 1
        if rawValue.isEmpty {
            defaults.removeObject(forKey: PlaylistVisibility.storageKey)
        } else {
            defaults.set(rawValue, forKey: PlaylistVisibility.storageKey)
        }
    }

    /// 别处写了这两个键(歌单页改分组、iCloud 拉下来、扫码直传):原始字符串变了才重新解码,解出来不一样才通知。
    private func reload() {
        var changed = false
        let visibilityRaw = defaults.string(forKey: PlaylistVisibility.storageKey) ?? ""
        if visibilityRaw != visibilityRawValue {
            visibilityRawValue = visibilityRaw
            let decoded = PlaylistVisibility.decode(visibilityRaw)
            if decoded != visibility {
                visibility = decoded
                changed = true
            }
        }
        let groupingRaw = defaults.string(forKey: PlaylistGrouping.storageKey) ?? ""
        if groupingRaw != groupingRawValue {
            groupingRawValue = groupingRaw
            let decoded = PlaylistGrouping.decode(groupingRaw)
            if decoded != grouping {
                grouping = decoded
                changed = true
            }
        }
        if changed { revision += 1 }
    }
}

extension MusicLibrary {
    /// 收进系统 Spotlight 的歌单:藏起来的不收(#589),取消隐藏后下一轮收录再加回来。nil:被取消。
    func spotlightPlaylistsOffTheMain() async -> [Playlist]? {
        guard let playlists = await playlistsOffTheMain() else { return nil }
        return PlaylistHiddenState.shared.visible(playlists)
    }
}
