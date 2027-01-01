import Foundation
import PrimuseKit
import SMBKit
import XCTest
@testable import Primuse

final class PrimuseSMBKitSourceTests: XCTestCase {
    func testSMBURLOmitsDefaultPort445AndPreservesCustomPort() throws {
        let std = try SMBSource.buildSMBUrl(host: "192.168.1.10", port: 445)
        XCTAssertEqual(std.absoluteString, "smb://192.168.1.10")

        let custom = try SMBSource.buildSMBUrl(host: "192.168.1.10", port: 14455)
        XCTAssertEqual(custom.absoluteString, "smb://192.168.1.10:14455")

        let v6 = try SMBSource.buildSMBUrl(host: "2001:db8::1", port: 445)
        XCTAssertEqual(v6.absoluteString, "smb://[2001:db8::1]")
    }

    func testSMBSourceListRangeReadMetadataLaneWritebackAndMutationsOverInMemorySMB2Wire() async throws {
        let fs = PrimuseMockSMBFilesystem(files: [
            "Albums/Track01.flac": Data("fLaC-0123456789-ID3-TAIL".utf8),
            "Albums/.DS_Store": Data("skip".utf8),
            "Albums/Thumbs.db": Data("skip".utf8),
        ])
        let source = SMBSource(
            sourceID: "primuse-smb-test-\(UUID().uuidString)",
            host: "127.0.0.1",
            port: 14455,
            sharePath: "Music",
            username: "guest",
            password: "",
            transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) }
        )

        try await source.connect()

        // 1. Directory listing hides system metadata entries
        let listed = try await source.listFiles(at: "/Albums")
        XCTAssertEqual(listed.map(\.name), ["Track01.flac"])

        // 2. Concurrent foreground, background, and dedicated metadata-lane range reads
        async let fgHead = source.fetchRange(path: "/Albums/Track01.flac", offset: 0, length: 4, priority: .userInitiated)
        async let bgTail = source.fetchRange(path: "/Albums/Track01.flac", offset: -8, length: 8, priority: .background)
        async let metaMid = source.fetchMetadataRange(path: "/Albums/Track01.flac", offset: 5, length: 10, intent: .bulkBounded)
        let (head, tail, mid) = try await (fgHead, bgTail, metaMid)
        XCTAssertEqual(String(decoding: head, as: UTF8.self), "fLaC")
        XCTAssertEqual(String(decoding: tail, as: UTF8.self), "ID3-TAIL")
        XCTAssertEqual(String(decoding: mid, as: UTF8.self), "0123456789")

        // 3. Sidecar write + overwrite without EEXIST collision
        let lrc1 = Data("[00:01.00]First line".utf8)
        let lrc2 = Data("[00:01.00]Updated line".utf8)
        try await source.writeFile(data: lrc1, to: "/Albums/Track01.lrc")
        try await source.writeFile(data: lrc2, to: "/Albums/Track01.lrc")
        let readLrc = try await source.fetchRange(path: "/Albums/Track01.lrc", offset: 0, length: Int64(lrc2.count))
        XCTAssertEqual(readLrc, lrc2)

        // 4. EmbeddedMetadataWritebackAdapter staging -> conflict guard -> atomic swap
        let state = try await source.metadataWritebackState(for: "/Albums/Track01.flac")
        XCTAssertEqual(state.fileSize, 24)
        let localStaging = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-wb-\(UUID().uuidString).flac")
        let replacedBytes = Data("fLaC-REPLACED-AUDIO-20261217".utf8)
        try replacedBytes.write(to: localStaging)
        defer { try? FileManager.default.removeItem(at: localStaging) }

        try await source.replaceMetadataFile(at: "/Albums/Track01.flac", with: localStaging, expected: state)
        let updatedState = try await source.metadataWritebackState(for: "/Albums/Track01.flac")
        XCTAssertEqual(updatedState.fileSize, Int64(replacedBytes.count))

        // 5. Same-folder guarded rename + deleteFile
        try await source.moveFileWithoutReplacing(
            from: "/Albums/Track01.flac",
            to: "/Albums/01 - Track01.flac",
            expected: updatedState
        )
        try await source.deleteFile(at: "/Albums/Track01.lrc")

        await source.disconnect()
    }

    func testADeletedSongCountsAsGoneOnlyWhenItsOwnFileIsMissing() async throws {
        func delete(at path: String = "/Caf\u{E9}/a.flac", share: String = "Music",
                    after change: (PrimuseMockSMBFilesystem) -> Void) async throws -> SongFileDeletionResult {
            let fs = PrimuseMockSMBFilesystem(files: ["Caf\u{E9}/a.flac": Data("fLaC".utf8)])
            fs.directories = ["", "Caf\u{E9}"]
            let sourceID = "primuse-smb-delete-\(UUID().uuidString)"
            let source = SMBSource(sourceID: sourceID, host: "127.0.0.1", port: 14455, sharePath: share,
                                   username: "guest", password: "", transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) })
            if !share.isEmpty { try await source.connect() }
            fs.lock.withLock { change(fs) }
            let song = Song(id: "song", title: "Song", fileFormat: .flac, filePath: path, sourceID: sourceID, fileSize: 4)
            let result = await SourceManager.performSourceFileDeletion(for: song, connector: source, deleteSidecars: false, connectFirst: false)
            await source.disconnect()
            return result
        }
        let deleted = try await delete { _ in }
        XCTAssertEqual(deleted.audioStatus, .deleted)
        let absent = try await delete { $0.files = [:] }
        XCTAssertEqual(absent.audioStatus, .alreadyMissing)
        XCTAssertTrue(absent.shouldRemoveLibraryRecord)

        let shareWentAway = try await delete { $0.isShared = false }
        let noSuchShare = try await delete(at: "/Music/Caf\u{E9}/a.flac", share: "") { $0.isShared = false }
        let noFolder = try await delete { ($0.directories, $0.files) = ([""], [:]) }
        let denied = try await delete { $0.isDenied = true }
        for (name, result, reason) in [("share went away", shareWentAway, SourceFileDeletionFailureReason.unavailable), ("no such share", noSuchShare, .unavailable),
                                       ("no folder", noFolder, .unavailable), ("denied", denied, .permissionDenied)] {
            XCTAssertEqual(result.audioStatus, .failed, name)
            XCTAssertFalse(result.shouldRemoveLibraryRecord, name)
            XCTAssertEqual(result.failedPaths.first?.reason, reason, name)
        }
    }

    /// 文件已经打开，标记删除或关闭时共享掉了：文件多半还在，歌要留着，也不重新连上再删一遍——那时盘没挂上，
    /// 剩下的空目录会答「没有这个文件」。服务器上存的可能是另一种拼写（é 是一个字符还是两个），两种都要对。
    func testASongIsKeptWhenTheShareDropsOutAfterItsFileWasOpened() async throws {
        func same(_ a: String, _ b: String) -> Bool { a.utf16.elementsEqual(b.utf16) }
        func delete(stored: String, onServer: String, at step: SMBCommand? = nil, says status: NTStatus = .success,
                    hasBothSpellings: Bool = false) async throws -> (result: SongFileDeletionResult, marked: [String], stillThere: Bool) {
            let fs = PrimuseMockSMBFilesystem(files: [onServer: Data("fLaC".utf8)])
            let sourceID = "primuse-smb-drop-\(UUID().uuidString)", folder = (onServer as NSString).deletingLastPathComponent
            let source = SMBSource(sourceID: sourceID, host: "127.0.0.1", port: 14455, sharePath: "Music", username: "guest", password: "",
                                   transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) })
            try await source.connect()
            fs.lock.withLock {
                var droppedOut = false
                fs.steps = []
                fs.answer = { command, name in
                    if command == step, !droppedOut {
                        droppedOut = true
                        return status
                    }
                    guard command == .create else { return nil }
                    if !droppedOut, same(name, onServer) || hasBothSpellings && (folder.isEmpty || !same((name as NSString).deletingLastPathComponent, folder)) { return nil }
                    return same((name as NSString).deletingLastPathComponent, folder) ? .objectNameNotFound : .objectPathNotFound
                }
            }
            let song = Song(id: "song", title: "Song", fileFormat: .flac, filePath: "/" + stored, sourceID: sourceID, fileSize: 4)
            let result = await SourceManager.performSourceFileDeletion(for: song, connector: source, deleteSidecars: false, connectFirst: false)
            await source.disconnect()
            return fs.lock.withLock { (result, fs.steps.filter { $0.command == .setInfo }.map(\.name), !fs.files.isEmpty) }
        }
        let composed = "Caf\u{E9}.flac", decomposed = "Cafe\u{301}.flac"
        for onServer in [composed, decomposed, "R\u{E9}/" + decomposed] {
            let stored = onServer.hasPrefix("R") ? "R\u{E9}/" + composed : composed
            let normal = try await delete(stored: stored, onServer: onServer)
            XCTAssertEqual(normal.result.audioStatus, .deleted)
            XCTAssertFalse(normal.stillThere)
            for (step, status) in [(SMBCommand.setInfo, NTStatus.objectNameNotFound), (.setInfo, .networkNameDeleted), (.setInfo, .accessDenied),
                                   (.close, .objectNameNotFound), (.close, .networkNameDeleted), (.close, .accessDenied)] {
                let dropped = try await delete(stored: stored, onServer: onServer, at: step, says: status)
                XCTAssertEqual(dropped.result.audioStatus, .failed, "\(step) \(status) \(onServer.unicodeScalars.count)")
                XCTAssertFalse(dropped.result.shouldRemoveLibraryRecord)
                XCTAssertTrue(dropped.stillThere)
                XCTAssertEqual(dropped.marked.count, 1, "the deletion is not sent again")
            }
        }
        // 两种拼写各有一个文件：一个出了岔子，不能去删另一个。
        let twin = try await delete(stored: composed, onServer: composed, at: .setInfo, says: .objectNameNotFound, hasBothSpellings: true)
        XCTAssertEqual(twin.result.audioStatus, .failed)
        XCTAssertTrue(twin.marked.allSatisfy { same($0, composed) })
        let folder = "R\u{E9}/"
        let otherFolder = try await delete(stored: folder + composed, onServer: folder + decomposed, hasBothSpellings: true)
        XCTAssertEqual(otherFolder.result.audioStatus, .deleted)
        XCTAssertEqual(otherFolder.marked.count, 1)
        XCTAssertTrue(otherFolder.marked.allSatisfy { same($0, folder + decomposed) })
    }

    func testLiveNASMusicRangeAndSidecarLifecycleWhenEnvironmentConfigured() async throws {
        guard let host = ProcessInfo.processInfo.environment["PRIMUSE_LIVE_SMB_HOST"],
              let user = ProcessInfo.processInfo.environment["PRIMUSE_LIVE_SMB_USER"],
              let pass = ProcessInfo.processInfo.environment["PRIMUSE_LIVE_SMB_PASS"],
              !pass.isEmpty else {
            return
        }
        let source = SMBSource(
            sourceID: "primuse-live-qa-\(UUID().uuidString)",
            host: host,
            port: 14455,
            sharePath: "rwshare",
            username: user,
            password: pass
        )
        try await source.connect()

        let audioItems = try await source.listFiles(at: "/audio")
        XCTAssertFalse(audioItems.isEmpty)

        if let flac = audioItems.first(where: { $0.name.hasSuffix(".flac") }) {
            let magic = try await source.fetchRange(path: flac.path, offset: 0, length: 4, priority: .userInitiated)
            XCTAssertEqual(String(decoding: magic, as: UTF8.self), "fLaC")
            let metaTail = try await source.fetchMetadataRange(path: flac.path, offset: -16, length: 16, intent: .explicitSingleFileCompleteFallback)
            XCTAssertEqual(metaTail.count, 16)
        }

        let sidecarPath = "/scratch/primuse-qa-\(UUID().uuidString.prefix(8)).lrc"
        let lrcBytes = Data("[00:00.00]Primuse SMBKit Live QA".utf8)
        try await source.writeFile(data: lrcBytes, to: sidecarPath)
        let readBack = try await source.fetchRange(path: sidecarPath, offset: 0, length: Int64(lrcBytes.count))
        XCTAssertEqual(readBack, lrcBytes)
        try await source.deleteFile(at: sidecarPath)
        await source.disconnect()
    }
}

// MARK: - Minimal Deterministic In-Memory SMB 2.1 Wire Transport

private final class PrimuseMockSMBFilesystem: @unchecked Sendable {
    let lock = NSLock()
    var files: [String: Data]
    var directories: Set<String> = ["", "Albums"]
    var isShared = true, isDenied = false
    /// 打开、标记删除、关闭这几步先问它怎么答（名字按客户端发来的拼写）；nil 照常答，抛错当成连接出的错。
    var answer: (SMBCommand, String) throws -> NTStatus? = { _, _ in nil }
    var steps: [(command: SMBCommand, name: String)] = []

    init(files: [String: Data]) {
        self.files = files
    }
}

private final class PrimuseInMemorySMB2Transport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let fs: PrimuseMockSMBFilesystem
    private var handles: [UInt64: (path: String, isDir: Bool, dirQueried: Bool)] = [:]
    /// 标记了删除的句柄；和真的服务器一样，关闭时才删。
    private var doomed: Set<UInt64> = []
    private var nextHandle: UInt64 = 1
    private var inbox: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false

    init(filesystem: PrimuseMockSMBFilesystem) {
        self.fs = filesystem
    }

    func connect() async throws {}

    func close() async {
        let pending: [CheckedContinuation<Data, Error>] = lock.withLock {
            closed = true
            let w = waiters
            waiters.removeAll()
            return w
        }
        for w in pending {
            w.resume(throwing: SMBError.transportClosed)
        }
    }

    func receiveFrame() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                if closed {
                    cont.resume(throwing: SMBError.transportClosed)
                } else if !inbox.isEmpty {
                    cont.resume(returning: inbox.removeFirst())
                } else {
                    waiters.append(cont)
                }
            }
        }
    }

    func sendFrame(_ payload: Data) async throws {
        let reply = try lock.withLock {
            try fs.lock.withLock {
                try processCompoundFrame(payload)
            }
        }
        guard !reply.isEmpty else { return }
        let waiter: CheckedContinuation<Data, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            inbox.append(reply)
            return nil
        }
        waiter?.resume(returning: reply)
    }

    private func processCompoundFrame(_ frame: Data) throws -> Data {
        let requests = try SMB2Header.splitCompoundChain(frame)
        var out = Data()
        var lastCreatedHandle: UInt64 = 0

        for (idx, item) in requests.enumerated() {
            let hdr = item.header
            let body = Data(item.rawPDU.dropFirst(64))
            if hdr.command == .cancel { continue }

            let (status, respBody) = try handleCommand(
                command: hdr.command,
                flags: hdr.flags,
                body: body,
                lastCreatedHandle: &lastCreatedHandle
            )
            var pdu = Data()
            let respHdr = SMB2Header(
                creditCharge: hdr.creditCharge,
                status: status,
                command: hdr.command,
                creditRequestResponse: max(16, hdr.creditRequestResponse),
                flags: SMBHeaderFlags.serverToRedirector.union(hdr.flags.intersection(.relatedOperations)),
                nextCommand: 0,
                messageID: hdr.messageID,
                treeID: hdr.command == .treeConnect ? 1 : hdr.treeID,
                sessionID: hdr.command == .negotiate ? 0 : 0x1001
            )
            pdu.append(respHdr.encoded())
            pdu.append(respBody)
            if idx + 1 < requests.count {
                let pad = (8 - (pdu.count % 8)) % 8
                if pad > 0 { pdu.append(Data(count: pad)) }
                var nextOff = UInt32(pdu.count).littleEndian
                withUnsafeBytes(of: &nextOff) { pdu.replaceSubrange(20..<24, with: $0) }
            }
            out.append(pdu)
        }
        return out
    }

    private func handleCommand(
        command: SMBCommand,
        flags: SMBHeaderFlags,
        body: Data,
        lastCreatedHandle: inout UInt64
    ) throws -> (NTStatus, Data) {
        let related = flags.contains(.relatedOperations)
        let name: String? = switch command {
        case .treeConnect: ""
        case .create: requestedName(body)
        case .setInfo: handles[resolveHandle(body, 16, related: related, last: lastCreatedHandle)]?.path
        case .close: handles[resolveHandle(body, 8, related: related, last: lastCreatedHandle)]?.path
        default: nil
        }
        if let name {
            fs.steps.append((command, name))
            if let status = try fs.answer(command, name) { return (status, errorBody()) }
        }
        if !fs.isShared, command == .treeConnect { return (.badNetworkName, errorBody()) }
        if !fs.isShared, command == .create { return (.networkNameDeleted, errorBody()) }
        switch command {
        case .negotiate:
            var b = Data(count: 64)
            writeU16(&b, 0, 65)
            writeU16(&b, 2, 0x0001)
            writeU16(&b, 4, 0x0210)
            writeU32(&b, 24, 0x04)
            writeU32(&b, 28, 1_048_576)
            writeU32(&b, 32, 1_048_576)
            writeU32(&b, 36, 1_048_576)
            return (.success, b)

        case .sessionSetup:
            var b = Data(count: 8)
            writeU16(&b, 0, 9)
            writeU16(&b, 2, 0x0001)
            writeU16(&b, 4, 72)
            writeU16(&b, 6, 0)
            return (.success, b)

        case .treeConnect:
            var b = Data(count: 16)
            writeU16(&b, 0, 16)
            b[2] = 0x01
            writeU32(&b, 12, 0x001F_01FF)
            return (.success, b)

        case .treeDisconnect, .logoff, .echo, .flush:
            var b = Data(count: 4)
            writeU16(&b, 0, 4)
            return (.success, b)

        case .create:
            let disp = readU32(body, 36)
            let opts = readU32(body, 40)
            let rawName = requestedName(body)
            let wantDir = (opts & 0x01) != 0
            if wantDir || (opts == 0 && fs.directories.contains(rawName)) {
                if disp == 2 {
                    if fs.directories.contains(rawName) { return (.objectNameCollision, errorBody()) }
                    fs.directories.insert(rawName)
                } else if disp == 3 {
                    fs.directories.insert(rawName)
                } else if !fs.directories.contains(rawName) {
                    return (.objectNameNotFound, errorBody())
                }
                let h = nextHandle; nextHandle += 1
                handles[h] = (rawName, true, false)
                lastCreatedHandle = h
                return (.success, createRespBody(handle: h, size: 0, isDir: true))
            } else {
                if disp == 2 && fs.files[rawName] != nil {
                    return (.objectNameCollision, errorBody())
                }
                if disp == 5 || disp == 2 || disp == 3 {
                    if disp == 5 || fs.files[rawName] == nil {
                        fs.files[rawName] = Data()
                    }
                } else if fs.files[rawName] == nil || fs.isDenied {
                    // 服务器按字节比文件夹名,重音的两种拼写是两个名字。
                    let parent = (rawName as NSString).deletingLastPathComponent
                    guard fs.directories.contains(where: { $0.utf16.elementsEqual(parent.utf16) }) else { return (.objectPathNotFound, errorBody()) }
                    return (fs.isDenied ? .accessDenied : .objectNameNotFound, errorBody())
                }
                let h = nextHandle; nextHandle += 1
                handles[h] = (rawName, false, false)
                lastCreatedHandle = h
                return (.success, createRespBody(handle: h, size: fs.files[rawName]?.count ?? 0, isDir: false))
            }

        case .queryDirectory:
            let h = resolveHandle(body, 8, related: flags.contains(.relatedOperations), last: lastCreatedHandle)
            guard var entry = handles[h], entry.isDir else { return (.fileClosed, errorBody()) }
            if entry.dirQueried { return (.noMoreFiles, errorBody()) }
            entry.dirQueried = true
            handles[h] = entry
            let prefix = entry.path.isEmpty ? "" : (entry.path + "/")
            var rows: [(String, Int, Bool)] = []
            for d in fs.directories where d != entry.path && d.hasPrefix(prefix) {
                let rem = String(d.dropFirst(prefix.count))
                if !rem.isEmpty && !rem.contains("/") {
                    rows.append((rem, 0, true))
                }
            }
            for (k, v) in fs.files where k.hasPrefix(prefix) {
                let rem = String(k.dropFirst(prefix.count))
                if !rem.isEmpty && !rem.contains("/") {
                    rows.append((rem, v.count, false))
                }
            }
            guard !rows.isEmpty else { return (.noMoreFiles, errorBody()) }
            var dirBuf = Data()
            for (i, row) in rows.enumerated() {
                let utf16 = row.0.data(using: .utf16LittleEndian) ?? Data()
                var rec = Data(count: 104 + utf16.count)
                writeU64(&rec, 16, 133_500_000_000_000_000)
                writeU64(&rec, 40, UInt64(row.1))
                writeU64(&rec, 48, UInt64(row.1))
                writeU32(&rec, 56, row.2 ? 0x10 : 0x80)
                writeU32(&rec, 60, UInt32(utf16.count))
                rec.replaceSubrange(104..<(104 + utf16.count), with: utf16)
                if i + 1 < rows.count {
                    let pad = (8 - (rec.count % 8)) % 8
                    if pad > 0 { rec.append(Data(count: pad)) }
                    writeU32(&rec, 0, UInt32(rec.count))
                }
                dirBuf.append(rec)
            }
            var resp = Data(count: 8 + dirBuf.count)
            writeU16(&resp, 0, 9)
            writeU16(&resp, 2, 64 + 8)
            writeU32(&resp, 4, UInt32(dirBuf.count))
            resp.replaceSubrange(8..<(8 + dirBuf.count), with: dirBuf)
            return (.success, resp)

        case .read:
            let len = Int(readU32(body, 4))
            let off = Int(readU64(body, 8))
            let h = resolveHandle(body, 16, related: flags.contains(.relatedOperations), last: lastCreatedHandle)
            guard let entry = handles[h], let data = fs.files[entry.path] else { return (.fileClosed, errorBody()) }
            if off >= data.count { return (.endOfFile, errorBody()) }
            let slice = Data(data[off..<min(data.count, off + len)])
            var resp = Data(count: 16 + slice.count)
            writeU16(&resp, 0, 17)
            resp[2] = 64 + 16
            writeU32(&resp, 4, UInt32(slice.count))
            resp.replaceSubrange(16..<(16 + slice.count), with: slice)
            return (.success, resp)

        case .write:
            let dataOff = Int(readU16(body, 2)) - 64
            let len = Int(readU32(body, 4))
            let fileOff = Int(readU64(body, 8))
            let h = resolveHandle(body, 16, related: flags.contains(.relatedOperations), last: lastCreatedHandle)
            guard let entry = handles[h], dataOff >= 0, dataOff + len <= body.count else {
                return (.invalidParameter, errorBody())
            }
            var current = fs.files[entry.path] ?? Data()
            if current.count < fileOff + len {
                current.append(Data(count: (fileOff + len) - current.count))
            }
            current.replaceSubrange(fileOff..<(fileOff + len), with: body[dataOff..<(dataOff + len)])
            fs.files[entry.path] = current
            var resp = Data(count: 16)
            writeU16(&resp, 0, 17)
            writeU32(&resp, 4, UInt32(len))
            return (.success, resp)

        case .setInfo:
            let infoClass = body[3]
            let bufLen = Int(readU32(body, 4))
            let bufOff = Int(readU16(body, 8)) - 64
            let h = resolveHandle(body, 16, related: flags.contains(.relatedOperations), last: lastCreatedHandle)
            guard let entry = handles[h] else { return (.fileClosed, errorBody()) }
            if infoClass == 0x0D {
                doomed.insert(h)
            } else if infoClass == 0x0A, bufOff >= 0, bufOff + bufLen <= body.count {
                let info = Data(body[bufOff..<(bufOff + bufLen)])
                let replace = info[0] != 0
                let nameLen = Int(readU32(info, 16))
                if 20 + nameLen <= info.count,
                   let target = String(data: info[20..<(20 + nameLen)], encoding: .utf16LittleEndian)?
                    .replacingOccurrences(of: "\\", with: "/") {
                    if !replace && fs.files[target] != nil {
                        return (.objectNameCollision, errorBody())
                    }
                    if let moved = fs.files.removeValue(forKey: entry.path) {
                        fs.files[target] = moved
                    }
                }
            }
            var resp = Data(count: 2)
            writeU16(&resp, 0, 2)
            return (.success, resp)

        case .close:
            let h = resolveHandle(body, 8, related: flags.contains(.relatedOperations), last: lastCreatedHandle)
            if let entry = handles.removeValue(forKey: h), doomed.remove(h) != nil {
                if entry.isDir { fs.directories.remove(entry.path) } else { fs.files.removeValue(forKey: entry.path) }
            }
            var resp = Data(count: 60)
            writeU16(&resp, 0, 60)
            return (.success, resp)

        default:
            return (.notSupported, errorBody())
        }
    }

    private func requestedName(_ body: Data) -> String {
        let start = Int(readU16(body, 44)) - 64, length = Int(readU16(body, 46))
        guard length > 0, start >= 0, start + length <= body.count else { return "" }
        return (String(data: body[start..<(start + length)], encoding: .utf16LittleEndian) ?? "").replacingOccurrences(of: "\\", with: "/")
    }

    private func resolveHandle(_ body: Data, _ offset: Int, related: Bool, last: UInt64) -> UInt64 {
        let raw = readU64(body, offset)
        return (related && raw == 0xFFFF_FFFF_FFFF_FFFF) ? last : raw
    }

    private func errorBody() -> Data {
        var b = Data(count: 9)
        writeU16(&b, 0, 9)
        return b
    }

    private func createRespBody(handle: UInt64, size: Int, isDir: Bool) -> Data {
        var b = Data(count: 88)
        writeU16(&b, 0, 89)
        writeU64(&b, 16, 133_500_000_000_000_000)
        writeU64(&b, 40, UInt64(size))
        writeU64(&b, 48, UInt64(size))
        writeU32(&b, 56, isDir ? 0x10 : 0x80)
        writeU64(&b, 64, handle)
        writeU64(&b, 72, handle)
        return b
    }

    private func readU16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[d.startIndex + o]) | (UInt16(d[d.startIndex + o + 1]) << 8)
    }
    private func readU32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(readU16(d, o)) | (UInt32(readU16(d, o + 2)) << 16)
    }
    private func readU64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(readU32(d, o)) | (UInt64(readU32(d, o + 4)) << 32)
    }
    private func writeU16(_ d: inout Data, _ o: Int, _ v: UInt16) {
        d[o] = UInt8(v & 0xFF); d[o + 1] = UInt8(v >> 8)
    }
    private func writeU32(_ d: inout Data, _ o: Int, _ v: UInt32) {
        writeU16(&d, o, UInt16(v & 0xFFFF)); writeU16(&d, o + 2, UInt16(v >> 16))
    }
    private func writeU64(_ d: inout Data, _ o: Int, _ v: UInt64) {
        writeU32(&d, o, UInt32(v & 0xFFFF_FFFF)); writeU32(&d, o + 4, UInt32(v >> 32))
    }
}
