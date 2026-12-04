import Foundation
import PrimuseKit

extension ConnectorScanner {
    /// 看着像绕回上级的文件夹（见 `ScanDirectoryLoopPolicy`）不再往下走：同一批文件不会换个路径再进一遍曲库。
    nonisolated static func skipsLoopingDirectory(_ path: String) -> Bool {
        guard ScanDirectoryLoopPolicy.looksLikeLoop(path) else { return false }
        plog("↷ Skipped a folder that loops back into the scanned tree [\(RemoteLocationFingerprint.describe(path))]")
        return true
    }

    nonisolated static func isMissingPathError(_ error: Error) -> Bool {
        switch error {
        case CloudDriveError.fileNotFound,
             SourceError.pathNotFound,
             SourceError.fileNotFound:
            return true
        default:
            return false
        }
    }
}
