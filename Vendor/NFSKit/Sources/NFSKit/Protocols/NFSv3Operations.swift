import Darwin
import Foundation

/// RFC 1813 NFS Version 3 (`Program 100003`, `Version 3`) wire operations.
enum NFSv3Operations {
    static let program: UInt32 = 100_003
    static let version: UInt32 = 3
    static let defaultPort: UInt16 = 2049

    static let procGetAttr: UInt32     = 1
    static let procSetAttr: UInt32     = 2
    static let procLookup: UInt32      = 3
    static let procRead: UInt32        = 6
    static let procWrite: UInt32       = 7
    static let procCreate: UInt32      = 8
    static let procMkdir: UInt32       = 9
    static let procRemove: UInt32      = 12
    static let procRmdir: UInt32       = 13
    static let procRename: UInt32      = 14
    static let procReadDir: UInt32     = 16
    static let procReadDirPlus: UInt32 = 17
    static let procFSInfo: UInt32      = 19

    static let stableFileSync: UInt32  = 2

    struct FSInfo: Sendable {
        let rtmax: Int
        let wtmax: Int
    }

    static func fsinfo(
        rpc: NFSRPCConnection,
        rootFH: Data,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> FSInfo {
        var args = XDRWriter(capacity: 80)
        args.writeOpaque(rootFH)
        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procFSInfo,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        _ = try readPostOpAttr(&r)
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "fsinfo")
        }
        let rtmax = Int(clamping: try r.readUInt32())
        _ = try r.readUInt32() // rtpref
        _ = try r.readUInt32() // rtmult
        let wtmax = Int(clamping: try r.readUInt32())
        return FSInfo(
            rtmax: rtmax > 0 ? rtmax : 65_536,
            wtmax: wtmax > 0 ? wtmax : 65_536
        )
    }

    static func getattr(
        rpc: NFSRPCConnection,
        fh: Data,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> NFSFileAttributes {
        var args = XDRWriter(capacity: 80)
        args.writeOpaque(fh)
        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procGetAttr,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "getattr")
        }
        return try readFattr3(&r)
    }

    static func lookup(
        rpc: NFSRPCConnection,
        dirFH: Data,
        name: String,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> (fh: Data, attributes: NFSFileAttributes?) {
        var args = XDRWriter(capacity: 128)
        args.writeOpaque(dirFH)
        args.writeString(name)
        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procLookup,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            _ = try? readPostOpAttr(&r)
            throw NFSError.nfs3Status(status, operation: "lookup")
        }
        let fh = try r.readOpaque(maxLength: 64)
        let objAttr = try readPostOpAttr(&r)
        _ = try readPostOpAttr(&r)
        return (fh, objAttr)
    }

    struct ListedChild: Sendable {
        let entry: NFSDirectoryEntry
        let fileHandle: Data?
    }

    static func listDirectory(
        rpc: NFSRPCConnection,
        dirFH: Data,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> [ListedChild] {
        do {
            return try await readDirPlusLoop(rpc: rpc, dirFH: dirFH, auth: auth, timeout: timeout)
        } catch let NFSError.nfs3Status(code, _) where code == 10004 {
            // NFS3ERR_NOTSUPP -> fallback to basic READDIR + concurrent GETATTR
            return try await readDirBasicLoop(rpc: rpc, dirFH: dirFH, auth: auth, timeout: timeout)
        }
    }

    private static func readDirPlusLoop(
        rpc: NFSRPCConnection,
        dirFH: Data,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> [ListedChild] {
        var cookie: UInt64 = 0
        var cookieVerf = Data(repeating: 0, count: 8)
        var results: [ListedChild] = []
        var seenNames: Set<String> = []

        while true {
            var args = XDRWriter(capacity: 112)
            args.writeOpaque(dirFH)
            args.writeUInt64(cookie)
            args.writeFixedOpaque(cookieVerf)
            args.writeUInt32(32_768)  // dircount
            args.writeUInt32(131_072) // maxcount

            let reply = try await rpc.call(
                program: program,
                version: version,
                procedure: procReadDirPlus,
                auth: auth,
                arguments: args.data,
                timeout: timeout
            )
            var r = XDRReader(data: reply)
            let status = try r.readUInt32()
            _ = try readPostOpAttr(&r)
            guard status == 0 else {
                throw NFSError.nfs3Status(status, operation: "readdirplus")
            }
            cookieVerf = try r.readFixedOpaque(count: 8)

            var batchCount = 0
            while try r.readBool() {
                _ = try r.readUInt64() // fileid3
                let name = try r.readString(maxLength: 1024)
                cookie = try r.readUInt64()
                let attrs = try readPostOpAttr(&r)
                let childFH = try readPostOpFH3(&r)
                batchCount += 1

                guard name != ".", name != "..", seenNames.insert(name).inserted else { continue }
                let resolvedAttrs: NFSFileAttributes
                if let attrs {
                    resolvedAttrs = attrs
                } else if let childFH, let fetched = try? await getattr(rpc: rpc, fh: childFH, auth: auth, timeout: timeout) {
                    resolvedAttrs = fetched
                } else if let (_, lookedUp) = try? await lookup(rpc: rpc, dirFH: dirFH, name: name, auth: auth, timeout: timeout),
                          let lookedUp {
                    resolvedAttrs = lookedUp
                } else {
                    resolvedAttrs = NFSFileAttributes(type: .unknown, mode: 0, uid: 0, gid: 0, size: 0, mtimeSeconds: 0, mtimeNanoseconds: 0)
                }

                results.append(ListedChild(
                    entry: NFSDirectoryEntry(
                        name: name,
                        type: resolvedAttrs.type,
                        mode: resolvedAttrs.mode,
                        size: resolvedAttrs.size,
                        mtimeSeconds: resolvedAttrs.mtimeSeconds,
                        mtimeNanoseconds: resolvedAttrs.mtimeNanoseconds,
                        ctimeSeconds: resolvedAttrs.ctimeSeconds,
                        ctimeNanoseconds: resolvedAttrs.ctimeNanoseconds
                    ),
                    fileHandle: childFH
                ))
            }
            let eof = try r.readBool()
            if eof || batchCount == 0 {
                break
            }
        }
        return results
    }

    private static func readDirBasicLoop(
        rpc: NFSRPCConnection,
        dirFH: Data,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> [ListedChild] {
        var cookie: UInt64 = 0
        var cookieVerf = Data(repeating: 0, count: 8)
        var names: [String] = []
        var seen: Set<String> = []

        while true {
            var args = XDRWriter(capacity: 112)
            args.writeOpaque(dirFH)
            args.writeUInt64(cookie)
            args.writeFixedOpaque(cookieVerf)
            args.writeUInt32(65_536)

            let reply = try await rpc.call(
                program: program,
                version: version,
                procedure: procReadDir,
                auth: auth,
                arguments: args.data,
                timeout: timeout
            )
            var r = XDRReader(data: reply)
            let status = try r.readUInt32()
            _ = try readPostOpAttr(&r)
            guard status == 0 else {
                throw NFSError.nfs3Status(status, operation: "readdir")
            }
            cookieVerf = try r.readFixedOpaque(count: 8)
            var batch = 0
            while try r.readBool() {
                _ = try r.readUInt64()
                let name = try r.readString(maxLength: 1024)
                cookie = try r.readUInt64()
                batch += 1
                if name != ".", name != "..", seen.insert(name).inserted {
                    names.append(name)
                }
            }
            let eof = try r.readBool()
            if eof || batch == 0 { break }
        }

        var children: [ListedChild] = []
        children.reserveCapacity(names.count)
        for name in names {
            if let (fh, attrs) = try? await lookup(rpc: rpc, dirFH: dirFH, name: name, auth: auth, timeout: timeout) {
                let maybeAttrs: NFSFileAttributes?
                if let attrs {
                    maybeAttrs = attrs
                } else {
                    maybeAttrs = try? await getattr(rpc: rpc, fh: fh, auth: auth, timeout: timeout)
                }
                guard let resolved = maybeAttrs else { continue }
                children.append(ListedChild(
                    entry: NFSDirectoryEntry(
                        name: name,
                        type: resolved.type,
                        mode: resolved.mode,
                        size: resolved.size,
                        mtimeSeconds: resolved.mtimeSeconds,
                        mtimeNanoseconds: resolved.mtimeNanoseconds,
                        ctimeSeconds: resolved.ctimeSeconds,
                        ctimeNanoseconds: resolved.ctimeNanoseconds
                    ),
                    fileHandle: fh
                ))
            }
        }
        return children
    }

    static func readChunk(
        rpc: NFSRPCConnection,
        fh: Data,
        offset: UInt64,
        count: Int,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> (data: Data, eof: Bool) {
        var args = XDRWriter(capacity: 96)
        args.writeOpaque(fh)
        args.writeUInt64(offset)
        args.writeUInt32(UInt32(clamping: count))

        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procRead,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        _ = try readPostOpAttr(&r)
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "read")
        }
        let byteCount = Int(try r.readUInt32())
        let eof = try r.readBool()
        let payload = try r.readOpaque(maxLength: max(byteCount, count) + 64)
        let trimmed = payload.count > byteCount ? Data(payload.prefix(byteCount)) : payload
        return (trimmed, eof)
    }

    static func createFile(
        rpc: NFSRPCConnection,
        dirFH: Data,
        name: String,
        mode: UInt32,
        exclusive: Bool,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> Data {
        var args = XDRWriter(capacity: 160)
        args.writeOpaque(dirFH)
        args.writeString(name)
        // createmode3: UNCHECKED = 0, GUARDED = 1 (fails with EXIST if present)
        args.writeUInt32(exclusive ? 1 : 0)
        writeSattr3(&args, mode: mode, size: exclusive ? nil : 0)

        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procCreate,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "create")
        }
        guard let fh = try readPostOpFH3(&r) else {
            return try await lookup(rpc: rpc, dirFH: dirFH, name: name, auth: auth, timeout: timeout).fh
        }
        return fh
    }

    static func makeDirectory(
        rpc: NFSRPCConnection,
        dirFH: Data,
        name: String,
        mode: UInt32,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> Data {
        var args = XDRWriter(capacity: 160)
        args.writeOpaque(dirFH)
        args.writeString(name)
        writeSattr3(&args, mode: mode, size: nil)

        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procMkdir,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "mkdir")
        }
        if let fh = try readPostOpFH3(&r) {
            return fh
        }
        return try await lookup(rpc: rpc, dirFH: dirFH, name: name, auth: auth, timeout: timeout).fh
    }

    static func writeChunk(
        rpc: NFSRPCConnection,
        fh: Data,
        offset: UInt64,
        data: Data.SubSequence,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws -> Int {
        var args = XDRWriter(capacity: 112 + data.count)
        args.writeOpaque(fh)
        args.writeUInt64(offset)
        args.writeUInt32(UInt32(data.count))
        args.writeUInt32(stableFileSync)
        args.writeOpaqueSlice(data)

        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procWrite,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        _ = try readWccData(&r)
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "write")
        }
        return Int(try r.readUInt32())
    }

    static func truncate(
        rpc: NFSRPCConnection,
        fh: Data,
        size: UInt64,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws {
        var args = XDRWriter(capacity: 128)
        args.writeOpaque(fh)
        writeSattr3(&args, mode: nil, size: size)
        args.writeBool(false) // sattrguard3: check = FALSE

        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procSetAttr,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "setattr")
        }
    }

    static func remove(
        rpc: NFSRPCConnection,
        dirFH: Data,
        name: String,
        isDirectory: Bool,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws {
        var args = XDRWriter(capacity: 128)
        args.writeOpaque(dirFH)
        args.writeString(name)
        let proc = isDirectory ? procRmdir : procRemove
        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: proc,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: isDirectory ? "rmdir" : "remove")
        }
    }

    static func rename(
        rpc: NFSRPCConnection,
        fromDirFH: Data,
        fromName: String,
        toDirFH: Data,
        toName: String,
        auth: RPCUnixAuth,
        timeout: TimeInterval
    ) async throws {
        var args = XDRWriter(capacity: 256)
        args.writeOpaque(fromDirFH)
        args.writeString(fromName)
        args.writeOpaque(toDirFH)
        args.writeString(toName)

        let reply = try await rpc.call(
            program: program,
            version: version,
            procedure: procRename,
            auth: auth,
            arguments: args.data,
            timeout: timeout
        )
        var r = XDRReader(data: reply)
        let status = try r.readUInt32()
        guard status == 0 else {
            throw NFSError.nfs3Status(status, operation: "rename")
        }
    }

    // MARK: - XDR Attribute Helpers

    private static func writeSattr3(_ w: inout XDRWriter, mode: UInt32?, size: UInt64?) {
        if let mode {
            w.writeBool(true)
            w.writeUInt32(mode)
        } else {
            w.writeBool(false)
        }
        w.writeBool(false) // set_uid3 = FALSE
        w.writeBool(false) // set_gid3 = FALSE
        if let size {
            w.writeBool(true)
            w.writeUInt64(size)
        } else {
            w.writeBool(false)
        }
        w.writeUInt32(0) // atime: DONT_CHANGE
        w.writeUInt32(0) // mtime: DONT_CHANGE
    }

    private static func readPostOpAttr(_ r: inout XDRReader) throws -> NFSFileAttributes? {
        guard try r.readBool() else { return nil }
        return try readFattr3(&r)
    }

    private static func readPostOpFH3(_ r: inout XDRReader) throws -> Data? {
        guard try r.readBool() else { return nil }
        return try r.readOpaque(maxLength: 64)
    }

    private static func readWccData(_ r: inout XDRReader) throws {
        if try r.readBool() {
            // wcc_attr: size(8) + mtime(8) + ctime(8) = 24 bytes
            try r.skip(24)
        }
        _ = try readPostOpAttr(&r)
    }

    private static func readFattr3(_ r: inout XDRReader) throws -> NFSFileAttributes {
        let rawType = try r.readUInt32()
        let mode = try r.readUInt32()
        _ = try r.readUInt32() // nlink
        let uid = try r.readUInt32()
        let gid = try r.readUInt32()
        let size = try r.readUInt64()
        _ = try r.readUInt64() // used
        _ = try r.readUInt64() // rdev (specdata3: 2 * uint32)
        _ = try r.readUInt64() // fsid
        let fileID = try r.readUInt64()
        _ = try r.readUInt64() // atime
        let mtimeSec = Int(try r.readUInt32())
        let mtimeNsec = try r.readUInt32()
        let ctimeSec = Int(try r.readUInt32())
        let ctimeNsec = try r.readUInt32()

        let type = NFSFileType(rawValue: rawType) ?? .unknown
        return NFSFileAttributes(
            type: type,
            mode: mode,
            uid: uid,
            gid: gid,
            size: size,
            fileID: fileID,
            mtimeSeconds: mtimeSec,
            mtimeNanoseconds: mtimeNsec,
            ctimeSeconds: ctimeSec,
            ctimeNanoseconds: ctimeNsec
        )
    }
}
