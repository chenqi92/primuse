import Foundation
import PrimuseKit

extension BaiduPanSource {
    /// 写入、上传、删除被拒,而且错误码写明是没有权限。别的(只回一个 403、令牌失效、限流)返回 nil,
    /// 照原来那样先刷新令牌或等一会儿再试。
    nonisolated static func writeRefusal(in data: Data) -> (any Error)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errno = (json["errno"] as? NSNumber)?.intValue ?? (json["errno"] as? String).flatMap(Int.init) else {
            return nil
        }
        return switch BaiduAPIErrorPolicy.writeRefusal(errno: errno) {
        case .account: CloudDriveError.permissionDenied(.fileWrite)
        case .location: SourceFileMutationError.permissionDenied
        case nil: nil
        }
    }

    nonisolated static func validateSidecarWriteHTTP(
        data: Data,
        response: URLResponse,
        stage: String
    ) throws -> [String: Any] {
        guard let http = response as? HTTPURLResponse else {
            throw CloudDriveError.invalidResponse
        }
        if let refusal = writeRefusal(in: data) { throw refusal }
        if http.statusCode == 401 { throw CloudDriveError.tokenExpired }
        guard (200...299).contains(http.statusCode) else {
            throw CloudDriveError.apiError(http.statusCode, "Baidu \(stage) HTTP failure")
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
