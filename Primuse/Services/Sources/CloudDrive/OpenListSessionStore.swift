import CryptoKit
import Foundation
import PrimuseKit

/// OpenList 源在本机存的东西:登录令牌、各级文件夹密码,以及用户刚输入还没用掉的两步验证码。
///
/// - 令牌只留在这台设备(`setLocalOnlyPassword`),带着签发时的账号指纹,改了账号就不再拿旧令牌去试。
///   开了两步验证的账号靠它免去每次都输验证码,令牌过期(服务端默认 48 小时)才需要再输一次。
/// - 文件夹密码和源的密码一样走 `KeychainService.setPassword`(打开凭据同步时跟着 iCloud 钥匙串走)。
/// - 验证码只在内存里放两分钟,登录取走即作废。
enum OpenListSessionStore {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let folderPasswordLock = NSLock()
        var oneTimeCodes: [String: (code: String, expiresAt: Date)] = [:]
        var sourcesNeedingCode: Set<String> = []
        var folderPasswords: [String: [String: String]] = [:]
    }

    private static let state = State()
    private static let oneTimeCodeLifetime: TimeInterval = 120

    static func tokenAccount(sourceID: String) -> String { "openlist-token.\(sourceID)" }
    static func folderPasswordAccount(sourceID: String) -> String { "openlist-folder-passwords.\(sourceID)" }

    /// 连接器用的钩子。`username` 决定令牌指纹:账号换了,旧令牌作废。
    static func hooks(sourceID: String, username: String) -> OpenListSessionHooks {
        let fingerprint = accountFingerprint(username)
        return OpenListSessionHooks(
            storedToken: { storedToken(sourceID: sourceID, fingerprint: fingerprint) },
            storeToken: { storeToken($0, sourceID: sourceID, fingerprint: fingerprint) },
            folderPassword: { folderPassword(exactly: $0, sourceID: sourceID) },
            takeOneTimeCode: { takeOneTimeCode(sourceID: sourceID) }
        )
    }

    // MARK: - 两步验证码

    /// 用户在选目录页 / 连接页输入的验证码,下一次登录用。
    static func setOneTimeCode(_ code: String, sourceID: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        state.lock.lock()
        defer { state.lock.unlock() }
        if trimmed.isEmpty {
            state.oneTimeCodes.removeValue(forKey: sourceID)
        } else {
            state.oneTimeCodes[sourceID] = (trimmed, Date().addingTimeInterval(oneTimeCodeLifetime))
        }
        state.sourcesNeedingCode.remove(sourceID)
    }

    static func takeOneTimeCode(sourceID: String) -> String? {
        state.lock.lock()
        defer { state.lock.unlock() }
        guard let entry = state.oneTimeCodes.removeValue(forKey: sourceID), entry.expiresAt > Date() else { return nil }
        return entry.code
    }

    /// 登录被要求两步验证码时记一笔,界面据此弹输入框(连接器抛的是不带类型的登录失败)。
    static func noteNeedsOneTimeCode(sourceID: String, needed: Bool) {
        state.lock.lock()
        defer { state.lock.unlock() }
        if needed { state.sourcesNeedingCode.insert(sourceID) } else { state.sourcesNeedingCode.remove(sourceID) }
    }

    static func needsOneTimeCode(sourceID: String) -> Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.sourcesNeedingCode.contains(sourceID)
    }

    // MARK: - 令牌

    private static func accountFingerprint(_ username: String) -> String {
        let digest = SHA256.hash(data: Data(username.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func storedToken(sourceID: String, fingerprint: String) -> String? {
        guard case .found(let stored) = KeychainService.localOnlyPasswordLookup(for: tokenAccount(sourceID: sourceID)) else {
            return nil
        }
        let parts = stored.split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0] == fingerprint, !parts[1].isEmpty else { return nil }
        return parts[1]
    }

    private static func storeToken(_ token: String?, sourceID: String, fingerprint: String) {
        let account = tokenAccount(sourceID: sourceID)
        guard let token, !token.isEmpty else {
            _ = KeychainService.deletePassword(for: account)
            return
        }
        if !KeychainService.setLocalOnlyPassword("\(fingerprint)\n\(token)", for: account) {
            plog("⚠️ OpenList token not persisted source=\(sourceID.prefix(8))")
        }
    }

    // MARK: - 文件夹密码

    /// 这一级目录上存的密码(上级由客户端逐级问)。
    static func folderPassword(exactly path: String, sourceID: String) -> String? {
        guard let key = OpenListAPIProtocol.normalizedPath(path) else { return nil }
        return folderPasswords(sourceID: sourceID)[key]
    }

    /// 存下用户为某个文件夹输入的密码。空串表示删掉这一级的密码。
    /// 整个「读缓存/钥匙串 → 修改 → 写钥匙串 → 更新缓存」在 `folderPasswordLock` 内串行执行,
    /// 避免同一源下两个文件夹同时保存密码时互相覆盖。
    @discardableResult
    static func saveFolderPassword(_ password: String, for path: String, sourceID: String) -> Bool {
        guard let key = OpenListAPIProtocol.normalizedPath(path) else { return false }
        return state.folderPasswordLock.withLock {
            var passwords = loadFolderPasswordsLocked(sourceID: sourceID)
            if password.isEmpty { passwords.removeValue(forKey: key) } else { passwords[key] = password }
            let account = folderPasswordAccount(sourceID: sourceID)
            let saved: Bool
            if passwords.isEmpty {
                saved = KeychainService.deletePassword(for: account)
            } else {
                guard let data = try? JSONEncoder().encode(passwords), let text = String(data: data, encoding: .utf8) else {
                    return false
                }
                saved = KeychainService.setPassword(text, for: account)
            }
            guard saved else { return false }
            state.lock.withLock { state.folderPasswords[sourceID] = passwords }
            return true
        }
    }

    private static func folderPasswords(sourceID: String) -> [String: String] {
        if let cached = state.lock.withLock({ state.folderPasswords[sourceID] }) {
            return cached
        }
        return state.folderPasswordLock.withLock {
            loadFolderPasswordsLocked(sourceID: sourceID)
        }
    }

    private static func loadFolderPasswordsLocked(sourceID: String) -> [String: String] {
        if let cached = state.lock.withLock({ state.folderPasswords[sourceID] }) {
            return cached
        }
        let decoded = KeychainService.getPassword(for: folderPasswordAccount(sourceID: sourceID))
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        state.lock.withLock { state.folderPasswords[sourceID] = decoded }
        return decoded
    }

    // MARK: - 删源

    /// 源被彻底删除时清掉它在本机留下的令牌与文件夹密码。
    @discardableResult
    static func deleteAll(sourceID: String) -> Bool {
        state.folderPasswordLock.withLock {
            state.lock.withLock {
                state.oneTimeCodes.removeValue(forKey: sourceID)
                state.sourcesNeedingCode.remove(sourceID)
                state.folderPasswords.removeValue(forKey: sourceID)
            }
            let tokenDeleted = KeychainService.deletePassword(for: tokenAccount(sourceID: sourceID))
            let passwordsDeleted = KeychainService.deletePassword(for: folderPasswordAccount(sourceID: sourceID))
            return tokenDeleted && passwordsDeleted
        }
    }
}
