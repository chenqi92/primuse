import Foundation
import Testing
@testable import PrimuseKit

struct PalveniAccountAuthorizationTests {
    /// RFC 7636 附录 B 的例子。
    static let rfcVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    static let state = "c3RhdGUtMDEyMzQ1Njc4OWFiY2RlZg"
    static let code = String(repeating: "A", count: 40) + "b-_"

    var authorization: PalveniAccountAuthorization {
        PalveniAccountAuthorization(codeVerifier: Self.rfcVerifier, state: Self.state)
    }

    @Test func theChallengeIsTheBase64URLOfTheVerifiersSHA256() {
        #expect(authorization.codeChallenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func freshAuthorizationsHaveVerifiersAndStatesThePalveniSiteAccepts() throws {
        let verifierFormat = try Regex("^[A-Za-z0-9._~-]{43,128}$")
        let challengeFormat = try Regex("^[A-Za-z0-9_-]{43}$")
        let first = PalveniAccountAuthorization.make()
        let second = PalveniAccountAuthorization.make()
        for auth in [first, second] {
            #expect(auth.codeVerifier.wholeMatch(of: verifierFormat) != nil)
            #expect(auth.codeChallenge.wholeMatch(of: challengeFormat) != nil)
            #expect(auth.state.count == 43)
            #expect(auth.state.allSatisfy { $0.isASCII && !$0.isWhitespace })
        }
        #expect(first.codeVerifier != second.codeVerifier)
        #expect(first.state != second.state)
        #expect(first.codeVerifier != first.state)
    }

    @Test func theAuthorizeURLCarriesTheRegisteredClientAndAnEncodedRedirect() throws {
        let url = authorization.authorizeURL
        #expect(url.absoluteString == "https://palveni.com/connect/authorize?client_id=primuse"
            + "&redirect_uri=primuse%3A%2F%2Fpalveni-connect"
            + "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
            + "&code_challenge_method=S256"
            + "&state=\(Self.state)")
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.first { $0.name == "redirect_uri" }?.value == "primuse://palveni-connect")
        #expect(PalveniAccountAuthorization.percentEncoded("a b/+=:~") == "a%20b%2F%2B%3D%3A~")
    }

    @Test func aCallbackWithTheRightStateYieldsTheCode() throws {
        let url = try #require(URL(string: "primuse://palveni-connect?code=\(Self.code)&state=\(Self.state)"))
        #expect(try authorization.outcome(of: url) == .code(Self.code))
        // 主机名大小写不论;路径只认空或「/」。
        let upper = try #require(URL(string: "PRIMUSE://Palveni-Connect/?state=\(Self.state)&code=\(Self.code)"))
        #expect(try authorization.outcome(of: upper) == .code(Self.code))
    }

    @Test func cancellingOnTheWebPageIsADenialNotAnError() throws {
        let denied = try #require(URL(string: "primuse://palveni-connect?error=access_denied&state=\(Self.state)"))
        #expect(try authorization.outcome(of: denied) == .denied)
        let invalid = try #require(URL(string:
            "primuse://palveni-connect?error=invalid_request&error_description=bad&state=\(Self.state)"))
        #expect(try authorization.outcome(of: invalid) == .rejected(error: "invalid_request"))
    }

    @Test func callbacksThatAreNotOursOrCarryAnotherStateAreRefused() throws {
        func problem(_ string: String) throws -> PalveniAccountAuthorization.CallbackProblem? {
            let url = try #require(URL(string: string))
            do {
                _ = try authorization.outcome(of: url)
                return nil
            } catch let problem as PalveniAccountAuthorization.CallbackProblem {
                return problem
            } catch {
                return nil
            }
        }
        #expect(try problem("primuse://import-code?code=\(Self.code)&state=\(Self.state)") == .notThisCallback)
        #expect(try problem("viozi://palveni-connect?code=\(Self.code)&state=\(Self.state)") == .notThisCallback)
        #expect(try problem("primuse://palveni-connect/extra?code=\(Self.code)&state=\(Self.state)") == .notThisCallback)
        #expect(try problem("primuse://palveni-connect?code=\(Self.code)&state=other") == .stateMismatch)
        #expect(try problem("primuse://palveni-connect?code=\(Self.code)") == .stateMismatch)
        // state 不对时,连「取消」也不认:不是这一次登录的回调。
        #expect(try problem("primuse://palveni-connect?error=access_denied&state=other") == .stateMismatch)
        #expect(try problem("primuse://palveni-connect?state=\(Self.state)") == .missingCode)
        #expect(try problem("primuse://palveni-connect?code=short&state=\(Self.state)") == .missingCode)
        #expect(try problem("primuse://palveni-connect?code=\(String(repeating: "A", count: 42))%2B&state=\(Self.state)")
            == .missingCode)
    }

    @Test func theTokenRequestPostsJSONWithTheVerifier() throws {
        let request = authorization.tokenRequest(code: Self.code)
        #expect(request.url?.absoluteString == "https://palveni.com/api/connect/token")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(json == [
            "code": Self.code,
            "code_verifier": Self.rfcVerifier,
            "client_id": "primuse",
            "redirect_uri": "primuse://palveni-connect",
            "grant_type": "authorization_code",
        ])
    }

    @Test func aTicketAnswerIsRead() throws {
        let body = Data(#"{"ticket":"eyJhbGciOiJFZERTQSJ9.e30.c2ln","expiresAt":1800000300,"provider":"palveni"}"#.utf8)
        let ticket = try PalveniAccountAuthorization.ticket(status: 200, body: body).get()
        #expect(ticket.ticket == "eyJhbGciOiJFZERTQSJ9.e30.c2ln")
        #expect(ticket.expiresAt == Date(timeIntervalSince1970: 1_800_000_300))
    }

    @Test func tokenErrorsAreReadFromTheErrorBody() {
        typealias Failure = PalveniAccountAuthorization.TokenFailure
        func failure(_ status: Int, _ json: String) -> Failure? {
            if case .failure(let failure) = PalveniAccountAuthorization.ticket(status: status, body: Data(json.utf8)) {
                return failure
            }
            return nil
        }
        func body(_ code: String) -> String { #"{"error":{"code":"\#(code)","message":"x"}}"# }
        #expect(failure(400, body("invalid_request")) == .invalidRequest)
        #expect(failure(401, body("invalid_client")) == .invalidClient)
        #expect(failure(400, body("invalid_grant")) == .invalidGrant)
        #expect(failure(403, body("account_unavailable")) == .accountUnavailable)
        #expect(failure(503, body("connect_unavailable")) == .unavailable)
        #expect(failure(429, body("rate_limited")) == .rateLimited)
        // 没有错误体(例如代理回的页面):按状态码。
        #expect(failure(429, "<html>") == .rateLimited)
        #expect(failure(502, "<html>") == .server(status: 502, code: ""))
        #expect(failure(500, body("something_new")) == .server(status: 500, code: "something_new"))
        // 200 但内容不对。
        #expect(failure(200, "{}") == .server(status: 200, code: "malformed_answer"))
        #expect(failure(200, #"{"ticket":"  ","expiresAt":1}"#) == .server(status: 200, code: "malformed_answer"))
        #expect(failure(200, #"{"ticket":"t","expiresAt":0}"#) == .server(status: 200, code: "malformed_answer"))
    }
}
