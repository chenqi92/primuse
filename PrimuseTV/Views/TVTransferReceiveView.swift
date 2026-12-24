#if os(tvOS)
import SwiftUI
import UIKit
import PrimuseKit

enum TVTransferText {
    static func string(_ key: String) -> String {
        NSLocalizedString(key, tableName: "WiFiTransfer", bundle: .main,
                          value: WiFiTransferPage.english[key] ?? key, comment: "")
    }

    /// "132 KB / 393.6 MB · 1.2 MB/s"; the rate is left out until it has settled.
    static func bytesLine(sent: Int64, total: Int64, rate: Double?) -> String {
        var text = ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)
            + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        if let rate {
            text += " · " + String(format: string("speedFormat"),
                                   ByteCountFormatter.string(fromByteCount: Int64(max(0, rate)), countStyle: .file))
        }
        return text
    }
}

struct TVTransferReceiveView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var receiver = WiFiTransferReceiver()
    @State private var error: String?
    @State private var showMusic = false
    @State private var showStopConfirmation = false
    @State private var requestedAction = "stop"
    @State private var actionAfterStop: String?
    @Namespace private var transferFocus

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 34) {
                HStack(spacing: 20) {
                    Image(systemName: "tray.and.arrow.down").font(.system(size: 32, weight: .medium))
                        .foregroundStyle(TVColor.brand).frame(width: 66, height: 66)
                        .background(TVColor.brand.opacity(0.12), in: .rect(cornerRadius: 18))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(TVTransferText.string("receive")).tvFont(size: 38, weight: .bold, relativeTo: .title2)
                        Text(UIDevice.current.name).tvFont(.meta).foregroundStyle(TVColor.textMuted)
                    }
                    Spacer()
                    action(TVTransferText.string("done"), icon: "xmark") { requestAction("close") }.frame(width: 180)
                }
                .alert(TVTransferText.string("stopReceiveTitle"), isPresented: $showStopConfirmation) {
                    Button(TVTransferText.string(requestedAction == "close" ? "stopAndClose" : "stopReceiving"), role: .destructive) {
                        performAction(requestedAction)
                    }
                    Button(TVTransferText.string("keepTransferring"), role: .cancel) {}
                } message: { Text(TVTransferText.string("closeReceiverHint")) }
                HStack(alignment: .top, spacing: 34) {
                    VStack(alignment: .leading, spacing: 28) {
                        HStack(spacing: 20) {
                            Image(systemName: "appletv")
                                .font(.system(size: 55, weight: .light)).foregroundStyle(TVColor.brand)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(TVTransferText.string(receiver.running ? (receiver.receipts.contains { !$0.finished } ? "receiving" : "receiverReady") : "receiveEmptyTitle"))
                                    .tvFont(.cardTitle)
                                Text(TVTransferText.string("receiveEmptyHint")).tvFont(.meta)
                                    .foregroundStyle(TVColor.textMuted).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Rectangle().fill(TVColor.text.opacity(0.09)).frame(height: 1)
                        if let address = receiver.address {
                            Text(TVTransferText.string("code")).tvFont(.caption, weight: .medium).foregroundStyle(TVColor.textMuted)
                            Text(receiver.code).tvFont(.heroTitle, weight: .semibold, design: .monospaced)
                                .tracking(12).accessibilityIdentifier("wifiTransfer.code")
                            Text(TVTransferText.string("receiveHint")).tvFont(.meta)
                                .foregroundStyle(TVColor.textMuted).fixedSize(horizontal: false, vertical: true)
                            Text(address).tvFont(.meta, design: .monospaced)
                                .foregroundStyle(TVColor.textMuted).accessibilityIdentifier("wifiTransfer.address")
                        } else if receiver.running {
                            // 与下面的空闲文案用同一套高度/对齐,两个状态之间才不会上下跳。
                            ProgressView(TVTransferText.string("waiting")).tvFont(.caption)
                                .frame(minHeight: 190, alignment: .topLeading)
                        } else {
                            Text(TVTransferText.string("receiveHint")).tvFont(.caption)
                                .foregroundStyle(TVColor.textMuted).lineSpacing(6)
                                .fixedSize(horizontal: false, vertical: true).frame(minHeight: 190, alignment: .topLeading)
                        }
                        action(TVTransferText.string(receiver.running ? "stopReceiving" : "startReceiving"),
                               icon: receiver.running ? "stop.circle" : "tray.and.arrow.down",
                               enabled: !receiver.stopping) {
                            if receiver.running { requestAction("stop") } else { start() }
                        }.frame(maxWidth: 360)
                            .prefersDefaultFocus(true, in: transferFocus)
                    }
                    .padding(36).frame(maxWidth: .infinity, alignment: .leading)
                    .background(TVColor.card, in: .rect(cornerRadius: 22))
                    .focusSection()

                    VStack(alignment: .leading, spacing: 24) {
                        receiptCard
                        VStack(alignment: .leading, spacing: 18) {
                            Label(TVTransferText.string("browserAccess"), systemImage: "globe")
                                .tvFont(.rowTitle)
                            Text(TVTransferText.string("browserHint")).tvFont(.meta)
                                .foregroundStyle(TVColor.textMuted).fixedSize(horizontal: false, vertical: true)
                            browserAccessToggle
                        }.padding(28).background(TVColor.card, in: .rect(cornerRadius: 22))
                        if let error = error ?? receiver.error.map(TVTransferText.string) ?? store.transferScanError.map(TVTransferText.string) {
                            Text(error).tvFont(.caption).foregroundStyle(.red)
                        }
                        Text(TVTransferText.string("tvStorage")).tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted).lineSpacing(4)
                    }.frame(width: 520).focusSection()
                }
                Text(TVTransferText.string("keepOpen")).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                Spacer(minLength: 0)
            }.padding(.horizontal, 80).padding(.vertical, 56).foregroundStyle(TVColor.text)
        }
        .focusScope(transferFocus)
        .onExitCommand { requestAction("close") }
        .alert(TVTransferText.string("requestTitle"), isPresented: Binding(
            get: { receiver.invitation != nil }, set: { if !$0 { receiver.allow(false) } }
        ), presenting: receiver.invitation) { _ in
            Button(TVTransferText.string("accept")) { receiver.allow(true) }
            Button(TVTransferText.string("decline"), role: .cancel) { receiver.allow(false) }
        } message: { invitation in
            Text(String(format: TVTransferText.string("requestSummary"), invitation.sender, invitation.fileCount,
                        ByteCountFormatter.string(fromByteCount: invitation.byteCount, countStyle: .file)))
        }
        .tvFullScreenCover(isPresented: $showMusic) { TVReceivedMusicView().environment(store) }
        .onDisappear { stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { receiver.stop(reason: "backgroundStopped"); restoreIdleTimer() }
        }
        .onChange(of: receiver.running) { _, running in
            if running {
                ScreenWakeLeases.update(owner: Self.screenWakeOwner, holds: true)
            } else {
                restoreIdleTimer()
                if let next = actionAfterStop { actionAfterStop = nil; performAction(next) }
            }
        }
    }

    private var receiptCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let receipt = receiver.receipts.first {
                Label(TVTransferText.string(receipt.finished ? (receipt.succeeded ? "receiveCompleted" : "receiveInterrupted") : "receiving"),
                      systemImage: receipt.succeeded ? "checkmark.circle.fill" : "tray.and.arrow.down")
                    .tvFont(.rowTitle)
                HStack {
                    Text(receipt.sender ?? TVTransferText.string("browserSender"))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(String(format: TVTransferText.string("receiveCount"), receipt.completed, receipt.fileCount))
                        .monospacedDigit()
                }.tvFont(.meta).foregroundStyle(TVColor.textMuted)
                if !receipt.finished {
                    ProgressView(value: receipt.progress).tint(TVColor.brand)
                    Text(TVTransferText.bytesLine(sent: receipt.receivedBytes, total: receipt.byteCount, rate: receipt.bytesPerSecond))
                        .tvFont(.caption).monospacedDigit().foregroundStyle(TVColor.textMuted)
                    Text(receipt.files.last(where: { !$0.finished })?.path ?? TVTransferText.string("receiveWaitingFiles"))
                        .tvFont(.caption).lineLimit(1).truncationMode(.middle)
                }
                if let failure = receipt.error {
                    Text(TVTransferText.string(failure)).tvFont(.caption)
                        .foregroundStyle(.orange).lineLimit(3)
                }
                if store.transferIsIndexing {
                    ProgressView(TVTransferText.string("indexing")).tvFont(.caption)
                } else if receipt.completed > 0, store.transferScanError == nil {
                    Text(TVTransferText.string("receiveStored")).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                }
            } else {
                Text(TVTransferText.string("receiveActivity")).tvFont(.rowTitle)
                Text(TVTransferText.string("receiverReady")).tvFont(.meta).foregroundStyle(TVColor.textMuted)
            }
            action(TVTransferText.string("library"), icon: "music.note.list") { requestAction("music") }
        }.padding(28).background(TVColor.card, in: .rect(cornerRadius: 22))
    }

    private func requestAction(_ value: String) {
        if receiver.running {
            requestedAction = value
            showStopConfirmation = true
        } else { performAction(value) }
    }

    private func performAction(_ value: String) {
        if receiver.running {
            actionAfterStop = value
            stop()
        } else if value == "close" { dismiss() }
        else if value == "music" { showMusic = true }
    }

    private var browserAccessToggle: some View {
        TVFocusButton(radius: 14, scale: 1.0, lift: 0, action: {
            receiver.setBrowserEnabled(!receiver.browserEnabled)
        }) { focused in
            HStack(spacing: 18) {
                Text(TVTransferText.string(receiver.browserEnabled ? "enabled" : "disabled"))
                    .tvFont(.caption, weight: .medium)
                    .foregroundStyle(TVColor.text)
                Spacer(minLength: 12)
                ZStack(alignment: receiver.browserEnabled ? .trailing : .leading) {
                    Capsule().fill(receiver.browserEnabled ? TVColor.brand : TVColor.surfaceStrong)
                        .frame(width: 62, height: 34)
                    Circle().fill(.white).frame(width: 28, height: 28).padding(3)
                }
                .animation(.easeOut(duration: 0.18), value: receiver.browserEnabled)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            .background(focused ? TVColor.surfaceStrong : TVColor.surface, in: .rect(cornerRadius: 14))
        }
        .accessibilityLabel(TVTransferText.string("browserAccess"))
        .accessibilityValue(TVTransferText.string(receiver.browserEnabled ? "enabled" : "disabled"))
        .disabled(!receiver.running || receiver.stopping)
        .opacity(receiver.running && !receiver.stopping ? 1 : 0.4)
    }

    private func action(_ title: String, icon: String, enabled: Bool = true, perform: @escaping () -> Void) -> some View {
        TVFocusButton(radius: 14, scale: 1.02, lift: 0, action: perform) { focused in
            Label(title, systemImage: icon).tvFont(.caption, weight: .semibold)
                .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
                .padding(.horizontal, 24).padding(.vertical, 18).frame(maxWidth: .infinity, alignment: .leading)
                .background(focused ? TVColor.brand : TVColor.surface, in: RoundedRectangle(cornerRadius: 14))
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func start() {
        error = nil
        do {
            let source = try store.prepareTransferSource()
            let strings = Dictionary(uniqueKeysWithValues: WiFiTransferPage.english.keys.map { ($0, TVTransferText.string($0)) })
            receiver.start(root: TVLocalTransferSource.root,
                           identity: .init(id: WiFiTransferIdentity.localID, name: UIDevice.current.name, platform: "Apple TV"),
                           page: WiFiTransferPage.html(strings: strings, language: Bundle.main.preferredLocalizations.first ?? "en"),
                           willChange: { TVLocalTransferSource.markPendingScan() },
                           log: { plog($0) }) { path, deleted in
                refresh(source: source, path: path, deleted: deleted)
            }
            refresh(source: source, path: "", deleted: false)
        } catch { self.error = (error as? WiFiTransferError).map { TVTransferText.string($0.rawValue) } ?? error.localizedDescription }
    }

    private func stop() { receiver.stop(); restoreIdleTimer() }

    /// 接收中不让电视进屏保。和播放时屏幕常亮、全屏页各持一份，互不还原对方的。
    private static let screenWakeOwner = "tvTransferReceive"

    private func restoreIdleTimer() {
        ScreenWakeLeases.update(owner: Self.screenWakeOwner, holds: false)
    }

    private func refresh(source: MusicSource, path: String, deleted: Bool) {
        store.queueTransferScan(source: source, path: path, deleted: deleted)
    }

}

struct TVReceivedMusicView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// 收到的歌在主线程外读(`CatalogPageContent`):刚收完歌还在入库时打开,body 里同步读要一直等目录。
    @State private var page = CatalogPageContent<[Song]>()

    private var latestKey: CatalogPageKey { CatalogPageKey(TVLocalTransferSource.sourceID, library: store.library) }

    var body: some View {
        let key = page.taskKey(latestKey)
        let received = page.value(for: TVLocalTransferSource.sourceID)
        let songs = received ?? []
        ZStack {
            // 读歌的任务挂在底色上:跟着这一页来去,列表外面不多套一层。
            TVColor.bg.ignoresSafeArea()
                .task(id: key) {
                    await page.load(key, latest: { latestKey }) {
                        await store.library.catalogScopedSongsOffTheMain(.source(TVLocalTransferSource.sourceID))
                    }
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(TVTransferText.string("library")).tvFont(size: 38, weight: .bold, relativeTo: .title2)
                    TVFocusButton(scale: 1.02, lift: 0, action: { dismiss() }) { focused in
                        Label(TVTransferText.string("done"), systemImage: "xmark")
                            .tvFont(.caption, weight: .semibold)
                            .padding(.horizontal, 24).padding(.vertical, 16)
                            .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
                            .background(focused ? TVColor.brand : TVColor.surface, in: .rect(cornerRadius: 14))
                    }
                    if received == nil {
                        ProgressView().tint(TVColor.brand).frame(maxWidth: .infinity, minHeight: 300)
                    } else if songs.isEmpty {
                        Text(TVTransferText.string("emptySelection")).foregroundStyle(TVColor.textMuted)
                    }
                    TVPagedList(songs, alignment: .leading, spacing: 24) { _, song, onFocusChanged in
                        TVFocusButton(scale: 1.01, lift: 0, action: {
                            if store.currentSongID == song.id { store.togglePlayPause() }
                            // 接收列表保持自身顺序作为队列,从点选曲开始,并沿用当前随机开关。
                            else { _ = store.playResolvedQueue(songIDs: songs.map(\.id), shuffled: store.shuffleEnabled, startingAt: song.id) }
                        }, onFocusChanged: onFocusChanged) { focused in
                            HStack(spacing: 22) {
                                Image(systemName: store.currentSongID == song.id && store.playPauseAction != .play ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 32))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(song.title).tvFont(.rowTitle)
                                    Text(song.artistName ?? "").tvFont(.caption)
                                }
                                Spacer()
                            }
                            .padding(22).foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
                            .background(focused ? TVColor.brand : TVColor.surface, in: RoundedRectangle(cornerRadius: TVRadius.card))
                        }
                    }
                }.padding(.horizontal, 80).padding(.vertical, 56)
            }
        }
        .onPlayPauseCommand { store.togglePlayPause() }
    }
}
#endif
