import Foundation
import Testing
@testable import PrimuseKit

@Test func s3ListBucketResultParserHandlesFractionalTimestampsSpacesAndFolderPlaceholders() throws {
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Name>primuse-qa-music</Name>
        <Prefix>ExplicitFolder/</Prefix>
        <MaxKeys>1000</MaxKeys>
        <IsTruncated>false</IsTruncated>
        <Contents>
            <ETag>"d41d8cd98f00b204e9800998ecf8427e"</ETag>
            <Key>ExplicitFolder/</Key>
            <LastModified>2026-12-01T01:26:48.837Z</LastModified>
            <Size>0</Size>
        </Contents>
        <Contents>
            <ETag>"7cf7cc124b01aaad9f75381643e3a899"</ETag>
            <Key>ExplicitFolder/ Intro .flac </Key>
            <LastModified>2026-12-01T01:26:48.905Z</LastModified>
            <Size>10456279</Size>
        </Contents>
        <CommonPrefixes>
            <Prefix>ExplicitFolder/Sub &amp; Dir/</Prefix>
        </CommonPrefixes>
    </ListBucketResult>
    """
    let page = try S3ListBucketResultParser.parse(data: Data(xml.utf8), prefix: "ExplicitFolder/")
    #expect(page.isTruncated == false)
    #expect(page.entries.count == 2)
    let file = try #require(page.entries.first { !$0.isDirectory })
    #expect(file.path == "ExplicitFolder/ Intro .flac ")
    #expect(file.name == " Intro .flac ")
    #expect(file.size == 10_456_279)
    #expect(file.modifiedDate != nil)
    #expect(file.revision == #""7cf7cc124b01aaad9f75381643e3a899""#)
    let folder = try #require(page.entries.first { $0.isDirectory })
    #expect(folder.path == "ExplicitFolder/Sub & Dir/")
    #expect(folder.name == "Sub & Dir")
}

@Test func s3ErrorClassifierSeparatesPermissionAuthAndMissingObjects() {
    let accessDenied = Data("<?xml version=\"1.0\"?><Error><Code>AccessDenied</Code></Error>".utf8)
    let badSig = Data("<?xml version=\"1.0\"?><Error><Code>SignatureDoesNotMatch</Code></Error>".utf8)
    let noSuchKey = Data("<?xml version=\"1.0\"?><Error><Code>NoSuchKey</Code></Error>".utf8)
    let noSuchBucket = Data("<?xml version=\"1.0\"?><Error><Code>NoSuchBucket</Code></Error>".utf8)
    #expect(S3ErrorResponseClassifier.classifyMutationFailure(statusCode: 403, body: accessDenied) == .permissionDenied)
    #expect(S3ErrorResponseClassifier.classifyMutationFailure(statusCode: 403, body: badSig) == .authenticationFailed)
    #expect(S3ErrorResponseClassifier.classifyMutationFailure(statusCode: 401, body: Data()) == .authenticationFailed)
    #expect(S3ErrorResponseClassifier.classifyMutationFailure(statusCode: 404, body: noSuchKey) == .missingObject)
    #expect(S3ErrorResponseClassifier.classifyMutationFailure(statusCode: 404, body: noSuchBucket) == .missingBucket)
}

@Test func s3ErrorCodeIsReadFromTheErrorBodyAndOnlyCredentialCodesCountAsRejectedCredentials() {
    let oss = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <Error>
      <Code>SecondLevelDomainForbidden</Code>
      <Message>Please use virtual hosted style to access.</Message>
      <RequestId>5F1E</RequestId>
      <HostId>oss-cn-hangzhou.aliyuncs.com</HostId>
    </Error>
    """.utf8)
    #expect(S3ErrorResponseClassifier.errorCode(in: oss) == "SecondLevelDomainForbidden")
    let aws = Data("<Error><Code> SignatureDoesNotMatch </Code><StringToSign>x</StringToSign></Error>".utf8)
    #expect(S3ErrorResponseClassifier.errorCode(in: aws) == "SignatureDoesNotMatch")
    #expect(S3ErrorResponseClassifier.errorCode(in: Data()) == nil)
    #expect(S3ErrorResponseClassifier.errorCode(in: Data("<html>Forbidden</html>".utf8)) == nil)
    #expect(S3ErrorResponseClassifier.errorCode(in: Data("<Error><Code>bad code <x></Code></Error>".utf8)) == nil)
    #expect(S3ErrorResponseClassifier.errorCode(in: Data("<Error><Code>Unclosed".utf8)) == nil)

    for code in ["AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken"] {
        #expect(S3ErrorResponseClassifier.isCredentialRejection(code: code))
    }
    #expect(S3ErrorResponseClassifier.isCredentialRejection(code: nil))
    #expect(S3ErrorResponseClassifier.isCredentialRejection(code: "SecondLevelDomainForbidden") == false)
    #expect(S3ErrorResponseClassifier.isCredentialRejection(code: "RequestTimeTooSkewed") == false)
}

@Test func s3AccessDeniedOnOnePrefixIsAFolderTheScanSkipsNotARejectedKey() {
    #expect(S3ErrorResponseClassifier.deniesOnlyPrefix(statusCode: 403, code: "AccessDenied", prefix: "Music/Private/"))
    // 桶根被拒、401、没有错误码、错误码说的是密钥或签名：照旧算凭据被拒。
    #expect(!S3ErrorResponseClassifier.deniesOnlyPrefix(statusCode: 403, code: "AccessDenied", prefix: ""))
    #expect(!S3ErrorResponseClassifier.deniesOnlyPrefix(statusCode: 401, code: "AccessDenied", prefix: "Music/"))
    #expect(!S3ErrorResponseClassifier.deniesOnlyPrefix(statusCode: 403, code: nil, prefix: "Music/"))
    #expect(!S3ErrorResponseClassifier.deniesOnlyPrefix(statusCode: 403, code: "SignatureDoesNotMatch", prefix: "Music/"))
}
