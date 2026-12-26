import Foundation
import Testing
@testable import PrimuseKit

@Suite("OneDrive Graph $batch prefetch policy")
struct OneDriveBatchPrefetchPolicyTests {
    @Test("Deduplicates paths and splits requests into chunks of at most 20")
    func chunksAtTwenty() throws {
        let paths = (1...45).map { "item-\($0)" } + ["item-1", "item-2", ""]
        let batches = OneDriveBatchPrefetchPolicy.makeBatches(paths: paths)
        #expect(batches.count == 3)
        #expect(batches[0].idToPath.count == 20)
        #expect(batches[1].idToPath.count == 20)
        #expect(batches[2].idToPath.count == 5)

        let json = try #require(
            try JSONSerialization.jsonObject(with: batches[0].body) as? [String: Any]
        )
        let requests = try #require(json["requests"] as? [[String: String]])
        #expect(requests.count == 20)
        #expect(requests[0]["method"] == "GET")
        #expect(requests[0]["url"] == "/me/drive/items/item-1?$select=id,@microsoft.graph.downloadUrl")
    }

    @Test("Percent-encodes special item ID characters and parses only successful 200 responses")
    func encodesSpecialCharactersAndParsesPartialSuccess() throws {
        let specialID = "DRIVE!123#45"
        let batches = OneDriveBatchPrefetchPolicy.makeBatches(paths: [specialID, "missing", "ok-2"])
        #expect(batches.count == 1)
        let batch = batches[0]

        let payload = try #require(
            try JSONSerialization.jsonObject(with: batch.body) as? [String: Any]
        )
        let requests = try #require(payload["requests"] as? [[String: String]])
        #expect(requests[0]["url"]?.contains("DRIVE!123%2345") == true)

        let responseJSON: [String: Any] = [
            "responses": [
                [
                    "id": "0",
                    "status": 200,
                    "body": [
                        "id": specialID,
                        "@microsoft.graph.downloadUrl": "https://cdn.example.com/a",
                    ],
                ],
                [
                    "id": "1",
                    "status": 404,
                    "body": ["error": ["code": "itemNotFound"]],
                ],
                [
                    "id": "2",
                    "status": 200,
                    "body": [
                        "id": "ok-2",
                        "@microsoft.graph.downloadUrl": "https://cdn.example.com/b",
                    ],
                ],
            ],
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        let parsed = OneDriveBatchPrefetchPolicy.parseBatchResponse(
            responseData,
            idToPath: batch.idToPath
        )
        #expect(parsed.count == 2)
        #expect(parsed[specialID]?.absoluteString == "https://cdn.example.com/a")
        #expect(parsed["ok-2"]?.absoluteString == "https://cdn.example.com/b")
        #expect(parsed["missing"] == nil)
    }
}
