#if os(macOS)
import AppKit
import CoreText
import PrimuseKit
import SwiftUI

// Mac 上按名字去要一个没装的系统字体,系统会弹窗问要不要下载,一个字体弹一次:打开歌词字体设置曾经一口气弹出一串。
// 所以 Mac 上画字、列字体、量字宽都先问 `MacFonts`,没有的用系统字体;点名核对只用不许下载的方式;
// 真去下载只有用户点了某个字体那一条路(`PlayerTextFontLibrary.prepare(_:userRequested:)`)。

enum MacFonts {
    /// 用户在这台 Mac 上点过下载、下好了的字体名。只在这台 Mac 上有意义,不随 iCloud 同步。
    private static let downloadedKey = "primuse.fonts.downloadedOnThisMac"

    static let system = InstalledFontCatalog(
        builtInNames: PlayerTextFont.Builtin.namesComingWithMacOS,
        downloaded: Set(UserDefaults.standard.stringArray(forKey: downloadedKey) ?? []),
        listing: { Set(CTFontManagerCopyAvailablePostScriptNames() as? [String] ?? []) },
        probe: { findsWithoutDownloading($0) },
        saveDownloaded: { UserDefaults.standard.set($0.sorted(), forKey: downloadedKey) }
    )

    #if DEBUG
    /// 测试:换成一台缺字体的 Mac。
    nonisolated(unsafe) static var replacementForTesting: InstalledFontCatalog?
    static var current: InstalledFontCatalog { replacementForTesting ?? system }
    #else
    static var current: InstalledFontCatalog { system }
    #endif

    /// 按名字建一个,明说不许下载、不许自动激活:没有的话系统给的是替代字体,名字对不上。
    static func findsWithoutDownloading(_ postScriptName: String) -> Bool {
        (CTFontCopyPostScriptName(withoutDownloading(postScriptName, size: 12)) as String) == postScriptName
    }

    static func withoutDownloading(_ postScriptName: String, size: CGFloat) -> CTFont {
        CTFontCreateWithNameAndOptions(
            postScriptName as CFString, size, nil, [.preventAutoActivation, .preventAutoDownload]
        )
    }
}

extension PlayerTextFont {
    /// 这个字重要用的那一面在不在这台 Mac 上。导入的字体直接按文件画,不经系统字体库,不用查。
    func isOnThisMac(weight: Font.Weight) -> Bool {
        guard case let .builtin(builtin) = self else { return true }
        let name = builtin == .pingFang ? Self.pingFangPostScriptName(for: weight) : builtin.macPostScriptName
        return name.map { MacFonts.current.contains($0) } ?? true
    }
}

extension PlayerTextFont.Builtin {
    /// Mac 上查和下载用的名字。西文几种画的时候按家族名取,查要用 PostScript 名。nil 是系统界面字体,总在。
    var macPostScriptName: String? {
        switch self {
        case .georgia: "Georgia"
        case .palatino: "Palatino-Roman"
        case .charter: "Charter-Roman"
        case .iowan: "IowanOldStyle-Roman"
        default: postScriptName
        }
    }

    /// 平时随 macOS 装着的。不保证每台都有(苹方在 macOS 15 上改成了按需下载的资源),也不一定列在系统名单里
    /// (macOS 27 装着 Iowan 却不列出来),所以名单里没有时值得核对一次。
    static let namesComingWithMacOS: Set<String> = Set(
        [Font.Weight.ultraLight, .thin, .light, .regular, .medium, .semibold].map(PlayerTextFont.pingFangPostScriptName(for:))
            + [Self.georgia, .palatino, .charter, .iowan].compactMap(\.macPostScriptName)
    )
}

extension LyricsTypeface {
    @MainActor
    func textWidth(_ text: String, size: CGFloat, weight: Font.Weight) -> CGFloat {
        let attributed = NSMutableAttributedString(string: "")
        for run in LyricsFontLanguage.runs(in: text) {
            attributed.append(NSAttributedString(string: run.text, attributes: [
                .font: resolved(for: run.language).nsFont(size: size, weight: weight)
            ]))
        }
        return ceil(attributed.size().width)
    }
    /// 和 `font(size:weight:)` 画出来的同一种字体,给要先用 AppKit 量宽度的地方(歌词岛按字宽定外形)。
    /// 要半粗以上时在家族里换粗的那一面;家族里没有(娃娃体、魏碑、Party LET 这类只有一档的)时
    /// `NSFontManager` 原样返回这一面,不会退回系统字体。
    @MainActor
    func nsFont(size: CGFloat, weight: Font.Weight) -> NSFont {
        let weight = weightSelection.resolve(weight)
        let system = NSFont.systemFont(ofSize: size, weight: Self.appKitWeight(weight))
        guard !drawsSystemFont, family.isOnThisMac(weight: weight) else { return system }
        let isBold = [Font.Weight.semibold, .bold, .heavy, .black].contains(weight)
        switch family {
        case .builtin(.system):
            return system
        case .builtin(.pingFang):
            return NSFont(name: PlayerTextFont.pingFangPostScriptName(for: weight), size: size) ?? system
        case .builtin(.serif), .builtin(.rounded):
            let design: NSFontDescriptor.SystemDesign = family == .builtin(.serif) ? .serif : .rounded
            return system.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? system
        case let .builtin(builtin):
            guard let name = builtin.macPostScriptName else { return system }
            return Self.named(name, size: size, bold: isBold && !builtin.ignoresWeight) ?? system
        case let .imported(postScriptName):
            if let ctFont = ImportedFontDescriptorStore.shared.ctFont(
                for: postScriptName,
                size: size,
                targetWeight: PlayerTextFont.coreTextWeight(for: weight)
            ) {
                return ctFont as NSFont
            }
            return system
        }
    }

    @MainActor
    private static func named(_ name: String, size: CGFloat, bold: Bool) -> NSFont? {
        guard let base = NSFont(name: name, size: size) else { return nil }
        return bold ? NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask) : base
    }

    private static func appKitWeight(_ weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }
}
#endif
