import Foundation

/// Pure Microsoft Graph JSON `$batch` helper for warming OneDrive pre-authenticated
/// `@microsoft.graph.downloadUrl` entries during metadata backfill.
///
/// Microsoft Graph limits each `$batch` request to at most 20 sub-requests.
public enum OneDriveBatchPrefetchPolicy {
    /// Hard per-request sub-request limit documented for Microsoft Graph `/$batch`.
    public static let maximumBatchSize = 20

    public struct BatchRequest: Sendable, Equatable {
        /// Map from sub-request string `"id"` (`"0"`, `"1"`, …) back to the original item path.
        public let idToPath: [String: String]
        /// UTF-8 JSON body ready to POST to `https://graph.microsoft.com/v1.0/$batch`.
        public let body: Data

        public init(idToPath: [String: String], body: Data) {
            self.idToPath = idToPath
            self.body = body
        }
    }

    /// Deduplicates `paths` (preserving order) and splits them into Microsoft Graph `$batch`
    /// payloads of at most `batchSize` (clamped to `1...maximumBatchSize`) GET sub-requests.
    public static func makeBatches(
        paths: [String],
        batchSize: Int = maximumBatchSize
    ) -> [BatchRequest] {
        let clampedBatchSize = min(max(1, batchSize), maximumBatchSize)
        var seen = Set<String>()
        var uniquePaths: [String] = []
        uniquePaths.reserveCapacity(paths.count)
        for path in paths where !path.isEmpty {
            if seen.insert(path).inserted {
                uniquePaths.append(path)
            }
        }
        guard !uniquePaths.isEmpty else { return [] }

        var batches: [BatchRequest] = []
        for start in stride(from: 0, to: uniquePaths.count, by: clampedBatchSize) {
            let slice = uniquePaths[start..<min(start + clampedBatchSize, uniquePaths.count)]
            var idToPath: [String: String] = [:]
            var requests: [[String: String]] = []
            requests.reserveCapacity(slice.count)
            for (offset, path) in slice.enumerated() {
                guard let encoded = encodedItemID(path) else { continue }
                let requestID = String(offset)
                idToPath[requestID] = path
                requests.append([
                    "id": requestID,
                    "method": "GET",
                    "url": "/me/drive/items/\(encoded)?$select=id,@microsoft.graph.downloadUrl",
                ])
            }
            guard !requests.isEmpty,
                  let body = try? JSONSerialization.data(withJSONObject: ["requests": requests]) else {
                continue
            }
            batches.append(BatchRequest(idToPath: idToPath, body: body))
        }
        return batches
    }

    /// Parses a Graph `$batch` response payload, extracting valid `@microsoft.graph.downloadUrl`
    /// values from 200 sub-responses and ignoring failed or missing sub-responses.
    public static func parseBatchResponse(
        _ data: Data,
        idToPath: [String: String]
    ) -> [String: URL] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responses = root["responses"] as? [[String: Any]] else {
            return [:]
        }
        var resolved: [String: URL] = [:]
        for item in responses {
            guard let id = stringID(item["id"]),
                  let path = idToPath[id],
                  let status = intStatus(item["status"]),
                  status == 200,
                  let body = item["body"] as? [String: Any],
                  let rawURL = body["@microsoft.graph.downloadUrl"] as? String,
                  let url = URL(string: rawURL) else {
                continue
            }
            resolved[path] = url
        }
        return resolved
    }

    private static func encodedItemID(_ itemID: String) -> String? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        let encoded = itemID.addingPercentEncoding(withAllowedCharacters: allowed)
        guard let encoded, !encoded.isEmpty else { return nil }
        return encoded
    }

    private static func stringID(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func intStatus(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}
