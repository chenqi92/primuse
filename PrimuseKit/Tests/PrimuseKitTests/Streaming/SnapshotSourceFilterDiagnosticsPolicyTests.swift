import Foundation
import Testing
@testable import PrimuseKit

@Suite("Cloud snapshot source filter diagnostics policy")
struct SnapshotSourceFilterDiagnosticsPolicyTests {
    @Test("Marks empty library without configured or OAuth sources as expected skip")
    func emptyLibraryWithoutSourcesIsExpected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotDiag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyExport = Data(#"{"songs":[],"playlists":[]}"#.utf8)
        let diagnosis = SnapshotSourceFilterDiagnosticsPolicy.diagnose(
            stage: "stagedSourcesLookup",
            sourcesURL: dir.appendingPathComponent("sources.json"),
            deletionsURL: dir.appendingPathComponent("source-deletions.json"),
            cloudSources: nil,
            excludedSourceIDs: [],
            exportData: emptyExport
        )
        #expect(diagnosis.isExpectedEmptyWithoutOAuthSources)
        #expect(diagnosis.message.contains("expected: empty library songs=0"))
    }

    @Test("Surfaces concrete file/decode error and source counts when filtering fails")
    func reportsConcreteDecodeErrorAndSourceCounts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotDiagErr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourcesURL = dir.appendingPathComponent("sources.json")
        let deletionsURL = dir.appendingPathComponent("source-deletions.json")
        try Data("not-valid-json".utf8).write(to: sourcesURL)

        let nonEmptyExport = Data(#"{"songs":[{"id":"s1"}]}"#.utf8)
        let corrupted = SnapshotSourceFilterDiagnosticsPolicy.diagnose(
            stage: "explicitOrOneShot",
            sourcesURL: sourcesURL,
            deletionsURL: deletionsURL,
            cloudSources: nil,
            excludedSourceIDs: ["opted-out-1"],
            exportData: nonEmptyExport
        )
        #expect(!corrupted.isExpectedEmptyWithoutOAuthSources)
        #expect(corrupted.message.contains("DecodingError"))
        #expect(corrupted.message.contains("excluded=1"))
        #expect(corrupted.message.contains("emptyLibrary=false"))

        let oauthSource = MusicSource(id: "gd-1", name: "Google Drive", type: .googleDrive, host: "googleapis.com", authType: .oauth)
        let localSource = MusicSource(id: "loc-1", name: "Local", type: .local, basePath: "/Music")
        let malformedExport = SnapshotSourceFilterDiagnosticsPolicy.diagnose(
            stage: "oneGoPreparationInit",
            sourcesURL: sourcesURL,
            deletionsURL: deletionsURL,
            cloudSources: [oauthSource, localSource],
            excludedSourceIDs: [],
            exportData: Data("{broken".utf8)
        )
        #expect(!malformedExport.isExpectedEmptyWithoutOAuthSources)
        #expect(malformedExport.message.contains("sources=2 eligible=1 oauth=1 deviceLocal=1"))
        #expect(malformedExport.message.contains("invalidExportJSON"))
    }
}
