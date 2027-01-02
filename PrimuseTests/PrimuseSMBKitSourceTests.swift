import Foundation
import PrimuseKit
import SMBKit
import XCTest
@testable import Primuse

final class PrimuseSMBKitSourceTests: XCTestCase {
    func testConnectWithoutAShareSignsInOnceAndReadsAKnownPathWithoutListingShares() async throws {
        let fs = PrimuseMockSMBFilesystem(files: ["Albums/Track01.flac": Data("fLaC-0123456789-ID3-TAIL".utf8)])
        let source = SMBSource(
            sourceID: "primuse-smb-no-share-\(UUID().uuidString)",
            host: "127.0.0.1",
            port: 14455,
            sharePath: "",
            username: "guest",
            password: "",
            transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) }
        )

        // The in-memory server has no srvsvc pipe, so connect() throws here if it lists shares.
        try await source.connect()
        XCTAssertGreaterThan(fs.count(.sessionSetup), 0, "connect() signs in before any read")
        try await source.connect()
        XCTAssertEqual(fs.count(.negotiate), 1, "the second connect() reuses the session")
        XCTAssertEqual(fs.count(.treeConnect), 0, "connect() opens neither IPC$ nor a share")

        let bytes = try await source.fetchRange(path: "/Music/Albums/Track01.flac", offset: 5, length: 10)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "0123456789")
        XCTAssertEqual(fs.count(.negotiate), 1, "the read reuses the signed-in session")
        XCTAssertEqual(fs.count(.treeConnect), 1, "the read opens only the share in its path")

        // Browsing the root still opens IPC$ to list shares, which this server cannot answer.
        _ = try? await source.listFiles(at: "/")
        XCTAssertGreaterThan(fs.count(.treeConnect), 1)
        await source.disconnect()
    }

    func testConcurrentColdListAndReadShareOneSessionAndOneTree() async throws {
        let fs = PrimuseMockSMBFilesystem(files: ["Albums/Track01.flac": Data("fLaC-0123456789-ID3-TAIL".utf8)])
        let gate = PrimuseConnectRaceGate()
        let source = SMBSource(
            sourceID: "primuse-smb-cold-race-\(UUID().uuidString)",
            host: "127.0.0.1",
            port: 14455,
            sharePath: "",
            username: "guest",
            password: "",
            transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs, gate: gate) }
        )

        async let listing = source.listFiles(at: "/Music/Albums")
        async let range = source.fetchRange(path: "/Music/Albums/Track01.flac", offset: 5, length: 10)
        let items = try await listing
        XCTAssertEqual(items.map(\.name), ["Track01.flac"])
        let bytes = try await range

        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "0123456789")
        let connects = await gate.arrivals
        XCTAssertEqual(connects, 1, "concurrent cold requests share one transport")
        XCTAssertEqual(fs.count(.negotiate), 1, "and one sign-in")
        XCTAssertEqual(fs.count(.treeConnect), 1, "and one tree for the same share")
        await source.disconnect()
    }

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
    /// 剩下的空目录会答「没有这个文件」。é 写成一个字符还是两个，都按原样删。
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
            let normal = try await delete(stored: onServer, onServer: onServer)
            XCTAssertEqual(normal.result.audioStatus, .deleted)
            XCTAssertFalse(normal.stillThere)
            for (step, status) in [(SMBCommand.setInfo, NTStatus.objectNameNotFound), (.setInfo, .networkNameDeleted), (.setInfo, .accessDenied),
                                   (.close, .objectNameNotFound), (.close, .networkNameDeleted), (.close, .accessDenied)] {
                let dropped = try await delete(stored: onServer, onServer: onServer, at: step, says: status)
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
    }

    /// 要删的名字不在，服务器上有的是另一种拼写（é 是一个字符还是两个）：那可能是别的文件、别的文件夹，一个都不能删，
    /// 也不能当成「本来就没有」把歌移出曲库、把旁边的歌词删了。
    func testDeletingAMissingNameNeverTouchesTheOtherSpelling() async throws {
        func connect(_ names: [String], folders: [String] = [], missing status: NTStatus) async throws -> (SMBSource, PrimuseMockSMBFilesystem) {
            let fs = PrimuseMockSMBFilesystem(files: Dictionary(uniqueKeysWithValues: names.map { ($0, Data("fLaC".utf8)) }))
            fs.directories = Set([""] + folders)
            let source = SMBSource(sourceID: "primuse-smb-spelling-\(UUID().uuidString)", host: "127.0.0.1", port: 14455, sharePath: "Music",
                                   username: "guest", password: "", transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) })
            try await source.connect()
            fs.lock.withLock {
                fs.steps = []
                fs.answer = { command, name in
                    guard command == .create, !(names + folders + [""]).contains(where: { $0.utf16.elementsEqual(name.utf16) }) else { return nil }
                    return status
                }
            }
            return (source, fs)
        }
        func delete(_ path: String, from source: SMBSource) async -> SongFileDeletionResult {
            let song = Song(id: "song", title: "Song", fileFormat: .flac, filePath: "/" + path, sourceID: await source.sourceID, fileSize: 4)
            return await SourceManager.performSourceFileDeletion(for: song, connector: source, deleteSidecars: true, connectFirst: false)
        }
        func marked(_ fs: PrimuseMockSMBFilesystem) -> [String] { fs.lock.withLock { fs.steps.filter { $0.command == .setInfo }.map(\.name) } }

        for (asked, other) in [("Caf\u{E9}", "Cafe\u{301}"), ("Cafe\u{301}", "Caf\u{E9}")] {
            for status in [NTStatus.objectNameNotFound, .noSuchFile, .objectPathNotFound] {
                let (files, fileServer) = try await connect([other + ".flac", other + ".lrc"], missing: status)
                let result = await delete(asked + ".flac", from: files)
                XCTAssertEqual(result.audioStatus, .failed, "\(status)")
                XCTAssertFalse(result.shouldRemoveLibraryRecord)
                XCTAssertEqual(marked(fileServer), [])
                XCTAssertEqual(fileServer.lock.withLock { fileServer.files.count }, 2)
                await files.disconnect()

                let (folders, folderServer) = try await connect([other + "/a.flac", other + "/CD/b.flac"], folders: [other, other + "/CD"], missing: status)
                do {
                    try await folders.deleteDirectory(at: "/" + asked)
                    XCTFail("the other folder was taken for this one")
                } catch {}
                XCTAssertEqual(marked(folderServer), [])
                XCTAssertEqual(folderServer.lock.withLock { folderServer.files.count + folderServer.directories.count }, 5)
                try await folders.deleteDirectory(at: "/" + other)
                XCTAssertEqual(marked(folderServer).count, 4)
                XCTAssertEqual(folderServer.lock.withLock { folderServer.files.count + folderServer.directories.count }, 1)
                await folders.disconnect()
            }
            // 歌删掉了，旁边另一种拼写的歌词是别人的。
            let (beside, server) = try await connect([asked + ".flac", other + ".lrc"], missing: .objectNameNotFound)
            let deleted = await delete(asked + ".flac", from: beside)
            XCTAssertEqual(deleted.audioStatus, .deleted)
            XCTAssertEqual(marked(server).count, 1)
            XCTAssertEqual(server.lock.withLock { Array(server.files.keys) }, [other + ".lrc"])
            await beside.disconnect()
            // 刚看过一眼文件夹就不见了，也不能转去列另一个文件夹、把里面的删掉。
            let (vanishing, vanishingServer) = try await connect([other + "/a.flac"], folders: [other], missing: .objectNameNotFound)
            vanishingServer.lock.withLock {
                let answer = vanishingServer.answer
                var hasLooked = false
                vanishingServer.answer = { command, name in
                    guard command == .create, !hasLooked, name.utf16.elementsEqual(asked.utf16) else { return try answer(command, name) }
                    hasLooked = true
                    return nil
                }
            }
            do {
                try await vanishing.deleteDirectory(at: "/" + asked)
                XCTFail("the other folder was taken for this one")
            } catch {}
            XCTAssertEqual(marked(vanishingServer), [])
            XCTAssertEqual(vanishingServer.lock.withLock { vanishingServer.files.count }, 1)
            await vanishing.disconnect()
            // 两种拼写都没有，才是本来就没有。
            let (empty, _) = try await connect([], missing: .objectNameNotFound)
            let absent = await delete(asked + ".flac", from: empty)
            XCTAssertEqual(absent.audioStatus, .alreadyMissing)
            await empty.disconnect()
        }
    }

    /// 改名、移动、写标签前的备份都走同一个移动：要动的名字不在时不能拿另一种拼写的顶上；改名的答复丢了只看一眼
    /// 两边的名字，不再改一次。
    func testAMoveTakesOnlyTheNamedItemAndIsSentOnce() async throws {
        let composed = "Caf\u{E9}", decomposed = "Cafe\u{301}", audio = Data("fLaC".utf8)
        func connect(_ files: [String], folders: [String] = []) async throws -> (SMBSource, PrimuseMockSMBFilesystem) {
            let fs = PrimuseMockSMBFilesystem(files: Dictionary(uniqueKeysWithValues: files.map { ($0, audio) }))
            fs.directories = Set([""] + folders)
            let source = SMBSource(sourceID: "primuse-smb-move-\(UUID().uuidString)", host: "127.0.0.1", port: 14455, sharePath: "Music",
                                   username: "guest", password: "", transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) })
            try await source.connect()
            fs.lock.withLock { fs.steps = [] }
            return (source, fs)
        }
        func renames(_ fs: PrimuseMockSMBFilesystem) -> Int { fs.lock.withLock { fs.steps.filter { $0.command == .setInfo }.count } }
        func names(_ fs: PrimuseMockSMBFilesystem) -> Set<String> { fs.lock.withLock { Set(fs.files.keys) } }
        func fails(_ what: String, _ body: () async throws -> Void) async {
            do { try await body(); XCTFail(what) } catch {}
        }
        let edited = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-move-\(UUID().uuidString).flac")
        try Data("fLaC-edited".utf8).write(to: edited)
        defer { try? FileManager.default.removeItem(at: edited) }

        for (asked, other) in [(composed, decomposed), (decomposed, composed)] {
            for status in [NTStatus.objectNameNotFound, .noSuchFile, .objectPathNotFound] {
                let (source, fs) = try await connect([other + ".flac", other + "/a.flac"], folders: [other])
                fs.lock.withLock {
                    fs.answer = { command, name in
                        command == .create && [asked, asked + ".flac"].contains { $0.utf16.elementsEqual(name.utf16) } ? status : nil
                    }
                }
                let state = try await source.metadataWritebackState(for: "/" + asked + ".flac")
                await fails("rename") { try await source.moveFileWithoutReplacing(from: "/" + asked + ".flac", to: "/b.flac", expected: state) }
                await fails("move") { try await source.moveItem(at: "/" + asked + ".flac", to: "/b.flac", isDirectory: false) }
                await fails("folder") { try await source.renameDirectory(at: "/" + asked, to: "/Other") }
                XCTAssertEqual(renames(fs), 0, "\(status)")
                await fails("write-back") { try await source.replaceMetadataFile(at: "/" + asked + ".flac", with: edited, expected: state) }
                XCTAssertEqual(names(fs), [other + ".flac", other + "/a.flac"])
                XCTAssertEqual(fs.lock.withLock { fs.files[other + ".flac"] }, audio)
                await source.disconnect()
            }
        }

        // 答复丢了：第几次改名时丢、服务器那边改成了没有。
        func drop(_ fs: PrimuseMockSMBFilesystem, at number: Int, applied: Bool, _ target: @escaping (String) -> String) {
            fs.lock.withLock {
                var sent = 0
                fs.answer = { command, name in
                    guard command == .setInfo else { return nil }
                    sent += 1
                    guard sent == number else { return nil }
                    if applied { fs.files[target(name)] = fs.files.removeValue(forKey: name) }
                    throw SMBError.transportClosed
                }
            }
        }
        for applied in [true, false] {
            let (source, fs) = try await connect(["a.flac"])
            drop(fs, at: 1, applied: applied) { _ in "b.flac" }
            if applied {
                try await source.moveItem(at: "/a.flac", to: "/b.flac", isDirectory: false)
            } else {
                await fails("not moved") { try await source.moveItem(at: "/a.flac", to: "/b.flac", isDirectory: false) }
            }
            XCTAssertEqual(renames(fs), 1)
            XCTAssertEqual(names(fs), [applied ? "b.flac" : "a.flac"])
            await source.disconnect()

            // 写标签：先把原文件改成备份名，再把新文件改成原来的名字。哪一步丢了答复，最后原来的名字上都要有一首完整的歌。
            for number in [1, 2] {
                let (writer, server) = try await connect(["a.flac"])
                let state = try await writer.metadataWritebackState(for: "/a.flac")
                drop(server, at: number, applied: applied) { name in
                    number == 2 ? "a.flac" : server.files.keys.first { $0.contains("primuse-writeback") }!
                        .replacingOccurrences(of: "primuse-writeback", with: "primuse-backup")
                }
                if applied {
                    let replaced = try await writer.replaceMetadataFilePendingReadback(at: "/a.flac", with: edited, expected: state)
                    XCTAssertEqual(names(server).count, 2, "the original waits for the readback")
                    await replaced.discardOriginal()
                } else {
                    await fails("not written") { try await writer.replaceMetadataFile(at: "/a.flac", with: edited, expected: state) }
                }
                XCTAssertEqual(names(server), ["a.flac"], "step \(number) applied \(applied)")
                XCTAssertEqual(server.lock.withLock { server.files["a.flac"] }, applied ? Data("fLaC-edited".utf8) : audio)
                await writer.disconnect()
            }
        }
        // 答复丢了，盘也没挂上，文件夹是空的：两边的名字都不在，不能当成改好了。
        let (unplugged, disk) = try await connect(["a.flac"])
        disk.lock.withLock {
            var isGone = false
            disk.answer = { command, _ in
                if command == .setInfo {
                    isGone = true
                    throw SMBError.transportClosed
                }
                return isGone && command == .create ? .objectNameNotFound : nil
            }
        }
        await fails("the new name was never seen") { try await unplugged.moveItem(at: "/a.flac", to: "/b.flac", isDirectory: false) }
        XCTAssertEqual(renames(disk), 1)
        await unplugged.disconnect()
        // 目标已经有了就不覆盖。
        let (occupied, server) = try await connect(["a.flac", "b.flac"])
        let state = try await occupied.metadataWritebackState(for: "/a.flac")
        await fails("replaced") { try await occupied.moveFileWithoutReplacing(from: "/a.flac", to: "/b.flac", expected: state) }
        XCTAssertEqual(names(server), ["a.flac", "b.flac"])
        await occupied.disconnect()
    }

    /// 写标签要改两次名：原文件改成备份，新文件改成原来的名字。哪一次说不清都不删原文件，也不动别人这时放上来的文件，
    /// 同一次改名不发第二遍，并且说得出原文件在哪儿。
    func testTagWritebackKeepsTheOriginalWheneverTheOutcomeIsUnclear() async throws {
        let audio = Data("fLaC".utf8), theirs = Data("SOMEONE ELSE'S SONG".utf8), sameSize = Data("WAVE".utf8)
        let edited = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-swap-\(UUID().uuidString).flac")
        try Data("fLaC-edited".utf8).write(to: edited)
        defer { try? FileManager.default.removeItem(at: edited) }

        /// `meddle` 在第几次改名到服务器时动手；`loses`：那一次的答复也丢了。
        func write(_ number: Int, loses: Bool, meddle: @escaping (PrimuseMockSMBFilesystem, _ from: String) -> Void) async throws
            -> (error: (any Error)?, files: [String: Data], sent: [String]) {
            let fs = PrimuseMockSMBFilesystem(files: ["a.flac": audio])
            let source = SMBSource(sourceID: "primuse-smb-swap-\(UUID().uuidString)", host: "127.0.0.1", port: 14455, sharePath: "Music",
                                   username: "guest", password: "", transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) })
            let state = try await source.metadataWritebackState(for: "/a.flac")
            var sent: [String] = []
            fs.lock.withLock {
                fs.answer = { command, name in
                    guard command == .setInfo else { return nil }
                    sent.append(name)
                    guard sent.count == number else { return nil }
                    meddle(fs, name)
                    if loses { throw SMBError.transportClosed }
                    return nil
                }
            }
            var failure: (any Error)?
            do { try await source.replaceMetadataFile(at: "/a.flac", with: edited, expected: state) } catch { failure = error }
            await source.disconnect()
            return fs.lock.withLock { (failure, fs.files, sent) }
        }
        func check(_ result: (error: (any Error)?, files: [String: Data], sent: [String]), keeps other: Data, _ name: String) {
            let backups = result.files.filter { $0.key.contains(".primuse-backup-") }
            XCTAssertEqual(Array(backups.values), [audio], name)
            XCTAssertEqual(result.files["a.flac"], other, name)
            XCTAssertEqual(result.files.count, 2, name)
            let location = (result.error as? EmbeddedMetadataRecoveryError)?.location
            XCTAssertEqual(location, backups.keys.first.map { "Music/" + $0 }, name)
            XCTAssertFalse(MetadataWriteFailurePolicy.isTransient(result.error ?? CancellationError()), name)
        }
        func backUp(_ fs: PrimuseMockSMBFilesystem, _ from: String) {
            let staged = fs.files.keys.first { $0.contains("primuse-writeback") }!
            fs.files[staged.replacingOccurrences(of: "primuse-writeback", with: "primuse-backup")] = fs.files.removeValue(forKey: from)
        }
        // 备份那一次的答复丢了，原来的名字上又来了别人的文件。
        check(try await write(1, loses: true) { fs, from in
            backUp(fs, from)
            fs.files["a.flac"] = theirs
        }, keeps: theirs, "backup, answer lost")
        // 新文件要上去时名字已经被占了。
        check(try await write(2, loses: false) { fs, _ in fs.files["a.flac"] = theirs }, keeps: theirs, "name taken")
        // 新文件那一次的答复丢了：新文件不在了，原来的名字上有一个文件，但不是它。大小一样也要认得出。
        check(try await write(2, loses: true) { fs, from in
            fs.files.removeValue(forKey: from)
            fs.files["a.flac"] = theirs
        }, keeps: theirs, "someone else's file under the name")
        check(try await write(2, loses: true) { fs, from in
            fs.files.removeValue(forKey: from)
            fs.files["a.flac"] = sameSize + Data("-edited".utf8)
            fs.modified["a.flac"] = 133_600_000_000_000_000
        }, keeps: sameSize + Data("-edited".utf8), "same size, other time")

        // 普通的移动也一样：原来的不见了、新名字上有东西，不等于就是它。
        for isDirectory in [false, true] {
            let fs = PrimuseMockSMBFilesystem(files: isDirectory ? [:] : ["old": audio])
            fs.directories = isDirectory ? ["", "old"] : [""]
            let source = SMBSource(sourceID: "primuse-smb-other-\(UUID().uuidString)", host: "127.0.0.1", port: 14455, sharePath: "Music",
                                   username: "guest", password: "", transportFactory: { PrimuseInMemorySMB2Transport(filesystem: fs) })
            fs.lock.withLock {
                fs.answer = { command, _ in
                    guard command == .setInfo else { return nil }
                    (fs.files, fs.directories) = isDirectory ? ([:], ["", "new"]) : (["new": audio], [""])
                    fs.modified["new"] = 133_600_000_000_000_000
                    throw SMBError.transportClosed
                }
            }
            do {
                try await source.moveItem(at: "/old", to: "/new", isDirectory: isDirectory)
                XCTFail("another item was taken for the moved one")
            } catch {}
            await source.disconnect()
        }

        // 核对之后被别处换掉了：挪走的是别人的文件，原样还回去，按冲突报，不去写它。
        let expected = EmbeddedMetadataRemoteFileState(fileSize: 4, modifiedDate: nil, revision: "1")
        let returned = PrimuseMoveLog()
        do {
            try await EmbeddedMetadataBackupSwap(
                original: "a", staged: "new", backup: "old", location: "Music/old", expected: expected,
                move: { from, to in
                    _ = returned.append("\(from)>\(to)")
                    return EmbeddedMetadataRemoteFileState(fileSize: 4, modifiedDate: nil, revision: "2")
                },
                provesNotMoved: SMBSource.provesNotMoved
            ).run()
            XCTFail("someone else's file was taken for the original")
        } catch {
            XCTAssertEqual(error as? EmbeddedMetadataWritebackSourceError, .conflict)
        }
        XCTAssertEqual(returned.all, ["a>old", "old>a"])

        // 超时和取消都不说明改名有没有发生。
        for failure in [POSIXError(.ETIMEDOUT), CancellationError()] as [any Error] {
            for step in [1, 2] {
                let moves = PrimuseMoveLog()
                let swap = EmbeddedMetadataBackupSwap(
                    original: "a", staged: "new", backup: "old", location: "Music/old", expected: expected,
                    move: { from, to in
                        if moves.append("\(from)>\(to)") == step { throw failure }
                        return expected
                    },
                    provesNotMoved: SMBSource.provesNotMoved
                )
                do {
                    try await swap.run()
                    XCTFail("an unknown outcome was taken for done")
                } catch {
                    XCTAssertEqual(error as? EmbeddedMetadataRecoveryError, .init(location: "Music/old"))
                }
                XCTAssertEqual(moves.all, step == 1 ? ["a>old"] : ["a>old", "new>a", "old>a"])
            }
        }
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

private final class PrimuseMoveLog: @unchecked Sendable {
    private let lock = NSLock()
    private var moves: [String] = []
    var all: [String] { lock.withLock { moves } }

    /// 返回这是第几次。
    func append(_ move: String) -> Int {
        lock.withLock {
            moves.append(move)
            return moves.count
        }
    }
}

final class PrimuseMockSMBFilesystem: @unchecked Sendable {
    func makeTransport() -> any SMBTransport { PrimuseInMemorySMB2Transport(filesystem: self) }

    let lock = NSLock()
    var commands: [SMBCommand] = []

    func count(_ command: SMBCommand) -> Int {
        lock.withLock { commands.filter { $0 == command }.count }
    }

    var files: [String: Data]
    var directories: Set<String> = ["", "Albums"]
    var isShared = true, isDenied = false
    /// 打开、标记删除、关闭这几步先问它怎么答（名字按客户端发来的拼写）；nil 照常答，抛错当成连接出的错。
    var answer: (SMBCommand, String) throws -> NTStatus? = { _, _ in nil }
    var steps: [(command: SMBCommand, name: String)] = []
    /// 读文件的答复先经过它。
    var onRead: (Data) -> Data = { $0 }
    /// 没写的都是同一个修改时间。
    var modified: [String: UInt64] = [:]

    init(files: [String: Data]) {
        self.files = files
    }
}

/// Let overlapping cold reads enter the handshake before the in-memory server replies.
private actor PrimuseConnectRaceGate {
    private(set) var arrivals = 0

    func arrive() async throws {
        arrivals += 1
        for _ in 0..<10 where arrivals < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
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

    private let gate: PrimuseConnectRaceGate?

    init(filesystem: PrimuseMockSMBFilesystem, gate: PrimuseConnectRaceGate? = nil) {
        self.fs = filesystem
        self.gate = gate
    }

    func connect() async throws {
        try await gate?.arrive()
    }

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
            fs.commands.append(hdr.command)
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
                return (.success, createRespBody(handle: h, size: 0, isDir: true, modified: fs.modified[rawName]))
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
                return (.success, createRespBody(handle: h, size: fs.files[rawName]?.count ?? 0, isDir: false, modified: fs.modified[rawName]))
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
            let slice = fs.onRead(Data(data[off..<min(data.count, off + len)]))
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
                    if !replace && (fs.files[target] != nil || fs.directories.contains(target)) {
                        return (.objectNameCollision, errorBody())
                    }
                    if let moved = fs.files.removeValue(forKey: entry.path) {
                        fs.files[target] = moved
                        fs.modified[target] = fs.modified.removeValue(forKey: entry.path)
                    } else if fs.directories.contains(entry.path) {
                        let renamed: (String) -> String = {
                            $0 == entry.path || $0.hasPrefix(entry.path + "/") ? target + $0.dropFirst(entry.path.count) : $0
                        }
                        fs.directories = Set(fs.directories.map(renamed))
                        fs.files = Dictionary(uniqueKeysWithValues: fs.files.map { (renamed($0.key), $0.value) })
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

    private func createRespBody(handle: UInt64, size: Int, isDir: Bool, modified: UInt64? = nil) -> Data {
        var b = Data(count: 88)
        writeU16(&b, 0, 89)
        writeU64(&b, 16, 133_500_000_000_000_000)
        writeU64(&b, 24, modified ?? 133_500_000_000_000_000)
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
