import Foundation

/// Decides whether a persisted cloud-sync cursor is still safe to reuse after
/// the app's supported source types change. An older build can consume a
/// CloudKit change for a source type it cannot decode; without a cursor reset,
/// upgrading that device never delivers the skipped record again.
public enum CloudSourceTypeCompatibilityPolicy {
    public enum PersistedStateAction: Equatable, Sendable {
        case preserve
        case resetAndRefetch
    }

    public static var currentFingerprint: String {
        fingerprint(for: MusicSourceType.allCases.map(\.rawValue))
    }

    public static func fingerprint(for rawValues: [String]) -> String {
        Array(Set(rawValues)).sorted().joined(separator: "\u{1F}")
    }

    /// 只有「现在认识、上次不认识」的类型才可能被旧版本跳过，才需要丢游标重拉；
    /// 只是少了类型（上次的集合包含现在的）时游标照旧可用。没有记录过指纹的
    /// 旧版本无从判断，仍然重拉一次。
    public static func action(
        storedFingerprint: String?,
        currentFingerprint: String = currentFingerprint
    ) -> PersistedStateAction {
        guard let storedFingerprint else { return .resetAndRefetch }
        guard storedFingerprint != currentFingerprint else { return .preserve }
        let stored = Set(storedFingerprint.split(separator: "\u{1F}").map(String.init))
        let current = Set(currentFingerprint.split(separator: "\u{1F}").map(String.init))
        return current.isSubset(of: stored) ? .preserve : .resetAndRefetch
    }
}
