import Foundation

/// 这台 Mac 上现在真有哪些字体。
///
/// Mac 上按名字去要一个没装的系统字体，系统会当成 App 要用它、弹窗问要不要下载，一个字体弹一次。所以画字、列字体
/// 之前都先问这里，能不点名就不点名：
/// 1. 系统给的名单里有，就是有。名单只列装着的，读它不点任何一个字体的名。
/// 2. 名单里没有，但平时随系统装着的那几种（系统有时装了却不列出来），和用户在这台 Mac 上点过下载的：
///    用不许下载的方式点名核对一次，记住结果。
/// 3. 其余的一律算没有，不点名。
public final class InstalledFontCatalog: @unchecked Sendable {
    /// 系统名单里的全部 PostScript 名。
    public typealias Listing = @Sendable () -> Set<String>
    /// 点名核对一个字体在不在。实现必须不引出下载。
    public typealias Probe = @Sendable (String) -> Bool

    private let listing: Listing
    private let probe: Probe
    private let builtInNames: Set<String>
    private let saveDownloaded: @Sendable (Set<String>) -> Void

    private let lock = NSLock()
    private var listed: Set<String>?
    private var downloaded: Set<String>
    private var answers: [String: Bool] = [:]

    /// - Parameters:
    ///   - builtInNames: 平时随系统装着的字体，名单里没有时也值得核对。
    ///   - downloaded: 用户以前在这台 Mac 上点过下载、下好了的。
    public init(
        builtInNames: Set<String>,
        downloaded: Set<String> = [],
        listing: @escaping Listing,
        probe: @escaping Probe,
        saveDownloaded: @escaping @Sendable (Set<String>) -> Void = { _ in }
    ) {
        self.builtInNames = builtInNames
        self.downloaded = downloaded
        self.listing = listing
        self.probe = probe
        self.saveDownloaded = saveDownloaded
    }

    public func contains(_ postScriptName: String) -> Bool {
        if currentListing().contains(postScriptName) { return true }
        let known: Bool? = lock.withLock {
            guard builtInNames.contains(postScriptName) || downloaded.contains(postScriptName) else { return false }
            return answers[postScriptName]
        }
        if let known { return known }
        let answer = probe(postScriptName)
        lock.withLock { answers[postScriptName] = answer }
        return answer
    }

    /// 重新看一遍：用户可能在字体册里装上、删掉了字体。删掉的还当它在、按名字去画，又会引出下载提示。
    public func refresh() {
        let latest = listing()
        lock.withLock {
            listed = latest
            answers.removeAll()
        }
    }

    /// 用户点的下载结束了：真的有了才算，并记住这台 Mac 下过它，重启后名单里没有也认得出来。
    public func confirmDownload(of postScriptName: String) -> Bool {
        refresh()
        let isNew = lock.withLock { downloaded.insert(postScriptName).inserted }
        let isHere = contains(postScriptName)
        let changed: Set<String>? = lock.withLock {
            if !isHere { downloaded.remove(postScriptName) }
            return isHere == isNew ? downloaded : nil
        }
        if let changed { saveDownloaded(changed) }
        return isHere
    }

    private func currentListing() -> Set<String> {
        if let listed = lock.withLock({ listed }) { return listed }
        let latest = listing()
        return lock.withLock {
            if let listed { return listed }
            listed = latest
            return latest
        }
    }
}
