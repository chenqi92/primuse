import Foundation
import Testing
@testable import PrimuseKit

@Suite("WebDAV RFC 6578 sync-collection policy")
struct WebDAVSyncCollectionPolicyTests {
    @Test func detectsSyncCollectionCapabilityFromDAVHeaderAndProbeXML() throws {
        #expect(WebDAVSyncCollectionPolicy.optionsSupportsSyncCollection(davHeader: "1, 2, sync-collection"))
        #expect(WebDAVSyncCollectionPolicy.optionsSupportsSyncCollection(davHeader: "1,3,SYNC-COLLECTION"))
        #expect(!WebDAVSyncCollectionPolicy.optionsSupportsSyncCollection(davHeader: "1, 2"))
        #expect(!WebDAVSyncCollectionPolicy.optionsSupportsSyncCollection(davHeader: nil))

        let supportedXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/Music/</d:href>
            <d:propstat>
              <d:prop>
                <d:supported-report-set>
                  <d:supported-report><d:report><d:sync-collection/></d:report></d:supported-report>
                </d:supported-report-set>
                <d:sync-token>http://example.invalid/ns/sync/42</d:sync-token>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        let probe = try #require(WebDAVSyncCollectionPolicy.parseSyncTokenProbe(supportedXML))
        #expect(probe.supportsSyncCollection)
        #expect(probe.syncToken == "http://example.invalid/ns/sync/42")

        let unsupportedXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/Music/</d:href>
            <d:propstat>
              <d:prop><d:sync-token/></d:prop>
              <d:status>HTTP/1.1 404 Not Found</d:status>
            </d:propstat>
          </d:response>
        </d:multistatus>
        """.utf8)
        let missing = try #require(WebDAVSyncCollectionPolicy.parseSyncTokenProbe(unsupportedXML))
        #expect(!missing.supportsSyncCollection)
        #expect(missing.syncToken == nil)
    }

    @Test func parsesReportAndPlansIncrementalChangesAndDeletions() throws {
        let reportXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/Music/Artist/NewAlbum/</d:href>
            <d:propstat>
              <d:prop>
                <d:resourcetype><d:collection/></d:resourcetype>
                <d:getetag>"dir-1"</d:getetag>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/Music/Artist/Existing/02.flac</d:href>
            <d:propstat>
              <d:prop>
                <d:resourcetype/>
                <d:getetag>"file-2"</d:getetag>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <d:response>
            <d:href>/dav/Music/Artist/Existing/01.flac</d:href>
            <d:status>HTTP/1.1 404 Not Found</d:status>
          </d:response>
          <d:sync-token>http://example.invalid/ns/sync/43</d:sync-token>
        </d:multistatus>
        """.utf8)

        let report = try #require(WebDAVSyncCollectionPolicy.parseSyncCollectionReport(reportXML))
        #expect(report.nextSyncToken == "http://example.invalid/ns/sync/43")
        #expect(report.entries.count == 3)

        var index = SourceSyncIndex()
        index["path:/music/artist/existing/01.flac"] = SourceSyncIndexedItem(
            stableKey: "path:/music/artist/existing/01.flac",
            path: "/Music/Artist/Existing/01.flac",
            displayName: "01.flac",
            parentPath: "/Music/Artist/Existing",
            isDirectory: false,
            songIDs: ["song-1"],
            size: 100,
            modifiedDate: nil,
            revision: "\"file-1\""
        )

        let baseURL = try #require(URL(string: "https://dav.example.invalid/dav/"))
        let plan = WebDAVSyncCollectionPolicy.planChanges(
            reportsByRoot: [("/Music", report)],
            baseURL: baseURL,
            basePath: "/dav",
            index: index
        )
        #expect(!plan.requiresDeepScan)
        #expect(plan.changedSubtreeRoots == ["/Music/Artist/NewAlbum"])
        #expect(plan.changedParentPaths == ["/Music/Artist", "/Music/Artist/Existing"])
        #expect(plan.deletedStableKeys == ["path:/music/artist/existing/01.flac"])

        let deletedFolderXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response><d:href>/dav/Music/TempDir/</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>
          <d:response><d:href>/dav/Music/TempDir/01.flac</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>
          <d:response><d:href>/dav/Music/TempDir/Sub/02.flac</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>
          <d:sync-token>http://example.invalid/ns/sync/45</d:sync-token>
        </d:multistatus>
        """.utf8)
        let deletedFolderReport = try #require(WebDAVSyncCollectionPolicy.parseSyncCollectionReport(deletedFolderXML))
        let deletedPlan = WebDAVSyncCollectionPolicy.planChanges(
            reportsByRoot: [("/Music", deletedFolderReport)],
            baseURL: baseURL,
            basePath: "/dav",
            index: SourceSyncIndex()
        )
        #expect(!deletedPlan.requiresDeepScan)
        #expect(deletedPlan.changedParentPaths == ["/Music"])
        #expect(deletedPlan.changedSubtreeRoots.isEmpty)
    }

    @Test func failsClosedOnMissingTokenTruncationOrExpiredBackstop() throws {
        let truncatedXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/dav/Music/</d:href>
            <d:status>HTTP/1.1 507 Insufficient Storage</d:status>
          </d:response>
          <d:sync-token>http://example.invalid/ns/sync/44</d:sync-token>
        </d:multistatus>
        """.utf8)
        #expect(WebDAVSyncCollectionPolicy.parseSyncCollectionReport(truncatedXML) == nil)

        let missingTokenXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:"></d:multistatus>
        """.utf8)
        #expect(WebDAVSyncCollectionPolicy.parseSyncCollectionReport(missingTokenXML) == nil)

        let now = Date(timeIntervalSince1970: 1_850_000_000)
        let freshCursors = [
            WebDAVSyncCollectionPolicy.cursorKey(forRoot: "/Music"): "tok-1",
            WebDAVSyncCollectionPolicy.checkedAtCursorKey: String(now.timeIntervalSince1970 - 60),
        ]
        #expect(WebDAVSyncCollectionPolicy.hasUsableCursors(freshCursors, roots: ["/Music"], now: now))

        let expiredCursors = [
            WebDAVSyncCollectionPolicy.cursorKey(forRoot: "/Music"): "tok-1",
            WebDAVSyncCollectionPolicy.checkedAtCursorKey: String(
                now.timeIntervalSince1970 - WebDAVSyncCollectionPolicy.fullScanBackstopInterval - 1
            ),
        ]
        #expect(!WebDAVSyncCollectionPolicy.hasUsableCursors(expiredCursors, roots: ["/Music"], now: now))
    }
}
