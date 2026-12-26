import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class RemoteProviderWritePermissionTests: XCTestCase {
    private func sampleSong(filePath: String, sourceID: String) -> Song {
        Song(
            id: UUID().uuidString,
            title: "Track",
            albumID: "album-1",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 210,
            fileFormat: .flac,
            filePath: filePath,
            sourceID: sourceID
        )
    }

    func testGoogleDriveReadOnlyScopeBlocksMutationsBeforeAnyHTTPRequest() async throws {
        let fixture = CloudHTTPFixture(responses: [.init(status: 500, body: Data("should not be called".utf8))])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let sourceID = "gd-ro-\(UUID().uuidString)"
        let source = GoogleDriveSource(
            sourceID: sourceID,
            session: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler(),
            storedAccessMode: .personalClient,
            tokenExtraProvider: { ["scope": "https://www.googleapis.com/auth/drive.readonly"] }
        )

        do {
            try await source.writeFile(data: Data([1, 2, 3]), to: "file123-cover.jpg")
            XCTFail("Expected readOnly error before sidecar write")
        } catch SourceFileMutationError.readOnly {}

        do {
            try await source.deleteFile(at: "file123")
            XCTFail("Expected readOnly error before delete")
        } catch SourceFileMutationError.readOnly {}

        let song = sampleSong(filePath: "file123", sourceID: sourceID)
        var edited = song
        edited.title = "Updated"
        do {
            _ = try await source.writeEmbeddedMetadata(
                original: song, updated: edited, coverData: nil, lyrics: .keep, writesTextTags: true
            )
            XCTFail("Expected readOnly preflight error before audio download")
        } catch EmbeddedMetadataCoordinatedWritebackError.accessDenied(_, let stage, let reason) {
            XCTAssertEqual(stage, .replace)
            XCTAssertEqual(reason, .readOnly)
        }

        XCTAssertEqual(fixture.requests.count, 0, "drive.readonly must reject locally with zero HTTP requests")
    }

    func testGoogleDriveDeleteFile403MapsPermissionAndScopeButNotQuota() async throws {
        let insufficientPermsBody = Data(#"{"error":{"code":403,"errors":[{"reason":"insufficientFilePermissions"}]}}"#.utf8)
        let scopeBody = Data(#"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}"#.utf8)
        let quotaBody = Data(#"{"error":{"code":403,"errors":[{"reason":"storageQuotaExceeded"}]}}"#.utf8)
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 403, body: insufficientPermsBody),
            .init(status: 403, body: scopeBody),
            .init(status: 403, body: quotaBody),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = GoogleDriveSource(
            sourceID: "gd-403-\(UUID().uuidString)",
            session: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler(),
            storedAccessMode: .legacyFullDrive,
            tokenExtraProvider: { ["scope": "https://www.googleapis.com/auth/drive"] }
        )

        do {
            try await source.deleteFile(at: "f1")
            XCTFail("Expected permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try await source.deleteFile(at: "f2")
            XCTFail("Expected CloudDriveError.permissionDenied(.fileWrite)")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        do {
            try await source.deleteFile(at: "f3")
            XCTFail("Expected apiError(403) for quota")
        } catch CloudDriveError.apiError(403, _) {}
    }

    func testOneDrive403DeleteAndUploadClassifyAccessDenied() async throws {
        let accessDeniedBody = Data(#"{"error":{"code":"accessDenied","innerError":{"code":"accessDenied"}}}"#.utf8)
        let claimsBody = Data(#"{"error":{"code":"accessDenied","innerError":{"code":"insufficient_claims"}}}"#.utf8)
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 403, body: accessDeniedBody),
            .init(status: 403, body: claimsBody),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = OneDriveSource(
            sourceID: "od-403-\(UUID().uuidString)",
            session: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler()
        )

        do {
            try await source.deleteFile(at: "item-1")
            XCTFail("Expected SourceFileMutationError.permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try await source.deleteFile(at: "item-2")
            XCTFail("Conditional access claims failure must stay apiError(403)")
        } catch CloudDriveError.apiError(403, _) {}

        let uploadDenied = OneDriveSource.uploadAccessError(status: 403, body: accessDeniedBody)
        XCTAssertEqual(SourceFileDeletionFailureReason.classify(uploadDenied), .permissionDenied)
        let claimsError = OneDriveSource.uploadAccessError(status: 403, body: claimsBody)
        XCTAssertNil(MetadataWriteFailurePolicy.denial(claimsError))
    }

    func testDropbox403MissingScopeAnd409NoWritePermissionOnUploadAndDelete() async throws {
        let missingScope = Data(#"{"error_summary":"missing_scope/...","error":{".tag":"missing_scope","required_scope":"files.content.write"}}"#.utf8)
        let deleteNoPerm = Data(#"{"error":{".tag":"path_write","path_write":{".tag":"no_write_permission"}}}"#.utf8)
        let uploadNoPerm = Data(#"{"error":{".tag":"path","reason":{".tag":"no_write_permission"}}}"#.utf8)
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 403, body: missingScope),
            .init(status: 403, body: missingScope),
            .init(status: 409, body: deleteNoPerm),
            .init(status: 409, body: uploadNoPerm),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = DropboxSource(
            sourceID: "dbx-\(UUID().uuidString)",
            session: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler()
        )

        do {
            try await source.writeFile(data: Data("abc".utf8), to: "/music/song.lrc")
            XCTFail("Expected missing_scope write denial")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        do {
            try await source.deleteFile(at: "/music/song.flac")
            XCTFail("Expected missing_scope delete denial")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        do {
            try await source.deleteFile(at: "/music/song.flac")
            XCTFail("Expected path_write no_write_permission denial")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try await source.writeFile(data: Data("abc".utf8), to: "/music/song.lrc")
            XCTFail("Expected upload no_write_permission denial")
        } catch SourceFileMutationError.permissionDenied {}

        let conflictBody = Data(#"{"error":{".tag":"path","reason":{".tag":"conflict"}}}"#.utf8)
        XCTAssertNil(DropboxSource.writeAccessDenial(status: 409, data: conflictBody))
    }

    func testAliyunDrive403ClassifiesPermissionVsQuotaAndSignature() async throws {
        let deniedJSON = Data(#"{"code":"ForbiddenNoPermission.File","message":"No permission"}"#.utf8)
        let quotaJSON = Data(#"{"code":"QuotaExhausted.Drive","message":"Drive full"}"#.utf8)
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 403, body: deniedJSON),
            .init(status: 403, body: quotaJSON),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = AliyunDriveSource(
            sourceID: "aliyun-\(UUID().uuidString)",
            session: session,
            tokenProvider: { "token" },
            initialDriveID: "drive-1",
            requests: CloudRequestScheduler()
        )

        do {
            try await source.deleteFile(at: "file-1")
            XCTFail("Expected write permission denied")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        do {
            try await source.deleteFile(at: "file-2")
            XCTFail("Quota error must stay apiError(403)")
        } catch CloudDriveError.apiError(403, _) {}

        let ossDenied = Data("<Error><Code>AccessDenied</Code></Error>".utf8)
        let ossExpiredSig = Data("<Error><Code>SignatureDoesNotMatch</Code></Error>".utf8)
        let resp403 = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://oss.invalid/part")!, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil
        ))
        do {
            try AliyunDriveSource.validatePartUploadResponse(data: ossDenied, response: resp403, operation: "part PUT")
            XCTFail("Expected OSS AccessDenied -> permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try AliyunDriveSource.validatePartUploadResponse(data: ossExpiredSig, response: resp403, operation: "part PUT")
            XCTFail("Expired OSS signature must stay apiError(403)")
        } catch CloudDriveError.apiError(403, _) {}
    }

    func testPan123403SeparatesWriteFromReadAndStopsUploadRetry() async throws {
        let fixture = CloudHTTPFixture(responses: [], responder: { request, _ in
            let path = request.url?.path ?? ""
            if path.contains("/api/v1/file/detail") {
                return .init(status: 200, body: Data(#"{"code":0,"data":{"filename":"01.flac","parentFileID":10}}"#.utf8))
            }
            if path.contains("/upload/v2/file/domain") {
                return .init(status: 200, body: Data(#"{"code":0,"data":["https://upload.123.invalid"]}"#.utf8))
            }
            return .init(status: 403, body: Data(#"{"code":403,"message":"Forbidden"}"#.utf8))
        })
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = Pan123Source(
            sourceID: "pan123-\(UUID().uuidString)",
            session: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler()
        )

        do {
            try await source.deleteFiles(at: ["1001"])
            XCTFail("Expected fileWrite permission denied")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        do {
            _ = try await source.listFiles(at: "/")
            XCTFail("Expected fileRead permission denied on list")
        } catch CloudDriveError.permissionDenied(.fileRead) {}

        let countBeforeUpload = fixture.requests.count
        do {
            try await source.writeFile(data: Data("lyrics".utf8), to: "1001.lrc")
            XCTFail("Expected fileWrite permission denied on singleStepUpload")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}
        let uploadCalls = fixture.requests.count - countBeforeUpload
        XCTAssertEqual(uploadCalls, 3, "Detail + domain + single upload 403 must not retry with domain refresh")
    }

    func testBaiduPan403MapsWritePermissionNotTokenExpiredUnlessErrno111() async throws {
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 403, body: Data(#"{"errno":31045,"errmsg":"no write permission"}"#.utf8)),
            .init(status: 403, body: Data(#"{"errno":31045,"errmsg":"no delete permission"}"#.utf8)),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = BaiduPanSource(
            sourceID: "baidu-\(UUID().uuidString)",
            session: session,
            tokenProvider: { "token" },
            requests: CloudRequestScheduler(),
            persistsLinks: false
        )

        do {
            try await source.writeFile(data: Data("lrc".utf8), to: "/music/track.lrc")
            XCTFail("Expected fileWrite permission denied")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        do {
            try await source.deleteFiles(at: ["/music/track.flac"])
            XCTFail("Expected fileWrite permission denied on delete")
        } catch CloudDriveError.permissionDenied(.fileWrite) {}

        let errno111 = BaiduPanSource.writeForbiddenError(data: Data(#"{"errno":111}"#.utf8))
        guard case CloudDriveError.tokenExpired = errno111 else {
            return XCTFail("Expected errno 111 to remain tokenExpired, got \(errno111)")
        }
    }

    func testWebDAV501ReadOnlyAndPropfind403PermissionDenied() async throws {
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 501, body: Data()),
            .init(status: 403, body: Data()),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let source = WebDAVSource(
            sourceID: "dav-\(UUID().uuidString)",
            host: "dav.invalid",
            useSsl: true,
            username: "u",
            password: "p",
            mutationSession: session
        )
        defer { Task { await source.disconnect() } }

        let response501 = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://dav.invalid/album.nfo")!, statusCode: 501, httpVersion: "HTTP/1.1", headerFields: nil
        ))
        do {
            try await source.validateMutationResponse(response501, operation: "PUT")
            XCTFail("Expected 501 -> readOnly")
        } catch SourceFileMutationError.readOnly {}

        do {
            try await source.deleteFile(at: "/music/track.flac")
            XCTFail("Expected DELETE 501 -> readOnly")
        } catch SourceFileMutationError.readOnly {}

        do {
            try await source.writeFile(data: Data("nfo".utf8), to: "/music/album.nfo")
            XCTFail("Expected PROPFIND 403 -> permissionDenied (not authenticationFailed)")
        } catch SourceFileMutationError.permissionDenied {}
    }

    func testQnap403MapsPermissionDeniedWithoutInvalidatingSession() async throws {
        let loginOK = Data(#"{"authPassed":1,"authSid":"sid-123"}"#.utf8)
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 200, body: loginOK),
            .init(status: 403, body: Data()),
            .init(status: 403, body: Data()),
            .init(status: 403, body: Data()),
            .init(status: 403, body: Data()),
            .init(status: 401, body: Data()),
        ])
        let session = fixture.session()
        defer {
            session.invalidateAndCancel()
            fixture.remove()
        }
        let api = QnapAPI(host: "qnap.invalid", port: 443, useSsl: true, session: session)
        let login = await api.login(account: "user", password: "pw")
        XCTAssertTrue(login.success)
        let loggedInAfterLogin = await api.isLoggedIn
        XCTAssertTrue(loggedInAfterLogin)

        do {
            try await api.uploadFile(data: Data("cover".utf8), toDirectory: "/Music", fileName: "cover.jpg", overwrite: true)
            XCTFail("Expected upload 403 -> permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try await api.createDirectory(name: "Sub", at: "/Music")
            XCTFail("Expected createDirectory 403 -> permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try await api.moveFile(named: "a.flac", from: "/Music", to: "/Archive", overwrite: false)
            XCTFail("Expected moveFile 403 -> permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        do {
            try await api.deleteFile(path: "/Music/a.flac")
            XCTFail("Expected deleteFile 403 -> permissionDenied")
        } catch SourceFileMutationError.permissionDenied {}

        let stillLoggedIn = await api.isLoggedIn
        XCTAssertTrue(stillLoggedIn, "HTTP 403 on write/delete/move must preserve the QNAP login session")

        do {
            try await api.deleteFile(path: "/Music/a.flac")
            XCTFail("Expected 401 -> authenticationFailed")
        } catch SourceError.authenticationFailed {}
        let loggedInAfter401 = await api.isLoggedIn
        XCTAssertFalse(loggedInAfter401, "HTTP 401 must still invalidate the QNAP session")
    }
}
