import Foundation

extension SSHConnection {
    func authenticate(_ auth: SFTPAuthentication) async throws {
        var svc = SSHWriter(capacity: 24)
        svc.writeByte(Self.msgServiceRequest)
        svc.writeString("ssh-userauth")
        try await sendPacket(svc.data)

        while true {
            let pkt = try await readNextControlPacket()
            if pkt.first == Self.msgServiceAccept { break }
        }

        switch auth {
        case .password(let username, let password):
            try await authenticateWithPassword(username: username, password: password)
        case .privateKey(let username, let key):
            try await authenticateWithPrivateKey(username: username, key: key)
        }
    }

    private func authenticateWithPassword(username: String, password: String) async throws {
        var req = SSHWriter(capacity: 128)
        req.writeByte(Self.msgUserAuthRequest)
        req.writeString(username)
        req.writeString("ssh-connection")
        req.writeString("password")
        req.writeBool(false)
        req.writeString(password)
        try await sendPacket(req.data)

        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            switch msg {
            case Self.msgUserAuthSuccess:
                return
            case Self.msgUserAuthBanner:
                continue
            case Self.msgUserAuthFailure:
                var r = SSHReader(data: pkt)
                _ = try r.readByte()
                let avail = try r.readNameList()
                if avail.contains("keyboard-interactive") {
                    try await authenticateKeyboardInteractive(username: username, password: password)
                    return
                }
                throw SFTPError.authenticationFailed
            default:
                throw SFTPError.authenticationFailed
            }
        }
    }

    private func authenticateKeyboardInteractive(username: String, password: String) async throws {
        var req = SSHWriter(capacity: 128)
        req.writeByte(Self.msgUserAuthRequest)
        req.writeString(username)
        req.writeString("ssh-connection")
        req.writeString("keyboard-interactive")
        req.writeString("") // language
        req.writeString("") // submethods
        try await sendPacket(req.data)

        var promptsAnswered = 0
        while true {
            let pkt = try await readNextControlPacket()
            guard let msg = pkt.first else { continue }
            switch msg {
            case Self.msgUserAuthSuccess:
                return
            case Self.msgUserAuthBanner:
                continue
            case Self.msgUserAuthPkOK: // 60 == SSH_MSG_USERAUTH_INFO_REQUEST
                var r = SSHReader(data: pkt)
                _ = try r.readByte()
                _ = try r.readString() // name
                _ = try r.readString() // instruction
                _ = try r.readString() // language
                let numPrompts = Int(try r.readUInt32())
                guard numPrompts <= 16, promptsAnswered <= 4 else {
                    throw SFTPError.authenticationFailed
                }
                var resp = SSHWriter(capacity: 64)
                resp.writeByte(Self.msgUserAuthInfoResponse)
                resp.writeUInt32(UInt32(numPrompts))
                for _ in 0..<numPrompts {
                    _ = try r.readString() // prompt text
                    _ = try r.readBool()   // echo
                    resp.writeString(password)
                    promptsAnswered += 1
                }
                try await sendPacket(resp.data)
            default:
                throw SFTPError.authenticationFailed
            }
        }
    }

    private func authenticateWithPrivateKey(username: String, key: SSHPrivateKey) async throws {
        guard let sid = sessionID else { throw SFTPError.authenticationFailed }

        var candidates: [String] = []
        if key.kind == .rsa {
            let pref = key.preferredAlgorithm(serverSigAlgs: serverSigAlgs)
            candidates.append(pref)
            for fallback in ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] where !candidates.contains(fallback) {
                candidates.append(fallback)
            }
        } else {
            candidates.append(key.preferredAlgorithm(serverSigAlgs: serverSigAlgs))
        }

        let pubBlob = key.publicKeyWireBlob
        for alg in candidates {
            var signable = SSHWriter(capacity: sid.count + pubBlob.count + 128)
            signable.writeDataString(sid)
            signable.writeByte(Self.msgUserAuthRequest)
            signable.writeString(username)
            signable.writeString("ssh-connection")
            signable.writeString("publickey")
            signable.writeBool(true)
            signable.writeString(alg)
            signable.writeDataString(pubBlob)

            let sigBlob = try key.sign(payload: signable.data, algorithm: alg)

            var req = SSHWriter(capacity: pubBlob.count + sigBlob.count + 128)
            req.writeByte(Self.msgUserAuthRequest)
            req.writeString(username)
            req.writeString("ssh-connection")
            req.writeString("publickey")
            req.writeBool(true)
            req.writeString(alg)
            req.writeDataString(pubBlob)
            req.writeDataString(sigBlob)
            try await sendPacket(req.data)

            while true {
                let pkt = try await readNextControlPacket()
                guard let msg = pkt.first else { continue }
                if msg == Self.msgUserAuthSuccess {
                    return
                }
                if msg == Self.msgUserAuthBanner {
                    continue
                }
                if msg == Self.msgUserAuthFailure {
                    break
                }
                throw SFTPError.authenticationFailed
            }
        }
        throw SFTPError.authenticationFailed
    }
}
