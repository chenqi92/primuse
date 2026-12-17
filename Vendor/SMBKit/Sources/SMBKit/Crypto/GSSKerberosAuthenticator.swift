import Darwin
import Foundation
#if canImport(GSS)
import GSS
#endif

/// Native Kerberos (`krb5` / SPNEGO) authenticator backed by Apple's `GSS.framework` on macOS and iOS.
/// Calls `GSS.framework` strictly with the `krb5` mechanism OID (`1.2.840.113554.1.2.2`) so Heimdal never
/// silently downgrades to internal NTLM, and wraps/unwraps RFC 4178 SPNEGO (`[MS-SPNG]`) deterministically.
internal final class GSSKerberosAuthenticator {
    internal struct StepOutput: Sendable {
        let token: Data
        let isComplete: Bool
    }

    #if canImport(GSS)
    internal static let isSupported = true
    private static let continueNeededBit: OM_uint32 = 1 << OM_uint32(GSS_C_SUPPLEMENTARY_OFFSET)

    // Lookup permanent canonical `gss_OID` descriptors exported by `GSS.framework` via `dlsym(RTLD_DEFAULT, ...)`
    // so pointers remain valid for the lifetime of `gss_OID_set` (which shallow-copies `gss_OID_desc`) without
    // referencing C mutable global variables directly in Swift 6 strict concurrency mode.
    private static func canonicalOID(_ symbol: String) throws -> gss_OID {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let raw = symbol.withCString({ dlsym(rtldDefault, $0) }) else {
            throw SMBError.unsupportedFeature("Missing GSS OID symbol \(symbol)")
        }
        return raw.assumingMemoryBound(to: gss_OID_desc.self)
    }

    private static var krb5MechOID: gss_OID {
        get throws { try canonicalOID("__gss_krb5_mechanism_oid_desc") }
    }
    private static var krb5PrincipalNameOID: gss_OID {
        get throws { try canonicalOID("__gss_krb5_nt_principal_name_oid_desc") }
    }
    private static var hostbasedServiceOID: gss_OID {
        get throws { try canonicalOID("__gss_c_nt_hostbased_service_oid_desc") }
    }
    private static var userNameOID: gss_OID {
        get throws { try canonicalOID("__gss_c_nt_user_name_oid_desc") }
    }
    private static var inquireSessionKeyOID: gss_OID {
        get throws { try canonicalOID("__gss_c_inq_sspi_session_key_oid_desc") }
    }

    // Full DER-encoded OID TLVs for SPNEGO NegTokenInit ([MS-SPNG]):
    // SPNEGO: 1.3.6.1.5.5.2
    private static let derSPNEGOOID: [UInt8] = [0x06, 0x06, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x02]
    // Standard Kerberos v5: 1.2.840.113554.1.2.2
    private static let derKrb5OID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x12, 0x01, 0x02, 0x02]
    // MS-KRB5: 1.2.840.48018.1.2.2
    private static let derMSKrb5OID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x82, 0xF7, 0x12, 0x01, 0x02, 0x02]

    private var targetName: gss_name_t?
    private var credentialHandle: gss_cred_id_t?
    private var contextHandle: gss_ctx_id_t?
    private var isFirstStep = true

    internal init(serverPrincipalHost: String, credential: SMBCredential) throws {
        Self.syncCustomCredentialCacheFromEnvironment()

        let trimmedTarget = serverPrincipalHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else {
            throw SMBError.invalidConfiguration("Empty Kerberos server principal host")
        }

        let inferredRealm: String? = {
            if let at = credential.username.firstIndex(of: "@") {
                let r = String(credential.username[credential.username.index(after: at)...])
                if !r.isEmpty { return r.uppercased() }
            }
            if credential.domain.contains(".") {
                return credential.domain.uppercased()
            }
            return nil
        }()

        if trimmedTarget.contains("/") {
            self.targetName = try Self.importName(trimmedTarget, oid: try Self.krb5PrincipalNameOID)
        } else {
            let cleanHost = NTLMAuthenticator.sanitizeTargetHost(trimmedTarget)
            guard !cleanHost.isEmpty else {
                throw SMBError.invalidConfiguration("Empty Kerberos server principal host")
            }
            if let realm = inferredRealm {
                self.targetName = try Self.importName("cifs/\(cleanHost)@\(realm)", oid: try Self.krb5PrincipalNameOID)
            } else {
                self.targetName = try Self.importName("cifs@\(cleanHost)", oid: try Self.hostbasedServiceOID)
            }
        }

        do {
            self.credentialHandle = try Self.acquireKerberosCredential(for: credential)
        } catch {
            if self.targetName != nil {
                var minor: OM_uint32 = 0
                gss_release_name(&minor, &self.targetName)
            }
            throw error
        }
    }

    deinit {
        var minor: OM_uint32 = 0
        if contextHandle != nil {
            gss_delete_sec_context(&minor, &contextHandle, nil)
        }
        if credentialHandle != nil {
            gss_release_cred(&minor, &credentialHandle)
        }
        if targetName != nil {
            gss_release_name(&minor, &targetName)
        }
    }

    private static func syncCustomCredentialCacheFromEnvironment() {
        if let rawCC = getenv("KRB5CCNAME") {
            var minor: OM_uint32 = 0
            _ = gss_krb5_ccache_name(&minor, rawCC, nil)
        }
    }

    /// Checks whether the current user has a default Kerberos ticket in the system credential cache.
    internal static func hasDefaultKerberosTicket() -> Bool {
        syncCustomCredentialCacheFromEnvironment()
        guard let oidSet = try? makeKerberosOIDSet() else { return false }
        defer {
            var setCopy: gss_OID_set? = oidSet
            var minor: OM_uint32 = 0
            gss_release_oid_set(&minor, &setCopy)
        }
        var minor: OM_uint32 = 0
        var cred: gss_cred_id_t?
        let major = gss_acquire_cred(&minor, nil, 0, oidSet, GSS_C_INITIATE, &cred, nil, nil)
        if cred != nil {
            var relMinor: OM_uint32 = 0
            gss_release_cred(&relMinor, &cred)
        }
        return major == GSS_S_COMPLETE
    }

    /// Advances the Kerberos initiator state machine by one token exchange, wrapping outbound tokens in SPNEGO.
    internal func step(incomingToken: Data?) throws -> StepOutput {
        Self.syncCustomCredentialCacheFromEnvironment()
        guard let target = targetName else {
            throw SMBError.authenticationFailed(.logonFailure)
        }
        let krb5OID = try Self.krb5MechOID

        let unwrappedInput: Data?
        if let incomingToken, !incomingToken.isEmpty {
            unwrappedInput = Self.unwrapSPNEGOResponseToken(incomingToken)
            if unwrappedInput == nil && !isFirstStep {
                return StepOutput(token: Data(), isComplete: true)
            }
        } else {
            unwrappedInput = nil
        }

        var minor: OM_uint32 = 0
        var outputDesc = gss_buffer_desc(length: 0, value: nil)
        defer {
            if outputDesc.value != nil {
                var relMinor: OM_uint32 = 0
                gss_release_buffer(&relMinor, &outputDesc)
            }
        }

        let reqFlags = OM_uint32(GSS_C_MUTUAL_FLAG | GSS_C_INTEG_FLAG)
        var retFlags: OM_uint32 = 0

        let major: OM_uint32
        if let unwrappedInput, !unwrappedInput.isEmpty {
            major = unwrappedInput.withUnsafeBytes { rawPtr in
                var inputDesc = gss_buffer_desc(
                    length: unwrappedInput.count,
                    value: UnsafeMutableRawPointer(mutating: rawPtr.baseAddress)
                )
                return gss_init_sec_context(
                    &minor,
                    credentialHandle,
                    &contextHandle,
                    target,
                    krb5OID,
                    reqFlags,
                    0,
                    nil,
                    &inputDesc,
                    nil,
                    &outputDesc,
                    &retFlags,
                    nil
                )
            }
        } else {
            var emptyInput = gss_buffer_desc(length: 0, value: nil)
            major = gss_init_sec_context(
                &minor,
                credentialHandle,
                &contextHandle,
                target,
                krb5OID,
                reqFlags,
                0,
                nil,
                &emptyInput,
                nil,
                &outputDesc,
                &retFlags,
                nil
            )
        }

        guard major == GSS_S_COMPLETE || major == Self.continueNeededBit else {
            throw SMBError.authenticationFailed(.logonFailure)
        }

        let rawKrbToken: Data
        if outputDesc.length > 0, let ptr = outputDesc.value {
            rawKrbToken = Data(bytes: ptr, count: Int(outputDesc.length))
        } else {
            rawKrbToken = Data()
        }

        let spnegoOut: Data
        if rawKrbToken.isEmpty {
            spnegoOut = Data()
        } else if isFirstStep {
            spnegoOut = Self.wrapSPNEGONegTokenInit(krb5Token: rawKrbToken)
        } else {
            spnegoOut = Self.wrapSPNEGONegTokenResp(krb5Token: rawKrbToken)
        }
        isFirstStep = false

        return StepOutput(
            token: spnegoOut,
            isComplete: major == GSS_S_COMPLETE
        )
    }

    /// Exports the negotiated raw Kerberos session key (16 bytes for AES-128 / RC4, 32 bytes for AES-256).
    internal func exportSessionKey() throws -> Data {
        guard let ctx = contextHandle else {
            throw SMBError.authenticationFailed(.logonFailure)
        }
        let sessionKeyOID = try Self.inquireSessionKeyOID
        var minor: OM_uint32 = 0
        let slot = UnsafeMutablePointer<gss_buffer_set_t?>.allocate(capacity: 1)
        slot.initialize(to: nil)
        defer {
            if slot.pointee != nil {
                var relMinor: OM_uint32 = 0
                gss_release_buffer_set(&relMinor, slot)
            }
            slot.deinitialize(count: 1)
            slot.deallocate()
        }

        let nonnullTypedPtr = UnsafeMutableRawPointer(slot).assumingMemoryBound(to: gss_buffer_set_t.self)
        let major = gss_inquire_sec_context_by_oid(&minor, ctx, sessionKeyOID, nonnullTypedPtr)
        guard major == GSS_S_COMPLETE,
              let setPtr = slot.pointee,
              setPtr.pointee.count >= 1,
              let elements = setPtr.pointee.elements else {
            throw SMBError.authenticationFailed(.logonFailure)
        }
        let first = elements[0]
        guard first.length > 0, let val = first.value else {
            throw SMBError.authenticationFailed(.logonFailure)
        }
        return Data(bytes: val, count: Int(first.length))
    }

    // MARK: - Deterministic SPNEGO ASN.1 DER Framing for Kerberos Tokens ([MS-SPNG])

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data()
        out.append(tag)
        let n = content.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else if n <= 0xFF {
            out.append(0x81)
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(0x82)
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
        } else {
            out.append(0x83)
            out.append(UInt8((n >> 16) & 0xFF))
            out.append(UInt8((n >> 8) & 0xFF))
            out.append(UInt8(n & 0xFF))
        }
        out.append(content)
        return out
    }

    private static func wrapSPNEGONegTokenInit(krb5Token: Data) -> Data {
        var oidList = Data(derKrb5OID)
        oidList.append(contentsOf: derMSKrb5OID)
        let mechTypes = derTLV(tag: 0xA0, content: derTLV(tag: 0x30, content: oidList))
        let mechToken = derTLV(tag: 0xA2, content: derTLV(tag: 0x04, content: krb5Token))
        var seqBody = Data()
        seqBody.append(mechTypes)
        seqBody.append(mechToken)
        let negTokenInit = derTLV(tag: 0xA0, content: derTLV(tag: 0x30, content: seqBody))
        var appBody = Data(derSPNEGOOID)
        appBody.append(negTokenInit)
        return derTLV(tag: 0x60, content: appBody)
    }

    private static func wrapSPNEGONegTokenResp(krb5Token: Data) -> Data {
        let responseToken = derTLV(tag: 0xA2, content: derTLV(tag: 0x04, content: krb5Token))
        return derTLV(tag: 0xA1, content: derTLV(tag: 0x30, content: responseToken))
    }

    private static func unwrapSPNEGOResponseToken(_ buffer: Data) -> Data? {
        guard !buffer.isEmpty else { return nil }
        if buffer[buffer.startIndex] == 0x60 {
            return buffer
        }
        guard let outerSeq = readDERTLV(in: buffer, from: 0, expectedTag: 0xA1),
              let seq = readDERTLV(in: outerSeq.value, from: 0, expectedTag: 0x30) else {
            return buffer
        }
        var cursor = 0
        while cursor < seq.value.count {
            guard let field = readAnyDERTLV(in: seq.value, from: cursor) else { break }
            cursor = field.nextOffset
            if field.tag == 0xA2 {
                if let octet = readDERTLV(in: field.value, from: 0, expectedTag: 0x04) {
                    return octet.value
                }
            }
        }
        return nil
    }

    private static func readAnyDERTLV(in data: Data, from offset: Int) -> (tag: UInt8, value: Data, nextOffset: Int)? {
        guard offset + 2 <= data.count else { return nil }
        let base = data.startIndex
        let tag = data[base + offset]
        let lenByte = data[base + offset + 1]
        var len = 0
        var hdrLen = 2
        if lenByte < 0x80 {
            len = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count >= 1, count <= 3, offset + 2 + count <= data.count else { return nil }
            for i in 0..<count {
                len = (len << 8) | Int(data[base + offset + 2 + i])
            }
            hdrLen = 2 + count
        }
        guard offset + hdrLen + len <= data.count else { return nil }
        let start = base + offset + hdrLen
        return (tag, Data(data[start..<(start + len)]), offset + hdrLen + len)
    }

    private static func readDERTLV(in data: Data, from offset: Int, expectedTag: UInt8) -> (value: Data, nextOffset: Int)? {
        guard let parsed = readAnyDERTLV(in: data, from: offset), parsed.tag == expectedTag else {
            return nil
        }
        return (parsed.value, parsed.nextOffset)
    }

    // MARK: - GSS Helpers

    private static func makeKerberosOIDSet() throws -> gss_OID_set {
        let krb5OID = try krb5MechOID
        var minor: OM_uint32 = 0
        var oidSet: gss_OID_set?
        guard gss_create_empty_oid_set(&minor, &oidSet) == GSS_S_COMPLETE,
              var createdSet = oidSet else {
            throw SMBError.authenticationFailed(.insufficientResources)
        }
        let addStatus = gss_add_oid_set_member(&minor, krb5OID, &createdSet)
        guard addStatus == GSS_S_COMPLETE else {
            var relSet: gss_OID_set? = createdSet
            gss_release_oid_set(&minor, &relSet)
            throw SMBError.authenticationFailed(.insufficientResources)
        }
        return createdSet
    }

    private static func importName(_ string: String, oid: gss_OID) throws -> gss_name_t {
        let utf8 = Data(string.utf8)
        var minor: OM_uint32 = 0
        var imported: gss_name_t?
        let major = utf8.withUnsafeBytes { rawPtr in
            var buf = gss_buffer_desc(
                length: utf8.count,
                value: UnsafeMutableRawPointer(mutating: rawPtr.baseAddress)
            )
            return gss_import_name(&minor, &buf, oid, &imported)
        }
        guard major == GSS_S_COMPLETE, let result = imported else {
            throw SMBError.authenticationFailed(.logonFailure)
        }
        return result
    }

    private static func acquireKerberosCredential(for credential: SMBCredential) throws -> gss_cred_id_t {
        let krb5Set = try makeKerberosOIDSet()
        defer {
            var setCopy: gss_OID_set? = krb5Set
            var minor: OM_uint32 = 0
            gss_release_oid_set(&minor, &setCopy)
        }

        var userPrincipal: gss_name_t?
        if !credential.username.isEmpty {
            let principalText: String
            if credential.username.contains("@") {
                principalText = credential.username
            } else if !credential.domain.isEmpty {
                principalText = "\(credential.username)@\(credential.domain.uppercased())"
            } else {
                principalText = credential.username
            }
            let nameOID = principalText.contains("@") ? (try krb5PrincipalNameOID) : (try userNameOID)
            userPrincipal = try importName(principalText, oid: nameOID)
        }
        defer {
            if userPrincipal != nil {
                var minor: OM_uint32 = 0
                gss_release_name(&minor, &userPrincipal)
            }
        }

        var minor: OM_uint32 = 0
        var cred: gss_cred_id_t?

        // 1. If explicit username + password are provided, attempt password-based TGT acquisition first.
        if let userPrincipal, !credential.password.isEmpty {
            let pwData = Data(credential.password.utf8)
            let pwMajor = pwData.withUnsafeBytes { rawPtr in
                var pwBuf = gss_buffer_desc(
                    length: pwData.count,
                    value: UnsafeMutableRawPointer(mutating: rawPtr.baseAddress)
                )
                return gss_acquire_cred_with_password(
                    &minor,
                    userPrincipal,
                    &pwBuf,
                    0,
                    krb5Set,
                    GSS_C_INITIATE,
                    &cred,
                    nil,
                    nil
                )
            }
            if pwMajor == GSS_S_COMPLETE, let acquired = cred {
                return acquired
            }
        }

        // 2. Otherwise (or if password acquisition wasn't used), check existing Kerberos credential cache (`kinit` / SSO).
        let cacheMajor = gss_acquire_cred(
            &minor,
            userPrincipal,
            0,
            krb5Set,
            GSS_C_INITIATE,
            &cred,
            nil,
            nil
        )
        if cacheMajor == GSS_S_COMPLETE, let acquired = cred {
            return acquired
        }
        if userPrincipal != nil {
            let defaultMajor = gss_acquire_cred(
                &minor,
                nil,
                0,
                krb5Set,
                GSS_C_INITIATE,
                &cred,
                nil,
                nil
            )
            if defaultMajor == GSS_S_COMPLETE, let acquired = cred {
                return acquired
            }
        }

        throw SMBError.authenticationFailed(.logonFailure)
    }
    #else
    internal static let isSupported = false

    internal init(serverPrincipalHost: String, credential: SMBCredential) throws {
        throw SMBError.unsupportedFeature("Kerberos GSS.framework is not available on this platform")
    }

    internal static func hasDefaultKerberosTicket() -> Bool {
        false
    }

    internal func step(incomingToken: Data?) throws -> StepOutput {
        throw SMBError.unsupportedFeature("Kerberos GSS.framework is not available on this platform")
    }

    internal func exportSessionKey() throws -> Data {
        throw SMBError.unsupportedFeature("Kerberos GSS.framework is not available on this platform")
    }
    #endif
}
