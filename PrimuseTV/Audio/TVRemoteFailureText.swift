#if os(tvOS)
import Foundation
import PrimuseKit

/// How a network failure reads on the TV, shared by the engine and the
/// playback coordinator so both say the same thing.
enum TVRemoteFailureText {
    static func message(for failure: RemoteReadFailure) -> String {
        switch failure {
        case .noConnection: PMString("ext.tv.playback.noConnection")
        case .tooSlow: PMString("ext.tv.playback.tooSlow")
        }
    }

    /// A transport error that means the source could not be reached: no
    /// network, a dropped or refused connection, or a request that never got
    /// an answer. Looks through AVFoundation's wrapping to the URL error.
    static func failure(for error: Error?) -> RemoteReadFailure? {
        guard let error else { return nil }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed,
                 NSURLErrorTimedOut, NSURLErrorInternationalRoamingOff:
                return .noConnection
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return failure(for: underlying)
        }
        return nil
    }

    /// Whether the error represents explicit user refusal of authentication or
    /// cleartext HTTP consent (`URLError.Code.userAuthenticationRequired` /
    /// `.userCancelledAuthentication`), unwrapping AVFoundation's underlying error chain.
    static func isUserAuthenticationRefusal(_ error: Error?) -> Bool {
        guard let error else { return false }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           nsError.code == NSURLErrorUserAuthenticationRequired
            || nsError.code == NSURLErrorUserCancelledAuthentication {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error,
           isUserAuthenticationRefusal(underlying) {
            return true
        }
        if let multiple = nsError.userInfo[NSMultipleUnderlyingErrorsKey] as? [Error],
           multiple.contains(where: isUserAuthenticationRefusal) {
            return true
        }
        return false
    }
}
#endif
