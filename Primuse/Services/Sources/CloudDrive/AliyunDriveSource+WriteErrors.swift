import Foundation
import PrimuseKit

extension AliyunDriveSource {
    /// 上传、改动、删除收到 403 是哪一种。错误码写明没有权限的才算写不进去;空间不足、限流、欠费、风控、
    /// 文件在回收站、上传地址过期,还有没带错误码的,都是普通失败。
    nonisolated static func writeAccessError(body: Data, operation: String) -> any Error {
        let text = String(data: body.prefix(4_096), encoding: .utf8) ?? ""
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let rawCode = json["code"] as? String, !rawCode.isEmpty {
            let code = rawCode.lowercased()
            if code.contains("token") { return CloudDriveError.tokenExpired }
            // 这个应用或账号不许用这个接口:整个盘都一样。
            if code == "forbidden" || code.contains("scope") { return CloudDriveError.permissionDenied(.fileWrite) }
            // 「No Permission to access resource …」只说这一个文件或文件夹。
            if ["nopermission", "permissiondenied", "accessdenied", "readonly"].contains(where: code.contains) {
                return SourceFileMutationError.permissionDenied
            }
            return CloudDriveError.apiError(403, "\(rawCode): \(json["message"] as? String ?? operation)")
        }
        // 分片直接传到 OSS,回的是 XML;上传地址过期也用 AccessDenied,靠说明分辨。
        let lower = text.lowercased()
        if lower.contains("<code>accessdenied</code>"), !lower.contains("expired") {
            return SourceFileMutationError.permissionDenied
        }
        return CloudDriveError.apiError(403, text.isEmpty ? "Aliyun \(operation) failed" : text)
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
            throw writeAccessError(body: data, operation: operation)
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
            throw writeAccessError(body: data, operation: "delete")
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
