#if os(iOS) || os(macOS)
import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum WiFiTransferText {
    static func string(_ key: String) -> String {
        NSLocalizedString(key, tableName: "WiFiTransfer", bundle: .main,
                          value: WatchOfflineLocalization.string(key, language: Bundle.main.preferredLocalizations.first ?? "en")
                            ?? WiFiTransferPage.english[key] ?? key, comment: "")
    }

    /// "1.2 MB/s" in the user's locale.
    static func rate(_ bytesPerSecond: Double) -> String {
        String(format: string("speedFormat"),
               ByteCountFormatter.string(fromByteCount: Int64(max(0, bytesPerSecond)), countStyle: .file))
    }

    /// "132 KB / 393.6 MB · 1.2 MB/s"; the rate is left out until it has settled.
    static func bytesLine(sent: Int64, total: Int64, rate: Double?) -> String {
        var text = ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)
            + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        if let rate { text += " · " + self.rate(rate) }
        return text
    }

    @MainActor static var identity: WiFiTransferIdentity {
        #if os(iOS)
        let platform = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        let name = UIDevice.current.name
        #else
        let platform = "Mac"
        let name = Host.current().localizedName ?? "Mac"
        #endif
        return .init(id: WiFiTransferIdentity.localID, name: name, platform: platform)
    }

    static var page: String {
        let strings = Dictionary(uniqueKeysWithValues: WiFiTransferPage.english.keys.map { ($0, string($0)) })
        return WiFiTransferPage.html(strings: strings, language: Bundle.main.preferredLocalizations.first ?? "en")
    }

    static func error(_ error: Error) -> String {
        if let error = error as? WiFiTransferError { return string(error.rawValue) }
        if error is CancellationError { return string("cancelled") }
        return error.localizedDescription
    }
}

struct WiFiTransferView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourceStore
    @Environment(MusicLibrary.self) private var library
    @Environment(ScanService.self) private var scanService
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(AudioPlayerService.self) private var player
    @State private var receiver = WiFiTransferReceiver()
    @State private var sender = WiFiTransferSender()
    @State private var mode: String
    @State private var pendingScan: Task<Void, Never>?
    @State private var needsScan = false
    @State private var changedLyrics: Set<String> = []
    @State private var setupError: String?
    @State private var receivingSource: MusicSource?
    @State private var copied = false
    @State private var showStopConfirmation = false
    @State private var closeAfterStopping = false
    @State private var dismissWhenStopped = false
    @State private var showReceiveHistory = false
    #if os(macOS)
    @State private var sleepAssertion = WiFiTransferSleepAssertion()
    #endif

    init(initialMode: String = "send") { _mode = State(initialValue: initialMode) }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            header
            #endif
            transferWorkspace
        }
        .background(TransferAppearance.background)
        .foregroundStyle(TransferAppearance.text)
        #if os(iOS)
        .navigationTitle(WiFiTransferText.string("nativeTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(WiFiTransferText.string("done")) { requestClose() }
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(WiFiTransferText.string("nativeTitle")).font(.headline)
                    Text(navigationStatus).font(.caption2)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if mode != "send" {
                ToolbarItem(placement: .confirmationAction) { receiveAction }
            }
        }
        #else
        // 两栏(左边选歌, 右边选设备)放得下就够, 不再默认摊成一千多点宽的大窗。
        .frame(minWidth: 760, idealWidth: 820, minHeight: 540, idealHeight: 600)
        .presentationSizing(.fitted)
        #endif
        .interactiveDismissDisabled()
        .alert(WiFiTransferText.string("requestTitle"), isPresented: Binding(
            get: { receiver.invitation != nil },
            set: { if !$0 { receiver.allow(false) } }
        ), presenting: receiver.invitation) { _ in
            Button(WiFiTransferText.string("accept")) { receiver.allow(true) }
            Button(WiFiTransferText.string("decline"), role: .cancel) { receiver.allow(false) }
        } message: { invitation in
            Text(String(format: WiFiTransferText.string("requestSummary"), invitation.sender,
                        invitation.fileCount, ByteCountFormatter.string(fromByteCount: invitation.byteCount, countStyle: .file)))
        }
        .onDisappear { stop() }
        .onChange(of: receiver.running) { _, running in
            if !running, dismissWhenStopped { dismiss() }
        }
        .onChange(of: scenePhase) { _, phase in
            #if os(iOS)
            if phase == .background { receiver.stop(reason: "backgroundStopped"); sender.cancel(); restoreIdleTimer() }
            #endif
        }
        .onChange(of: receiver.running || sender.busy) { _, active in
            #if os(iOS)
            if active {
                ScreenWakeLeases.update(owner: Self.screenWakeOwner, holds: true)
            } else { restoreIdleTimer() }
            #else
            sleepAssertion.update(holds: active, reason: "Primuse Wi-Fi transfer")
            #endif
        }
    }

    private var transferWorkspace: some View {
        Group {
            VStack(spacing: 0) {
                #if os(iOS)
                modeSelector
                #endif
                transferContent
            }

        }
        .alert(WiFiTransferText.string(closeAfterStopping ? "closeTransferTitle" : "stopReceiveTitle"),
               isPresented: $showStopConfirmation) {
            Button(WiFiTransferText.string(closeAfterStopping ? "stopAndClose" : "stopReceiving"), role: .destructive) {
                if closeAfterStopping { finishAndClose() } else { receiver.stop() }
            }
            Button(WiFiTransferText.string("keepTransferring"), role: .cancel) {}
        } message: {
            Text(WiFiTransferText.string(sender.busy ? "closeSenderHint" : "closeReceiverHint"))
        }
    }

    @ViewBuilder
    private var transferContent: some View {
        if mode == "send" { WiFiTransferSendView(sender: sender) }
        else { receiveForm }
    }

    #if os(macOS)
    /// 标题行: 发送 / 接收的切换放在标题右边, 和关闭键一排, 下面整块都留给内容。
    private var header: some View {
        MacSheetHeader(
            Text(verbatim: WiFiTransferText.string("nativeTitle")),
            subtitle: Text(verbatim: WiFiTransferText.string("nativeSubtitle")),
            systemImage: "laptopcomputer.and.iphone",
            onClose: { requestClose() }
        ) {
            MacSheetSegmentedControl(selection: $mode, segments: [
                .init(value: "send", title: WiFiTransferText.string("send"), systemImage: "paperplane"),
                .init(value: "receive", title: WiFiTransferText.string("receive"), systemImage: "tray.and.arrow.down"),
            ])
            .disabled(receiver.running || sender.busy)
            .accessibilityIdentifier("wifiTransfer.mode")
        }
    }
    #endif

    #if os(iOS)
    private var modeSelector: some View {
        Picker(WiFiTransferText.string("nativeTitle"), selection: $mode) {
            Text(WiFiTransferText.string("send")).tag("send")
            Text(WiFiTransferText.string("receive")).tag("receive")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 10)
        .accessibilityIdentifier("wifiTransfer.mode")
        .disabled(receiver.running || sender.busy)
    }
    #endif

    private var receiveForm: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let receipt = receiver.receipts.first {
                            TransferSectionHeading(title: WiFiTransferText.string("receiveActivity"))
                            TransferReceiveReceiptView(receipt: receipt,
                                indexing: needsScan || pendingScan != nil, indexError: setupError)
                        }
                        if receiver.running, let address = receiver.address {
                            Group {
                                if geometry.size.width >= 680 {
                                    HStack(spacing: 30) {
                                        receivingIdentity.frame(maxWidth: .infinity, alignment: .leading)
                                        accessCode
                                    }
                                } else {
                                    VStack(alignment: .leading, spacing: 24) {
                                        receivingIdentity
                                        accessCode.frame(maxWidth: .infinity)
                                    }
                                }
                            }.modifier(TransferSurface(padding: 24))
                                .pmAppearFade(.contentAppear)
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "globe").font(.system(size: 23, weight: .light))
                                    .foregroundStyle(TransferAppearance.accent).frame(width: 32)
                                VStack(alignment: .leading, spacing: 7) {
                                    Toggle(WiFiTransferText.string("browserAccess"), isOn: Binding(
                                        snapshot: receiver.browserEnabled, set: { receiver.setBrowserEnabled($0) }
                                    )).toggleStyle(.switch).font(.system(size: TransferAppearance.bodySize, weight: .semibold))
                                        #if os(macOS)
                                        // Mac 上开关默认是系统强调色, 跟着这一页的品牌色。
                                        .tint(TransferAppearance.accent)
                                        #endif
                                        .accessibilityIdentifier("wifiTransfer.browser")
                                    Text(WiFiTransferText.string("browserHint"))
                                        .font(.system(size: TransferAppearance.captionSize))
                                        .foregroundStyle(TransferAppearance.muted)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if receiver.browserEnabled {
                                        addressRow(address)
                                    }
                                }
                            }.modifier(TransferSurface())
                                .pmAppearFade(.contentAppear)
                        } else if receiver.running {
                            ProgressView(WiFiTransferText.string("waiting"))
                                .frame(maxWidth: .infinity, minHeight: 280)
                                .pmAppearFade(.contentAppear)
                        } else if receiver.receipts.isEmpty {
                            VStack(spacing: 16) {
                                #if os(macOS)
                                // Mac 弹框里收小一号, 和弹框其他地方的字号成比例。
                                Image(systemName: TransferAppearance.deviceIcon(WiFiTransferText.identity.platform))
                                    .font(.system(size: 38, weight: .ultraLight))
                                    .foregroundStyle(TransferAppearance.accent)
                                    .frame(width: 80, height: 76)
                                    .background(TransferAppearance.accent.opacity(0.07), in: .rect(cornerRadius: 18))
                                Text(WiFiTransferText.identity.name).font(.system(size: 16, weight: .semibold))
                                #else
                                Image(systemName: TransferAppearance.deviceIcon(WiFiTransferText.identity.platform))
                                    .font(.system(size: 54, weight: .ultraLight))
                                    .foregroundStyle(TransferAppearance.accent)
                                    .frame(width: 112, height: 106)
                                    .background(TransferAppearance.accent.opacity(0.07), in: .rect(cornerRadius: 24))
                                Text(WiFiTransferText.identity.name).font(.system(size: 20, weight: .semibold))
                                #endif
                                Text(WiFiTransferText.string("receiveEmptyHint"))
                                    .font(.system(size: TransferAppearance.bodySize)).foregroundStyle(TransferAppearance.muted)
                                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: 400)
                            }.frame(maxWidth: .infinity, minHeight: 285)
                                .pmAppearFade(.contentAppear)
                        }
                        if receiver.receipts.count > 1 {
                            DisclosureGroup(isExpanded: $showReceiveHistory) {
                                VStack(spacing: 14) {
                                    ForEach(receiver.receipts.dropFirst()) { receipt in
                                        TransferReceiveReceiptView(receipt: receipt,
                                            indexing: needsScan || pendingScan != nil, indexError: setupError)
                                    }
                                }.padding(.top, 14)
                            } label: {
                                Text(WiFiTransferText.string("receiveHistory"))
                                    .font(.system(size: TransferAppearance.bodySize, weight: .medium))
                                    .frame(minHeight: TransferAppearance.compactTarget)
                            }.tint(TransferAppearance.accent)
                        }
                        if let error = setupError ?? receiver.error.map(WiFiTransferText.string) {
                            TransferFeedback(text: error, isError: true)
                            if let source = receivingSource, LocalImportService.hasPendingScan, pendingScan == nil {
                                Button(WiFiTransferText.string("refresh"), systemImage: "arrow.clockwise") {
                                    refreshLibrary(source: source, path: "", deleted: false)
                                }.buttonStyle(TransferButtonStyle(compact: true))
                            }
                        }
                        #if os(iOS)
                        if receiver.running {
                            Text(WiFiTransferText.string("sessionHint"))
                                .font(.system(size: TransferAppearance.captionSize))
                                .foregroundStyle(TransferAppearance.muted)
                        }
                        #endif
                    }.padding(22).id("receiveTop")
                }
                .onChange(of: receiver.receipts.first?.id) { _, _ in
                    showReceiveHistory = false
                    pmWithAnimation(.list) { scroll.scrollTo("receiveTop", anchor: .top) }
                }
                }
            }
            #if os(macOS)
            MacSheetFooter {
                Label(WiFiTransferText.string("sameNetwork"), systemImage: "wifi")
                    .font(.system(size: TransferAppearance.captionSize)).foregroundStyle(TransferAppearance.muted)
                    .lineLimit(1)
            } trailing: {
                if receiver.running {
                    Button(WiFiTransferText.string("stopReceiving")) {
                        closeAfterStopping = false
                        showStopConfirmation = true
                    }
                        .buttonStyle(.macSheet).accessibilityIdentifier("wifiTransfer.stop")
                        .disabled(receiver.stopping)
                } else {
                    Button { start() } label: {
                        Label(WiFiTransferText.string("startReceiving"), systemImage: "tray.and.arrow.down.fill")
                    }.buttonStyle(.macSheetPrimary).accessibilityIdentifier("wifiTransfer.start")
                        .keyboardShortcut(.defaultAction)
                }
            }
            #endif
        }
    }

    #if os(iOS)
    /// 导航栏副标题：发送页给出当前选择量，接收页给出会话状态,
    /// 底部信息条移除后这里是唯一的常驻状态位置。
    private var navigationStatus: String {
        if mode == "send" {
            return String(format: WiFiTransferText.string("librarySelectedSummary"),
                          sender.selectedSongIDs.count, sender.externalFiles.count)
        }
        guard receiver.running else { return WiFiTransferText.string("sameNetwork") }
        return WiFiTransferText.string(receiver.receipts.contains { !$0.finished } ? "receiving" : "receiverReady")
    }

    @ViewBuilder
    private var receiveAction: some View {
        if receiver.running {
            Button(WiFiTransferText.string("stopReceiving")) {
                closeAfterStopping = false
                showStopConfirmation = true
            }
            .disabled(receiver.stopping)
            .accessibilityIdentifier("wifiTransfer.stop")
        } else {
            Button(WiFiTransferText.string("startReceiving")) { start() }
                .fontWeight(.semibold)
                .accessibilityIdentifier("wifiTransfer.start")
        }
    }
    #endif

    private var receivingIdentity: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(WiFiTransferText.identity.name, systemImage: TransferAppearance.deviceIcon(WiFiTransferText.identity.platform))
                .font(.system(size: 17, weight: .semibold))
            Label(WiFiTransferText.string(receiver.receipts.contains { !$0.finished } ? "receiving" : "receiverReady"), systemImage: "circle.fill")
                .font(.system(size: TransferAppearance.captionSize, weight: .medium))
                .foregroundStyle(TransferAppearance.accent)
            Text(WiFiTransferText.string("receiveHint"))
                .font(.system(size: TransferAppearance.captionSize)).foregroundStyle(TransferAppearance.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let address = receiver.address {
                Text(address).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(TransferAppearance.muted)
                    .textSelection(.enabled).accessibilityIdentifier("wifiTransfer.address")
            }
        }
    }

    private var accessCode: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(WiFiTransferText.string("code")).font(.system(size: TransferAppearance.captionSize, weight: .medium))
                .foregroundStyle(TransferAppearance.muted)
            Text(receiver.code)
                .font(.system(size: 36, weight: .semibold, design: .monospaced)).tracking(6)
                .padding(.horizontal, 18).padding(.vertical, 14)
                .background(TransferAppearance.background, in: .rect(cornerRadius: 10))
                .textSelection(.enabled).accessibilityIdentifier("wifiTransfer.code")
            Text(WiFiTransferText.string("sessionCode"))
                .font(.system(size: TransferAppearance.captionSize)).foregroundStyle(TransferAppearance.muted)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 260, alignment: .leading)
        }
    }

    private func addressRow(_ address: String) -> some View {
        HStack(spacing: 8) {
            Text(address).font(.system(size: TransferAppearance.captionSize, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Button {
                #if os(iOS)
                UIPasteboard.general.string = address
                #else
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address, forType: .string)
                #endif
                copied = true
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: TransferAppearance.bodySize, weight: .medium))
                    .frame(width: TransferAppearance.compactTarget, height: TransferAppearance.compactTarget).contentShape(.rect)
            }.buttonStyle(.plain).foregroundStyle(TransferAppearance.accent)
                .accessibilityLabel(WiFiTransferText.string(copied ? "copied" : "copyAddress"))
        }.padding(8).background(TransferAppearance.background, in: .rect(cornerRadius: 8)).padding(.top, 5)
    }

    private func stop() {
        receiver.stop()
        sender.cancel()
        #if os(iOS)
        restoreIdleTimer()
        #else
        sleepAssertion.release()
        #endif
    }

    private func requestClose() {
        guard receiver.running || sender.busy else { dismiss(); return }
        closeAfterStopping = true
        showStopConfirmation = true
    }

    private func finishAndClose() {
        dismissWhenStopped = receiver.running
        stop()
        if !dismissWhenStopped { dismiss() }
    }

    #if os(iOS)
    /// 传输中不自动锁屏。和播放时屏幕常亮各持一份，互不还原对方的。
    private static let screenWakeOwner = "wifiTransfer"

    private func restoreIdleTimer() {
        ScreenWakeLeases.update(owner: Self.screenWakeOwner, holds: false)
    }
    #endif

    private func start() {
        setupError = nil
        copied = false
        do {
            let existing = sourceStore.source(id: LocalImportService.sourceID)
            let source: MusicSource
            if let existing, !existing.isDeleted {
                guard LocalImportService.isManagedSource(existing) else { throw WiFiTransferError.unavailable }
                var current = existing
                current.basePath = LocalImportService.musicDirectory.path
                if current.basePath != existing.basePath {
                    try sourceStore.updateDurably(existing.id) { $0.basePath = current.basePath }
                }
                source = sourceStore.source(id: existing.id) ?? current
            } else {
                source = LocalImportService.makeSource(name: String(localized: "local_import_source_name"))
                try sourceStore.addDurably(source)
            }
            guard source.isEnabled else { setupError = WiFiTransferText.string("enableSource"); return }
            receivingSource = source
            receiver.start(root: LocalImportService.ensureMusicDirectory(), identity: WiFiTransferText.identity,
                           page: WiFiTransferText.page, willChange: { LocalImportService.markPendingScan() },
                           log: { plog($0) }) { path, deleted in
                refreshLibrary(source: source, path: path, deleted: deleted)
            }
            if LocalImportService.hasPendingScan { refreshLibrary(source: source, path: "", deleted: false) }
        } catch { setupError = WiFiTransferText.error(error) }
    }

    private func refreshLibrary(source: MusicSource, path: String, deleted: Bool) {
        setupError = nil
        needsScan = true
        let changedURL = URL(fileURLWithPath: "/" + path)
        if PrimuseConstants.readableLyricsExtensions.contains(changedURL.pathExtension.lowercased()) {
            changedLyrics.insert(changedURL.deletingPathExtension().path)
        }
        if deleted {
            if let host = library.catalogHost, host.revisions.isReadable {
                // 曲库目录按 (源, 路径) 索引直接查,不再整库过一遍。
                let reader = host.reader
                let sourceID = source.id
                let filePath = "/" + path
                Task {
                    let ids: [String]
                    do {
                        ids = try await reader.songIDs(sourceID: sourceID, filePath: filePath)
                    } catch {
                        plog("📚 Wi-Fi transfer catalog path lookup failed: \(error)")
                        ids = await WiFiTransferReceivedSongs.songIDs(sourceID: sourceID, filePath: filePath, library: library) ?? []
                    }
                    if !ids.isEmpty {
                        await player.prepareQueueForRemovingSongs(withIDs: Set(ids))
                    }
                }
            } else {
                Task {
                    let ids = await WiFiTransferReceivedSongs.songIDs(sourceID: source.id, filePath: "/" + path, library: library)
                    if let ids, !ids.isEmpty { await player.prepareQueueForRemovingSongs(withIDs: Set(ids)) }
                }
            }
        }
        guard pendingScan == nil else { return }
        // Keep this task alive after navigation: a completed upload must still
        // reach the library even if the user closes the transfer screen at once.
        pendingScan = Task { @MainActor in
            defer { pendingScan = nil }
            while needsScan {
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                while scanService.scanStates[source.id]?.isScanning == true {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
                needsScan = false
                // 每收完一个文件就扫一次, 不申请系统的持续处理任务, 免得任务卡片一首一弹 (#201)。
                let started = scanService.scanSource(source, sourceManager: sourceManager, library: library,
                                                     sourceStore: sourceStore, scraperService: scraperService,
                                                     requestsContinuedProcessing: false)
                guard started else { setupError = WiFiTransferText.string("unavailable"); return }
                while scanService.scanStates[source.id]?.isScanning == true {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
                if let failure = scanService.scanStates[source.id]?.failureMessage {
                    setupError = failure
                    return
                }
                if needsScan { continue }
                let lyricsStems = changedLyrics
                changedLyrics.removeAll()
                // 模型在内存里同原来在整库上筛;放掉了按文件名主干问曲库目录,答不了就这一轮不清(U12)。
                let changedSongIDs = await WiFiTransferReceivedSongs.songIDs(
                    withLyricsStems: lyricsStems, sourceID: source.id, library: library
                ) ?? []
                for songID in changedSongIDs {
                    if await MetadataAssetStore.shared.invalidateLyricsCache(forSongID: songID) {
                        NotificationCenter.default.post(name: .primuseLyricsDidChange, object: songID)
                    }
                }
            }
        }
    }
}

#if os(macOS)
/// Holds an `NSProcessInfo` idle-system-sleep activity token while a macOS
/// Wi-Fi transfer session is actively sending or listening.
@MainActor
private final class WiFiTransferSleepAssertion {
    private var token: NSObjectProtocol?

    func update(holds: Bool, reason: String) {
        if holds {
            guard token == nil else { return }
            token = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled,
                reason: reason
            )
        } else {
            release()
        }
    }

    func release() {
        guard let existing = token else { return }
        token = nil
        ProcessInfo.processInfo.endActivity(existing)
    }
}
#endif
#endif
