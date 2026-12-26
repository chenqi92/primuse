import Foundation
import PrimuseKit

extension AliyunDriveSource {
    /// Classifies HTTP 403 write/upload/delete responses from Aliyun PDS and OSS.
    /// Explicit permission/scope/read-only refusals map to write-permission denial;
    /// quota, rate-limit, token-expiry, and presigned-URL expiry failures remain
    /// regular API errors so they are never mistaken for a read-only drive.
    nonisolated static func writeAccessError(status: Int, body: Data, operation: String) -> any Error {
        guard status == 403 else {
            return CloudDriveError.apiError(
                status,
                String(data: body.prefix(4_096), encoding: .utf8) ?? "Aliyun \(operation) failed"
            )
        }
        if let json = try? JSONSerialization.jsonObject(with: body.prefix(16 * 1024)) as? [String: Any],
           let rawCode = json["code"] as? String, !rawCode.isEmpty {
            let code = rawCode.lowercased()
            if code.contains("token") || code.contains("expired") {
                return CloudDriveError.tokenExpired
            }
            if code.contains("quota") || code.contains("space") || code.contains("rate") || code.contains("limit")
                || code.contains("signature") {
                return CloudDriveError.apiError(status, "\(rawCode): \(json["message"] as? String ?? operation)")
            }
            if code.contains("permission") || code.contains("accessdenied") || code.contains("scope")
                || code.contains("readonly") || code.hasPrefix("forbidden") {
                return CloudDriveError.permissionDenied(.fileWrite)
            }
            return CloudDriveError.apiError(status, "\(rawCode): \(json["message"] as? String ?? operation)")
        }
        let text = String(data: body.prefix(4_096), encoding: .utf8) ?? ""
        let lower = text.lowercased()
        if lower.contains("<code") {
            if lower.contains("signaturedoesnotmatch") || lower.contains("invalidaccesskeyid")
                || lower.contains("request has expired") || lower.contains("expiredtoken") {
                return CloudDriveError.apiError(status, text)
            }
            if lower.contains("<code") && lower.contains("accessdenied") {
                return SourceFileMutationError.permissionDenied
            }
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return CloudDriveError.permissionDenied(.fileWrite)
        }
        return CloudDriveError.apiError(status, text)
    }

    nonisolated static func validatePartUploadResponse(
        data: Data,
        response: URLResponse,
        operation: String
    ) throws {
        guard let http = response as? HTTPURLResponse else {
            throw CloudDriveError.invalidResponse
        }
        if http.statusCode == 401 { throw CloudDriveError.tokenExpired }
        if http.statusCode == 403 {
            throw writeAccessError(status: 403, body: data, operation: operation)
        }
        guard (200...299).contains(http.statusCode) else {
            throw CloudDriveError.apiError(
                http.statusCode,
                String(data: data.prefix(4_096), encoding: .utf8) ?? "Aliyun \(operation) failed"
            )
        }
    }

    nonisolated static func validateDeleteResponse(data: Data, http: HTTPURLResponse) throws {
        if http.statusCode == 403 {
            throw writeAccessError(status: 403, body: data, operation: "delete")
        }
        guard (200...299).contains(http.statusCode) else {
            throw CloudDriveError.apiError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let code = json["code"] as? String, !code.isEmpty {
            throw CloudDriveError.apiError(http.statusCode, "\(code): \(json["message"] as? String ?? "")")
        }
    }
}
