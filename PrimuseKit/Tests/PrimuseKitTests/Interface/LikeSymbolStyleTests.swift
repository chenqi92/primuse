import Foundation
import Testing
@testable import PrimuseKit

@Suite("Like symbol style")
struct LikeSymbolStyleTests {
    @Test("Heart is the default and unknown stored values fall back to it")
    func defaultStyle() {
        #expect(LikeSymbolStyle.defaultValue == .heart)
        #expect(LikeSymbolStyle(storedValue: nil) == .heart)
        #expect(LikeSymbolStyle(storedValue: "") == .heart)
        #expect(LikeSymbolStyle(storedValue: "diamond") == .heart)
        #expect(LikeSymbolStyle(storedValue: "heart") == .heart)
        #expect(LikeSymbolStyle(storedValue: "star") == .star)
    }

    @Test("Heart keeps the symbols the app drew before the setting existed")
    func heartSymbols() {
        let style = LikeSymbolStyle.heart
        #expect(style.symbol(isLiked: true) == "heart.fill")
        #expect(style.symbol(isLiked: false) == "heart")
        #expect(style.toggleSymbol(isLiked: true) == "heart.slash")
        #expect(style.toggleSymbol(isLiked: false) == "heart")
        #expect(style.filled == "heart.fill")
        #expect(style.outline == "heart")
        #expect(style.slash == "heart.slash")
        #expect(style.square == "heart.square")
        #expect(style.circle == "heart.circle")
    }

    @Test("Star swaps every variant for the same star variant")
    func starSymbols() {
        let style = LikeSymbolStyle.star
        #expect(style.symbol(isLiked: true) == "star.fill")
        #expect(style.symbol(isLiked: false) == "star")
        #expect(style.toggleSymbol(isLiked: true) == "star.slash")
        #expect(style.toggleSymbol(isLiked: false) == "star")
        #expect(style.square == "star.square")
        #expect(style.circle == "star.circle")
    }

    @Test("The preference key carries no dots and has a title for every style")
    func preferenceKey() {
        #expect(LikeSymbolStyle.preferenceKeys == [LikeSymbolStyle.storageKey])
        #expect(!LikeSymbolStyle.storageKey.contains("."))
        #expect(LikeSymbolStyle.allCases.map(\.titleKey) == ["like_symbol_style_heart", "like_symbol_style_star"])
    }

    @MainActor
    @Test("The preference follows writes to the stored setting")
    func preferenceFollowsDefaults() throws {
        let suite = "LikeSymbolStyleTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let preference = LikeSymbolPreference(defaults: defaults)
        #expect(preference.style == .heart)

        // 设置页、iCloud、设置备份写的都是这个键:不用另外通知,这里当场跟上。
        defaults.set(LikeSymbolStyle.star.rawValue, forKey: LikeSymbolStyle.storageKey)
        #expect(preference.style == .star)

        defaults.set("unknown", forKey: LikeSymbolStyle.storageKey)
        #expect(preference.style == .heart)

        defaults.set(LikeSymbolStyle.star.rawValue, forKey: LikeSymbolStyle.storageKey)
        defaults.removeObject(forKey: LikeSymbolStyle.storageKey)
        #expect(preference.style == .heart)
    }

    @MainActor
    @Test("A preference created after the setting was saved starts from it")
    func preferenceStartsFromStoredValue() throws {
        let suite = "LikeSymbolStyleTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(LikeSymbolStyle.star.rawValue, forKey: LikeSymbolStyle.storageKey)

        let preference = LikeSymbolPreference(defaults: defaults)
        #expect(preference.style == .star)
    }
}
