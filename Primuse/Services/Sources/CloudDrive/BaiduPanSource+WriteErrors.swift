import Foundation
import PrimuseKit

extension BaiduPanSource {
    /// Maps HTTP 403 on write, block upload, or delete endpoints to a write
    /// permission denial instead of token expiry, unless the JSON body
    /// explicitly reports an expired access token (`errno == 111`).
    nonisolated static func writeForbiddenError(data: Data) -> any Error {
        if let json = try? JSONSerialization.jsonObject(with: data.prefix(16 * 1024)) as? [String: Any],
           let errno = (json["errno"] as? NSNumber)?.intValue
            ?? (json["errno"] as? String).flatMap(Int.init),
           errno == 111 {
            return CloudDriveError.tokenExpired
        }
        return CloudDriveError.permissionDenied(.fileWrite)
    }

    nonisolated static func validateSidecarWriteHTTP(
        data: Data,
        response: URLResponse,
        stage: String
    ) throws -> [String: Any] {
        guard let http = response as? HTTPURLResponse else {
            throw CloudDriveError.invalidResponse
        }
        if http.statusCode == 401 { throw CloudDriveError.tokenExpired }
        if http.statusCode == 403 { throw writeForbiddenError(data: data) }
        guard (200...299).contains(http.statusCode) else {
            throw CloudDriveError.apiError(http.statusCode, "Baidu \(stage) HTTP failure")
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
