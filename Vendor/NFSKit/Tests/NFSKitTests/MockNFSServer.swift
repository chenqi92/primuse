import Darwin
import Foundation
@testable import NFSKit

/// Deterministic in-memory ONC RPC wire mock supporting Portmap v2, MOUNT v3, NFSv3, and NFSv4.1 COMPOUND.
final class MockNFSServer: @unchecked Sendable {
    private let lock = NSLock()
    private let exports: [String]
    private let rootUID: UInt32
    private let rootGID: UInt32

    private var files: [String: Data] = [:]
    private var dirs: Set<String> = ["/"]
    private var handleToPath: [Data: String] = [:]
    private var pathToHandle: [String: Data] = [:]
    private var nextHandleID: UInt64 = 100
    private(set) var lastObservedAuthUID: UInt32 = 0
    private(set) var lastObservedAuthGID: UInt32 = 0
    private var maxReadReplyBytes: Int?
    private var maxWriteAcceptBytes: Int?
    private var zeroByteNonEOFReadAtOffset: Int?

    init(
        exports: [String],
        initialFiles: [String: Data],
        rootUID: UInt32,
        rootGID: UInt32,
        maxReadReplyBytes: Int? = nil,
        maxWriteAcceptBytes: Int? = nil,
        zeroByteNonEOFReadAtOffset: Int? = nil
    ) {
        self.exports = exports
        self.rootUID = rootUID
        self.rootGID = rootGID
        self.maxReadReplyBytes = maxReadReplyBytes
        self.maxWriteAcceptBytes = maxWriteAcceptBytes
        self.zeroByteNonEOFReadAtOffset = zeroByteNonEOFReadAtOffset
        _ = handleForPath("/")
        for (rawPath, content) in initialFiles {
            let norm = Self.norm(rawPath)
            files[norm] = content
            _ = handleForPath(norm)
            var parent = (norm as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "/" {
                dirs.insert(parent)
                _ = handleForPath(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }

    var makeTransport: NFSTransportFactory {
        { [weak self] _, port in
            MockNFSTransport(server: self, port: port)
        }
    }

    private func handleForPath(_ path: String) -> Data {
        if let existing = pathToHandle[path] { return existing }
        var w = XDRWriter(capacity: 16)
        w.writeUInt64(0xCAFE_BABE_0000_0001)
        w.writeUInt64(nextHandleID)
        nextHandleID += 1
        let fh = w.data
        pathToHandle[path] = fh
        handleToPath[fh] = path
        return fh
    }

    fileprivate func dispatchRPC(_ callBytes: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        var r = XDRReader(data: callBytes)
        let xid = try r.readUInt32()
        _ = try r.readUInt32() // mtype = CALL
        _ = try r.readUInt32() // rpcvers = 2
        let prog = try r.readUInt32()
        let vers = try r.readUInt32()
        let proc = try r.readUInt32()
        let credFlavor = try r.readUInt32()
        let credBody = try r.readOpaque(maxLength: 400)
        if credFlavor == 1, credBody.count >= 16 {
            var cr = XDRReader(data: credBody)
            _ = try? cr.readUInt32() // stamp
            _ = try? cr.readString(maxLength: 255) // machinename
            if let u = try? cr.readUInt32(), let g = try? cr.readUInt32() {
                lastObservedAuthUID = u
                lastObservedAuthGID = g
            }
        }
        _ = try r.readUInt32() // verf flavor
        _ = try r.readOpaque(maxLength: 400)

        let bodyPayload: Data
        switch (prog, vers) {
        case (100_000, 2):
            bodyPayload = try handlePortmap(proc: proc, reader: &r)
        case (100_005, 3):
            bodyPayload = try handleMountV3(proc: proc, reader: &r)
        case (100_003, 3):
            bodyPayload = try handleNFSv3(proc: proc, reader: &r)
        case (100_003, 4):
            bodyPayload = try handleNFSv4(proc: proc, reader: &r)
        default:
            bodyPayload = Data()
        }

        var resp = XDRWriter(capacity: 32 + bodyPayload.count)
        resp.writeUInt32(xid)
        resp.writeUInt32(1) // REPLY
        resp.writeUInt32(0) // MSG_ACCEPTED
        resp.writeUInt32(0) // AUTH_NONE verf
        resp.writeOpaque(Data())
        resp.writeUInt32(0) // SUCCESS
        resp.writeRawBytes(bodyPayload)
        return resp.data
    }

    private func handlePortmap(proc: UInt32, reader r: inout XDRReader) throws -> Data {
        var w = XDRWriter(capacity: 8)
        if proc == 3 {
            let targetProg = try r.readUInt32()
            w.writeUInt32(targetProg == 100_005 ? 20048 : 2049)
        } else {
            w.writeUInt32(0)
        }
        return w.data
    }

    private func handleMountV3(proc: UInt32, reader r: inout XDRReader) throws -> Data {
        var w = XDRWriter(capacity: 128)
        switch proc {
        case 5: // EXPORT
            for ex in exports {
                w.writeBool(true)
                w.writeString(ex)
                w.writeBool(false) // groups
            }
            w.writeBool(false)
        case 1: // MNT
            let path = try r.readString()
            if exports.contains(path) || path == "/" {
                w.writeUInt32(0)
                w.writeOpaque(handleForPath("/"))
                w.writeUInt32Array([1])
            } else {
                w.writeUInt32(2) // ENOENT
            }
        default:
            w.writeUInt32(0)
        }
        return w.data
    }

    private func handleNFSv3(proc: UInt32, reader r: inout XDRReader) throws -> Data {
        var w = XDRWriter(capacity: 256)
        switch proc {
        case 19: // FSINFO
            _ = try r.readOpaque(maxLength: 64)
            w.writeUInt32(0)
            w.writeBool(false)
            w.writeUInt32(32_768) // rtmax (forces multi-chunk pipelining on 90 KB reads!)
            w.writeUInt32(32_768)
            w.writeUInt32(4096)
            w.writeUInt32(32_768) // wtmax
            w.writeUInt32(32_768)
            w.writeUInt32(4096)
            w.writeUInt32(32_768)
            w.writeUInt64(1_099_511_627_776)
            w.writeUInt32(0); w.writeUInt32(1)
            w.writeUInt32(0x1B)

        case 1: // GETATTR
            let fh = try r.readOpaque(maxLength: 64)
            guard let path = handleToPath[fh], (dirs.contains(path) || files[path] != nil) else {
                w.writeUInt32(2)
                return w.data
            }
            w.writeUInt32(0)
            writeFattr3(&w, path: path)

        case 3: // LOOKUP
            let dirFH = try r.readOpaque(maxLength: 64)
            let name = try r.readString()
            guard let dirPath = handleToPath[dirFH], dirs.contains(dirPath) else {
                w.writeUInt32(20); w.writeBool(false); return w.data
            }
            let child = Self.join(dirPath, name)
            guard dirs.contains(child) || files[child] != nil else {
                w.writeUInt32(2); w.writeBool(false); return w.data
            }
            w.writeUInt32(0)
            w.writeOpaque(handleForPath(child))
            w.writeBool(true); writeFattr3(&w, path: child)
            w.writeBool(false)

        case 17: // READDIRPLUS
            let dirFH = try r.readOpaque(maxLength: 64)
            let cookie = try r.readUInt64()
            _ = try r.readFixedOpaque(count: 8)
            guard let dirPath = handleToPath[dirFH], dirs.contains(dirPath) else {
                w.writeUInt32(20); w.writeBool(false); return w.data
            }
            w.writeUInt32(0)
            w.writeBool(false)
            w.writeFixedOpaque(Data(repeating: 0, count: 8))
            if cookie == 0 {
                let children = directChildren(of: dirPath)
                for (i, childPath) in children.enumerated() {
                    let name = (childPath as NSString).lastPathComponent
                    w.writeBool(true)
                    w.writeUInt64(UInt64(i + 10))
                    w.writeString(name)
                    w.writeUInt64(UInt64(i + 1))
                    w.writeBool(true); writeFattr3(&w, path: childPath)
                    w.writeBool(true); w.writeOpaque(handleForPath(childPath))
                }
            }
            w.writeBool(false) // end entries
            w.writeBool(true)  // eof

        case 6: // READ
            let fh = try r.readOpaque(maxLength: 64)
            let off = Int(try r.readUInt64())
            let cnt = Int(try r.readUInt32())
            guard let path = handleToPath[fh], let content = files[path] else {
                w.writeUInt32(2); w.writeBool(false); return w.data
            }
            if let stallAt = zeroByteNonEOFReadAtOffset, off >= stallAt {
                w.writeUInt32(0)
                w.writeBool(false)
                w.writeUInt32(0)
                w.writeBool(false)
                w.writeOpaque(Data())
                return w.data
            }
            let effectiveCnt = maxReadReplyBytes.map { min(cnt, $0) } ?? cnt
            let slice = off < content.count ? Data(content[off..<min(content.count, off + effectiveCnt)]) : Data()
            w.writeUInt32(0)
            w.writeBool(false)
            w.writeUInt32(UInt32(slice.count))
            w.writeBool(off + slice.count >= content.count)
            w.writeOpaque(slice)

        case 8: // CREATE
            let dirFH = try r.readOpaque(maxLength: 64)
            let name = try r.readString()
            let mode = try r.readUInt32()
            guard let dirPath = handleToPath[dirFH], dirs.contains(dirPath) else {
                w.writeUInt32(20); writeEmptyWcc(&w); return w.data
            }
            let target = Self.join(dirPath, name)
            if mode == 1 && files[target] != nil {
                w.writeUInt32(17); writeEmptyWcc(&w); return w.data
            }
            files[target] = Data()
            w.writeUInt32(0)
            w.writeBool(true); w.writeOpaque(handleForPath(target))
            w.writeBool(true); writeFattr3(&w, path: target)
            writeEmptyWcc(&w)

        case 9: // MKDIR
            let dirFH = try r.readOpaque(maxLength: 64)
            let name = try r.readString()
            guard let dirPath = handleToPath[dirFH], dirs.contains(dirPath) else {
                w.writeUInt32(20); writeEmptyWcc(&w); return w.data
            }
            let target = Self.join(dirPath, name)
            dirs.insert(target)
            w.writeUInt32(0)
            w.writeBool(true); w.writeOpaque(handleForPath(target))
            w.writeBool(true); writeFattr3(&w, path: target)
            writeEmptyWcc(&w)

        case 7: // WRITE
            let fh = try r.readOpaque(maxLength: 64)
            let off = Int(try r.readUInt64())
            _ = try r.readUInt32() // count
            _ = try r.readUInt32() // stable
            let chunk = try r.readOpaque()
            guard let path = handleToPath[fh] else {
                w.writeUInt32(2); writeEmptyWcc(&w); return w.data
            }
            let accepted = maxWriteAcceptBytes.map { min($0, chunk.count) } ?? chunk.count
            var cur = files[path] ?? Data()
            if accepted > 0 {
                if cur.count < off + accepted {
                    cur.append(Data(count: (off + accepted) - cur.count))
                }
                cur.replaceSubrange(off..<(off + accepted), with: chunk.prefix(accepted))
                files[path] = cur
            }
            w.writeUInt32(0)
            writeEmptyWcc(&w)
            w.writeUInt32(UInt32(accepted))
            w.writeUInt32(2)
            w.writeFixedOpaque(Data(repeating: 0, count: 8))

        case 2: // SETATTR
            let fh = try r.readOpaque(maxLength: 64)
            if try r.readBool() { _ = try r.readUInt32() }
            if try r.readBool() { _ = try r.readUInt32() }
            if try r.readBool() { _ = try r.readUInt32() }
            if try r.readBool() {
                let sz = Int(try r.readUInt64())
                if let p = handleToPath[fh], var cur = files[p] {
                    cur.count = sz
                    files[p] = cur
                }
            }
            w.writeUInt32(0)
            writeEmptyWcc(&w)

        case 12, 13: // REMOVE / RMDIR
            let dirFH = try r.readOpaque(maxLength: 64)
            let name = try r.readString()
            guard let dirPath = handleToPath[dirFH] else {
                w.writeUInt32(2); writeEmptyWcc(&w); return w.data
            }
            let target = Self.join(dirPath, name)
            if proc == 13 { dirs.remove(target) } else { files.removeValue(forKey: target) }
            w.writeUInt32(0)
            writeEmptyWcc(&w)

        case 14: // RENAME
            let fDir = try r.readOpaque(maxLength: 64)
            let fName = try r.readString()
            let tDir = try r.readOpaque(maxLength: 64)
            let tName = try r.readString()
            if let fp = handleToPath[fDir], let tp = handleToPath[tDir] {
                let src = Self.join(fp, fName)
                let dst = Self.join(tp, tName)
                if let moved = files.removeValue(forKey: src) {
                    files[dst] = moved
                    _ = handleForPath(dst)
                }
            }
            w.writeUInt32(0)
            writeEmptyWcc(&w)
            writeEmptyWcc(&w)

        default:
            w.writeUInt32(10004)
        }
        return w.data
    }

    private func handleNFSv4(proc: UInt32, reader r: inout XDRReader) throws -> Data {
        guard proc == 1 else { return Data() }
        let tag = try r.readString()
        _ = try r.readUInt32() // minorversion
        let opCount = Int(try r.readUInt32())

        var resOps = XDRWriter(capacity: 512)
        var currentFH: Data?
        var savedFH: Data?
        var overallStatus: UInt32 = 0
        var executedOps: UInt32 = 0

        for _ in 0..<opCount {
            let op = try r.readUInt32()
            executedOps += 1
            resOps.writeUInt32(op)

            switch op {
            case 42: // EXCHANGE_ID
                _ = try r.readFixedOpaque(count: 8)
                _ = try r.readOpaque()
                _ = try r.readUInt32(); _ = try r.readUInt32(); _ = try r.readUInt32()
                resOps.writeUInt32(0)
                resOps.writeUInt64(0x1122_3344_5566_7788) // clientid
                resOps.writeUInt32(1) // seqid
                resOps.writeUInt32(0x0002_0000)
                resOps.writeUInt32(0) // SP4_NONE
                resOps.writeUInt64(1); resOps.writeOpaque(Data("mock".utf8))
                resOps.writeOpaque(Data("scope".utf8))
                resOps.writeUInt32(0)

            case 43: // CREATE_SESSION
                _ = try r.readUInt64(); _ = try r.readUInt32(); _ = try r.readUInt32()
                for _ in 0..<2 {
                    for _ in 0..<6 { _ = try r.readUInt32() }
                    _ = try r.readUInt32Array()
                }
                _ = try r.readUInt32()
                let secCount = try r.readUInt32()
                for _ in 0..<secCount { _ = try r.readUInt32() }
                resOps.writeUInt32(0)
                resOps.writeFixedOpaque(Data(repeating: 0x41, count: 16))
                resOps.writeUInt32(1)
                resOps.writeUInt32(0)
                // fore_chan_attrs (32 KiB maxresp to exercise multi-chunk v4.1 pipelining!)
                resOps.writeUInt32(0); resOps.writeUInt32(65_536); resOps.writeUInt32(49_152)
                resOps.writeUInt32(4096); resOps.writeUInt32(16); resOps.writeUInt32(4); resOps.writeUInt32(0)
                // back_chan_attrs
                resOps.writeUInt32(0); resOps.writeUInt32(4096); resOps.writeUInt32(4096)
                resOps.writeUInt32(0); resOps.writeUInt32(2); resOps.writeUInt32(1); resOps.writeUInt32(0)

            case 53: // SEQUENCE
                let sid = try r.readFixedOpaque(count: 16)
                let seq = try r.readUInt32()
                let slot = try r.readUInt32()
                let high = try r.readUInt32()
                _ = try r.readBool()
                resOps.writeUInt32(0)
                resOps.writeFixedOpaque(sid)
                resOps.writeUInt32(seq)
                resOps.writeUInt32(slot)
                resOps.writeUInt32(high)
                resOps.writeUInt32(high)
                resOps.writeUInt32(0)

            case 58: // RECLAIM_COMPLETE
                _ = try r.readBool()
                resOps.writeUInt32(0)

            case 44: // DESTROY_SESSION
                _ = try r.readFixedOpaque(count: 16)
                resOps.writeUInt32(0)

            case 57: // DESTROY_CLIENTID
                _ = try r.readUInt64()
                resOps.writeUInt32(0)

            case 24: // PUTROOTFH
                currentFH = handleForPath("/")
                resOps.writeUInt32(0)

            case 22: // PUTFH
                currentFH = try r.readOpaque(maxLength: 128)
                resOps.writeUInt32(0)

            case 32: // SAVEFH
                savedFH = currentFH
                resOps.writeUInt32(0)

            case 10: // GETFH
                resOps.writeUInt32(0)
                resOps.writeOpaque(currentFH ?? handleForPath("/"))

            case 15: // LOOKUP
                let name = try r.readString()
                guard let cfh = currentFH, let dir = handleToPath[cfh] else {
                    overallStatus = 20; resOps.writeUInt32(20); break
                }
                let child = Self.join(dir, name)
                guard dirs.contains(child) || files[child] != nil else {
                    overallStatus = 2; resOps.writeUInt32(2); break
                }
                currentFH = handleForPath(child)
                resOps.writeUInt32(0)

            case 9: // GETATTR
                let reqMask = try r.readUInt32Array()
                guard let cfh = currentFH, let p = handleToPath[cfh], (dirs.contains(p) || files[p] != nil) else {
                    overallStatus = 2; resOps.writeUInt32(2); break
                }
                resOps.writeUInt32(0)
                writeFattr4(&resOps, path: p, reqMask: reqMask)

            case 26: // READDIR
                let cookie = try r.readUInt64()
                _ = try r.readFixedOpaque(count: 8)
                _ = try r.readUInt32(); _ = try r.readUInt32()
                let reqMask = try r.readUInt32Array()
                guard let cfh = currentFH, let dir = handleToPath[cfh], dirs.contains(dir) else {
                    overallStatus = 20; resOps.writeUInt32(20); break
                }
                resOps.writeUInt32(0)
                resOps.writeFixedOpaque(Data(repeating: 0, count: 8))
                if cookie == 0 {
                    for (idx, childPath) in directChildren(of: dir).enumerated() {
                        resOps.writeBool(true)
                        resOps.writeUInt64(UInt64(idx + 1))
                        resOps.writeString((childPath as NSString).lastPathComponent)
                        writeFattr4(&resOps, path: childPath, reqMask: reqMask)
                    }
                }
                resOps.writeBool(false)
                resOps.writeBool(true)

            case 18: // OPEN
                _ = try r.readUInt32(); _ = try r.readUInt32(); _ = try r.readUInt32()
                _ = try r.readUInt64(); _ = try r.readOpaque()
                let openType = try r.readUInt32()
                var exclusive = false
                if openType == 1 {
                    let cmode = try r.readUInt32()
                    exclusive = (cmode == 1)
                    _ = try r.readUInt32Array()
                    _ = try r.readOpaque()
                }
                _ = try r.readUInt32() // CLAIM_NULL
                let fileName = try r.readString()
                guard let cfh = currentFH, let dir = handleToPath[cfh] else {
                    overallStatus = 20; resOps.writeUInt32(20); break
                }
                let target = Self.join(dir, fileName)
                if openType == 1 {
                    if exclusive && files[target] != nil {
                        overallStatus = 17; resOps.writeUInt32(17); break
                    }
                    files[target] = Data()
                } else if files[target] == nil {
                    overallStatus = 2; resOps.writeUInt32(2); break
                }
                currentFH = handleForPath(target)
                resOps.writeUInt32(0)
                resOps.writeUInt32(1)
                resOps.writeFixedOpaque(Data(repeating: 0x77, count: 12))
                resOps.writeBool(true); resOps.writeUInt64(1); resOps.writeUInt64(2) // change_info4
                resOps.writeUInt32(0) // rflags (no confirm needed in v4.1)
                resOps.writeUInt32Array([0])
                resOps.writeUInt32(0) // OPEN_DELEGATE_NONE

            case 25: // READ
                _ = try r.readUInt32(); _ = try r.readFixedOpaque(count: 12)
                let off = Int(try r.readUInt64())
                let cnt = Int(try r.readUInt32())
                guard let cfh = currentFH, let p = handleToPath[cfh], let data = files[p] else {
                    overallStatus = 2; resOps.writeUInt32(2); break
                }
                if let stallAt = zeroByteNonEOFReadAtOffset, off >= stallAt {
                    resOps.writeUInt32(0)
                    resOps.writeBool(false)
                    resOps.writeOpaque(Data())
                    break
                }
                let effectiveCnt = maxReadReplyBytes.map { min(cnt, $0) } ?? cnt
                let slice = off < data.count ? Data(data[off..<min(data.count, off + effectiveCnt)]) : Data()
                resOps.writeUInt32(0)
                resOps.writeBool(off + slice.count >= data.count)
                resOps.writeOpaque(slice)

            case 38: // WRITE
                _ = try r.readUInt32(); _ = try r.readFixedOpaque(count: 12)
                let off = Int(try r.readUInt64())
                _ = try r.readUInt32()
                let chunk = try r.readOpaque()
                guard let cfh = currentFH, let p = handleToPath[cfh] else {
                    overallStatus = 2; resOps.writeUInt32(2); break
                }
                let accepted = maxWriteAcceptBytes.map { min($0, chunk.count) } ?? chunk.count
                var cur = files[p] ?? Data()
                if accepted > 0 {
                    if cur.count < off + accepted {
                        cur.append(Data(count: (off + accepted) - cur.count))
                    }
                    cur.replaceSubrange(off..<(off + accepted), with: chunk.prefix(accepted))
                    files[p] = cur
                }
                resOps.writeUInt32(0)
                resOps.writeUInt32(UInt32(accepted))
                resOps.writeUInt32(2)
                resOps.writeFixedOpaque(Data(repeating: 0, count: 8))

            case 4: // CLOSE
                _ = try r.readUInt32()
                _ = try r.readUInt32(); _ = try r.readFixedOpaque(count: 12)
                resOps.writeUInt32(0)
                resOps.writeUInt32(2)
                resOps.writeFixedOpaque(Data(repeating: 0x77, count: 12))

            case 28: // REMOVE
                let name = try r.readString()
                if let cfh = currentFH, let dir = handleToPath[cfh] {
                    let target = Self.join(dir, name)
                    files.removeValue(forKey: target)
                    dirs.remove(target)
                }
                resOps.writeUInt32(0)
                resOps.writeBool(true); resOps.writeUInt64(1); resOps.writeUInt64(2)

            case 29: // RENAME
                let oldName = try r.readString()
                let newName = try r.readString()
                if let sfh = savedFH, let cfh = currentFH,
                   let sDir = handleToPath[sfh], let dDir = handleToPath[cfh] {
                    let src = Self.join(sDir, oldName)
                    let dst = Self.join(dDir, newName)
                    if let moved = files.removeValue(forKey: src) {
                        files[dst] = moved
                        _ = handleForPath(dst)
                    }
                }
                resOps.writeUInt32(0)
                resOps.writeBool(true); resOps.writeUInt64(1); resOps.writeUInt64(2)
                resOps.writeBool(true); resOps.writeUInt64(1); resOps.writeUInt64(2)

            default:
                overallStatus = 10004
                resOps.writeUInt32(10004)
            }
            if overallStatus != 0 { break }
        }

        var full = XDRWriter(capacity: 32 + resOps.data.count)
        full.writeUInt32(overallStatus)
        full.writeString(tag)
        full.writeUInt32(executedOps)
        full.writeRawBytes(resOps.data)
        return full.data
    }

    private func writeFattr3(_ w: inout XDRWriter, path: String) {
        let isDir = dirs.contains(path)
        let sz = isDir ? 0 : (files[path]?.count ?? 0)
        w.writeUInt32(isDir ? 2 : 1)
        w.writeUInt32(isDir ? 0o040755 : 0o100644)
        w.writeUInt32(1)
        w.writeUInt32(rootUID)
        w.writeUInt32(rootGID)
        w.writeUInt64(UInt64(sz))
        w.writeUInt64(UInt64(sz))
        w.writeUInt64(0)
        w.writeUInt64(1)
        w.writeUInt64(42)
        w.writeUInt32(1_700_000_000); w.writeUInt32(0)
        w.writeUInt32(1_700_000_123); w.writeUInt32(456_000_000)
        w.writeUInt32(1_700_000_123); w.writeUInt32(0)
    }

    private func writeFattr4(_ w: inout XDRWriter, path: String, reqMask: [UInt32]) {
        let rw0 = reqMask.count > 0 ? reqMask[0] : 0
        let rw1 = reqMask.count > 1 ? reqMask[1] : 0
        let isDir = dirs.contains(path)
        let sz = UInt64(isDir ? 0 : (files[path]?.count ?? 0))

        var outW0: UInt32 = 0
        var outW1: UInt32 = 0
        var vals = XDRWriter(capacity: 64)

        if (rw0 & (1 << 1)) != 0 { outW0 |= (1 << 1); vals.writeUInt32(isDir ? 2 : 1) }
        if (rw0 & (1 << 4)) != 0 { outW0 |= (1 << 4); vals.writeUInt64(sz) }
        if (rw0 & (1 << 19)) != 0 { outW0 |= (1 << 19); vals.writeOpaque(handleForPath(path)) }
        if (rw0 & (1 << 20)) != 0 { outW0 |= (1 << 20); vals.writeUInt64(42) }
        if (rw1 & (1 << 1)) != 0 { outW1 |= (1 << 1); vals.writeUInt32(isDir ? 0o040755 : 0o100644) }
        if (rw1 & (1 << 20)) != 0 { outW1 |= (1 << 20); vals.writeInt64(1_700_000_123); vals.writeUInt32(0) }
        if (rw1 & (1 << 21)) != 0 { outW1 |= (1 << 21); vals.writeInt64(1_700_000_123); vals.writeUInt32(456_000_000) }

        w.writeUInt32Array([outW0, outW1])
        w.writeOpaque(vals.data)
    }

    private func writeEmptyWcc(_ w: inout XDRWriter) {
        w.writeBool(false)
        w.writeBool(false)
    }

    private func directChildren(of dirPath: String) -> [String] {
        let prefix = dirPath == "/" ? "/" : dirPath + "/"
        var out: Set<String> = []
        for p in dirs.union(files.keys) where p != dirPath && p.hasPrefix(prefix) {
            let rem = String(p.dropFirst(prefix.count))
            if !rem.isEmpty && !rem.contains("/") {
                out.insert(Self.join(dirPath, rem))
            }
        }
        return out.sorted()
    }

    private static func norm(_ p: String) -> String {
        let comps = p.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return comps.isEmpty ? "/" : "/" + comps.joined(separator: "/")
    }

    private static func join(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }
}

private final class MockNFSTransport: NFSTransport, @unchecked Sendable {
    private let lock = NSLock()
    private weak var server: MockNFSServer?
    private let port: UInt16
    private var inbox: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false

    init(server: MockNFSServer?, port: UInt16) {
        self.server = server
        self.port = port
    }

    func connect() async throws {
        if server == nil { throw NFSError.transportClosed }
        _ = port
    }

    func sendRecord(_ rpcPayload: Data) async throws {
        guard let server else { throw NFSError.transportClosed }
        let reply = try server.dispatchRPC(rpcPayload)
        let waiter: CheckedContinuation<Data, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            inbox.append(reply)
            return nil
        }
        waiter?.resume(returning: reply)
    }

    func receiveRecord() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                if closed {
                    cont.resume(throwing: NFSError.transportClosed)
                } else if !inbox.isEmpty {
                    cont.resume(returning: inbox.removeFirst())
                } else {
                    waiters.append(cont)
                }
            }
        }
    }

    func close() async {
        let pending: [CheckedContinuation<Data, Error>] = lock.withLock {
            closed = true
            let w = waiters
            waiters.removeAll()
            return w
        }
        for w in pending {
            w.resume(throwing: NFSError.transportClosed)
        }
    }
}
