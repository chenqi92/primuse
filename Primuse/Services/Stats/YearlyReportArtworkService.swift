import Foundation
import Observation
import PrimuseKit
import SwiftUI
#if canImport(BackgroundAssets)
import BackgroundAssets
import System
#endif
#if os(iOS)
import UIKit
typealias YearlyReportPlatformImage = UIImage
#elseif os(macOS)
import AppKit
typealias YearlyReportPlatformImage = NSImage
#endif

/// 年度报告插画的 Apple 托管资源包（iOS / macOS 26.4+）。
///
/// 插画不随主安装包下发；由系统后台预拉取或在启动、打开听歌统计时自动拉取，也可在听歌统计与存储设置中手动下载或移除。
/// 旧系统或离线环境下 `YearlyArtView` 自动回退到内置 SF Symbol 占位图。
/// Debug 构建可通过环境变量 `PRIMUSE_YEARLY_REPORT_ARTWORK=<目录>` 指向本地插画目录或 `YearlyReport.xcassets`。
enum YearlyReportArtworkPack {
    static let assetPackID = "YearlyReportArtwork"
    static let artworkDirectory = "artwork"
    static let sentinelName = "decor_overview_hourglass"
    static let supportedExtensions = ["webp", "png"]
    static let approximateDownloadBytes: Int64 = 5_000_000

    nonisolated static var formattedDownloadSize: String {
        ByteCountFormatter.string(fromByteCount: approximateDownloadBytes, countStyle: .file)
    }

    #if DEBUG
    nonisolated static var debugOverrideDirectory: URL? {
        ProcessInfo.processInfo.environment["PRIMUSE_YEARLY_REPORT_ARTWORK"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    #endif

    /// 系统版本支持托管资源包（用于决定是否展示手动下载与状态入口，不因开发签名隐藏入口）。
    nonisolated static var isPlatformEligible: Bool {
        #if DEBUG
        if debugOverrideDirectory != nil { return true }
        #endif
        if #available(iOS 26.4, macOS 26.4, *) {
            return true
        }
        return false
    }

    /// 当前进程签名与运行环境可直接调用 `AssetPackManager`。
    nonisolated static var isSystemSupported: Bool {
        #if DEBUG
        if debugOverrideDirectory != nil { return true }
        #endif
        if #available(iOS 26.4, macOS 26.4, *) {
            return BackgroundAssetsPrerequisites.isSatisfied
        }
        return false
    }

    nonisolated static func imageURL(named name: String, in directory: URL) -> URL? {
        let fm = FileManager.default
        for ext in supportedExtensions {
            let candidate = directory.appendingPathComponent("\(name).\(ext)", isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let imageset = directory.appendingPathComponent("\(name).imageset", isDirectory: true)
        for suffix in ["@3x.png", "@2x.png", ".png"] {
            let candidate = imageset.appendingPathComponent("\(name)\(suffix)", isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    nonisolated static func locateDirectory() -> URL? {
        #if DEBUG
        if let dir = debugOverrideDirectory {
            return resolvedArtworkDirectory(from: dir)
        }
        #endif
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, *),
           let manager = BackgroundAssetsPrerequisites.manager,
           manager.assetPackIsAvailableLocally(withID: assetPackID),
           let url = try? manager.url(for: FilePath(artworkDirectory)) {
            return resolvedArtworkDirectory(from: url)
        }
        #endif
        return nil
    }

    nonisolated static func resolvedArtworkDirectory(from root: URL) -> URL? {
        if imageURL(named: sentinelName, in: root) != nil {
            return root
        }
        let nested = root.appendingPathComponent(artworkDirectory, isDirectory: true)
        if imageURL(named: sentinelName, in: nested) != nil {
            return nested
        }
        return nil
    }

    nonisolated static func download(
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        if let local = locateDirectory() { return local }
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            try await AppleHostedAssetPackResolver.ensureLocalAvailability(
                ofAssetPackWithID: assetPackID,
                manager: manager,
                progress: progress
            )
            if let local = locateDirectory() { return local }
        }
        #endif
        throw YearlyReportArtworkError.unavailable
    }

    nonisolated static func remove() async {
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            try? await manager.remove(assetPackWithID: assetPackID)
        }
        #endif
    }
}

enum YearlyReportArtworkError: Error, Sendable {
    case unavailable
}

@MainActor
@Observable
final class YearlyReportArtworkService {
    private(set) var artworkDirectory: URL?
    private(set) var state: State
    private(set) var failureReason: String?

    @ObservationIgnored private let isPlatformEligibleProvider: @Sendable () -> Bool
    @ObservationIgnored private let isSystemSupportedProvider: @Sendable () -> Bool
    @ObservationIgnored private let locateProvider: @Sendable () -> URL?
    @ObservationIgnored private let downloadProvider: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> URL
    @ObservationIgnored private let removeProvider: @Sendable () async -> Void
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private let imageCache: NSCache<NSString, YearlyReportPlatformImage>

    init(
        isPlatformEligible: @escaping @Sendable () -> Bool = { YearlyReportArtworkPack.isPlatformEligible },
        isSystemSupported: @escaping @Sendable () -> Bool = { YearlyReportArtworkPack.isSystemSupported },
        locate: @escaping @Sendable () -> URL? = { YearlyReportArtworkPack.locateDirectory() },
        downloadWithProgress: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> URL = { progress in
            try await YearlyReportArtworkPack.download(progress: progress)
        },
        remove: @escaping @Sendable () async -> Void = { await YearlyReportArtworkPack.remove() },
        defaults: UserDefaults = .standard
    ) {
        self.isPlatformEligibleProvider = isPlatformEligible
        self.isSystemSupportedProvider = isSystemSupported
        self.locateProvider = locate
        self.downloadProvider = downloadWithProgress
        self.removeProvider = remove
        self.defaults = defaults
        self.state = (isPlatformEligible() || isSystemSupported()) ? .notDownloaded : .unsupportedSystem
        let cache = NSCache<NSString, YearlyReportPlatformImage>()
        cache.countLimit = 48
        self.imageCache = cache
    }
}

extension YearlyReportArtworkService {
    static let shared = YearlyReportArtworkService()
    static let autoDownloadDisabledKey = "primuse.yearlyReportArtwork.autoDownloadDisabled"

    enum State: Equatable, Sendable {
        case unsupportedSystem
        case notDownloaded
        case downloading(Double)
        case ready
        case failed
    }

    convenience init(
        isSystemSupported: @escaping @Sendable () -> Bool,
        locate: @escaping @Sendable () -> URL?,
        download: @escaping @Sendable () async throws -> URL
    ) {
        self.init(
            isPlatformEligible: isSystemSupported,
            isSystemSupported: isSystemSupported,
            locate: locate,
            downloadWithProgress: { _ in try await download() },
            remove: {}
        )
    }

    var isEligibleForControls: Bool {
        isPlatformEligibleProvider() || isSystemSupportedProvider() || artworkDirectory != nil
    }

    func refreshAvailability() async {
        guard loadTask == nil else { return }
        let locate = locateProvider
        let local = await Task.detached(priority: .userInitiated) {
            locate()
        }.value
        if let local {
            setArtworkDirectory(local)
            state = .ready
            failureReason = nil
        } else {
            artworkDirectory = nil
            if !isEligibleForControls {
                state = .unsupportedSystem
                failureReason = nil
            } else if state != .failed {
                state = .notDownloaded
            }
        }
    }

    /// 启动后在非受限网络（如 Wi-Fi）下后台静默预拉取；用户主动移除过时不自动重下。
    func prefetchOnStartupIfPermitted() {
        guard artworkDirectory == nil,
              loadTask == nil,
              !defaults.bool(forKey: Self.autoDownloadDisabledKey) else { return }
        let monitor = NetworkMonitor.shared
        guard !monitor.isExpensive, !monitor.isConstrained else { return }
        ensureAvailable()
    }

    /// 进入听歌统计或年度报告时的自动准备；用户主动移除过时只查找本地已有副本，不强行重下。
    func ensureAvailable() {
        guard artworkDirectory == nil, loadTask == nil else { return }
        let autoDownloadAllowed = !defaults.bool(forKey: Self.autoDownloadDisabledKey)
        startLoad(userInitiated: false, allowNetworkDownload: autoDownloadAllowed)
    }

    /// 用户点击「下载」或「重新下载」时触发。
    func downloadArtwork() {
        defaults.set(false, forKey: Self.autoDownloadDisabledKey)
        guard loadTask == nil else { return }
        if artworkDirectory != nil, state == .ready { return }
        startLoad(userInitiated: true, allowNetworkDownload: true)
    }

    func cancelDownload() {
        loadTask?.cancel()
        loadTask = nil
        if artworkDirectory == nil {
            state = isEligibleForControls ? .notDownloaded : .unsupportedSystem
        }
    }

    func removeArtwork() async {
        loadTask?.cancel()
        loadTask = nil
        defaults.set(true, forKey: Self.autoDownloadDisabledKey)
        let remove = removeProvider
        await Task.detached(priority: .userInitiated) {
            await remove()
        }.value
        imageCache.removeAllObjects()
        artworkDirectory = nil
        failureReason = nil
        state = isEligibleForControls ? .notDownloaded : .unsupportedSystem
    }

    func waitForCurrentLoad() async {
        await loadTask?.value
    }

    func image(named name: String) -> Image? {
        if let directory = artworkDirectory {
            let key = name as NSString
            if let cached = imageCache.object(forKey: key) {
                return Self.swiftUIImage(from: cached)
            }
            if let url = YearlyReportArtworkPack.imageURL(named: name, in: directory),
               let loaded = Self.loadPlatformImage(from: url) {
                imageCache.setObject(loaded, forKey: key)
                return Self.swiftUIImage(from: loaded)
            }
        }
        return Self.bundledImage(named: name)
    }

    private func startLoad(userInitiated: Bool, allowNetworkDownload: Bool) {
        let locate = locateProvider
        let isEligible = isPlatformEligibleProvider
        let isSupported = isSystemSupportedProvider
        let download = downloadProvider
        loadTask = Task { [weak self] in
            defer { self?.loadTask = nil }
            let local = await Task.detached(priority: .userInitiated) {
                locate()
            }.value
            if let local {
                self?.setArtworkDirectory(local)
                self?.state = .ready
                self?.failureReason = nil
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard allowNetworkDownload else {
                self.state = (isEligible() || isSupported()) ? .notDownloaded : .unsupportedSystem
                return
            }
            guard isSupported() else {
                if isEligible() {
                    if userInitiated {
                        self.state = .failed
                        self.failureReason = String(localized: "yearly_artwork_download_dev_build")
                    } else if self.state != .failed {
                        self.state = .notDownloaded
                    }
                } else {
                    self.state = .unsupportedSystem
                    self.failureReason = nil
                }
                return
            }
            self.state = .downloading(0)
            self.failureReason = nil
            do {
                let onProgress: @Sendable (Double) -> Void = { [weak self] fraction in
                    guard let service = self else { return }
                    Task { @MainActor in
                        service.updateProgress(fraction)
                    }
                }
                let downloaded = try await Task.detached(priority: userInitiated ? .userInitiated : .utility) {
                    try await download(onProgress)
                }.value
                guard !Task.isCancelled else { return }
                self.setArtworkDirectory(downloaded)
                self.state = .ready
                self.failureReason = nil
            } catch is CancellationError {
                if self.artworkDirectory == nil {
                    self.state = self.isEligibleForControls ? .notDownloaded : .unsupportedSystem
                }
            } catch {
                plog("YearlyReportArtwork: on-demand fetch unavailable (\(error.localizedDescription))")
                self.state = .failed
                self.failureReason = Self.failureText(for: error)
            }
        }
    }

    private func updateProgress(_ fraction: Double) {
        guard case .downloading = state else { return }
        let clamped = min(max(fraction, 0), 1)
        state = .downloading(clamped)
    }

    private func setArtworkDirectory(_ directory: URL) {
        if artworkDirectory != directory {
            imageCache.removeAllObjects()
            artworkDirectory = directory
        }
    }

    private static func failureText(for error: any Error) -> String {
        if Bundle.main.distributionChannel == .development {
            return String(localized: "yearly_artwork_download_dev_build")
        }
        let detail = (error as? AssetPackDownloadStalledError).map {
            $0.didBegin ? String(localized: "asset_pack_download_stalled") : String(localized: "asset_pack_download_not_started")
        } ?? error.localizedDescription
        return String(format: String(localized: "karaoke_ai_download_failed_format"), detail)
    }

    private static func loadPlatformImage(from url: URL) -> YearlyReportPlatformImage? {
        #if os(iOS)
        UIImage(contentsOfFile: url.path)
        #elseif os(macOS)
        NSImage(contentsOf: url)
        #endif
    }

    private static func swiftUIImage(from image: YearlyReportPlatformImage) -> Image {
        #if os(iOS)
        Image(uiImage: image)
        #elseif os(macOS)
        Image(nsImage: image)
        #endif
    }

    private static func bundledImage(named name: String) -> Image? {
        #if os(iOS)
        UIImage(named: name).map { Image(uiImage: $0) }
        #elseif os(macOS)
        NSImage(named: name).map { Image(nsImage: $0) }
        #endif
    }
}
