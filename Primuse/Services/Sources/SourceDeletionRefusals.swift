import Darwin
import Foundation
import PrimuseKit

/// 删一批歌时哪些位置拒绝了删除，剩下的不再逐首去试。一个文件没有权限只是它自己的事；只读的挂载或卷
/// 管它所在的共享文件夹，同一个源的别的文件夹照删；账号不许删、要重新登录则整个源都一样。
struct SourceDeletionRefusals: Sendable {
    enum Scope: Sendable { case folder, source }

    private struct Refusal: Sendable {
        let scope: Scope
        let failure: SongFileDeletionResult.Failure
    }

    private var source: Refusal?
    private var folders: [String: Refusal] = [:]
    /// 删成过的文件夹：之后的拒绝是那一个文件自己的。
    private var writableFolders: Set<String> = []

    static func scope(of error: any Error, depth: Int = 0) -> Scope? {
        guard !OperationCancellationPolicy.isCancellation(error) else { return nil }
        if MetadataWriteFailurePolicy.needsSignIn(error) { return .source }
        switch error {
        case CloudDriveError.permissionDenied(.fileWrite): return .source
        // Jellyfin、Emby 的删除权限可以按资料库给,一首被拒说明不了别的。
        case MusicServerDeletionError.notPermitted(.jellyfin), MusicServerDeletionError.notPermitted(.emby): return nil
        case is MusicServerDeletionError: return .source
        case SourceFileMutationError.readOnly: return .folder
        case SynologyError.fileOperationError(let code, _) where code == 411: return .folder
        default: break
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EROFS) { return .folder }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteVolumeReadOnlyError { return .folder }
        if depth < 8, let underlying = ns.userInfo[NSUnderlyingErrorKey] as? any Error {
            return scope(of: underlying, depth: depth + 1)
        }
        return nil
    }

    /// 这首所在的文件夹或整个源已经拒绝过：直接给出同样的结果。
    func outcome(for song: Song) -> SongFileDeletionOutcome? {
        guard let refusal = source ?? folders[Self.key(song)] else { return nil }
        var result = SongFileDeletionResult()
        result.failedPaths.append(.init(path: song.filePath, message: refusal.failure.message, reason: refusal.failure.reason))
        result.refusalScope = refusal.scope
        return SongFileDeletionOutcome(song: song, result: result)
    }

    mutating func note(_ result: SongFileDeletionResult, for song: Song) {
        if result.audioStatus == .deleted { writableFolders.insert(Self.key(song)) }
        guard let scope = result.refusalScope, let failure = result.failedPaths.first else { return }
        note(Refusal(scope: scope, failure: failure), folders: [Self.key(song)])
    }

    /// 一次请求删这一批时出的错。返回这一批是不是都一样被拒绝，不必再逐首确认。
    mutating func note(_ error: any Error, for songs: [Song]) -> Bool {
        guard let scope = Self.scope(of: error) else { return false }
        return note(Refusal(scope: scope, failure: .init(path: "", error: error)), folders: Set(songs.map(Self.key)))
    }

    @discardableResult
    private mutating func note(_ refusal: Refusal, folders keys: Set<String>) -> Bool {
        switch refusal.scope {
        case .source:
            source = refusal
            return true
        case .folder:
            guard keys.count == 1, let key = keys.first, !writableFolders.contains(key) else { return false }
            folders[key] = refusal
            return true
        }
    }

    private static func key(_ song: Song) -> String {
        TagWritebackFolderKey.key(sourceID: song.sourceID, filePath: song.filePath)
    }
}
