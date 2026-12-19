import Foundation

/// 同一版本的不同构建可能对应完全不同的 TestFlight 说明。
struct BuildReleaseNotes: Decodable, Sendable {
    struct Entry: Decodable, Equatable, Sendable {
        let title: String
        let body: String
    }

    let version: String
    let build: String
    let platform: String
    let date: String
    let locales: [String: [Entry]]
    private let history: [BuildReleaseNotes]?

    var displayVersion: String { "\(version) (\(build))" }

    /// 商店卡片可能指向未安装的新版本，这时历史里也保留当前包。
    func releases(includingCurrent: Bool) -> [Self] {
        var result = includingCurrent ? [self] : []
        guard var upperBound = Int(build) else { return result }
        for prior in history ?? [] {
            guard prior.platform == platform, let number = Int(prior.build),
                  number > 0, number < upperBound else { continue }
            result.append(prior)
            upperBound = number
        }
        return result
    }

    static let current: BuildReleaseNotes? = {
        guard let url = Bundle.main.url(forResource: "PrimuseReleaseNotes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let notes = try? JSONDecoder().decode(Self.self, from: data),
              notes.matches(version: Bundle.main.appVersion, build: Bundle.main.appBuildNumber) else { return nil }
        return notes
    }()

    func matches(version: String, build: String) -> Bool {
        #if os(macOS)
        let target = "MAC_OS"
        #elseif os(tvOS)
        let target = "TV_OS"
        #else
        let target = "IOS"
        #endif
        return self.version == version && self.build == build && platform == target
    }

    func entries(preferences: [String] = Bundle.main.preferredLocalizations) -> [Entry] {
        let languages = ["en"] + locales.keys.filter { $0 != "en" }.sorted()
        let selected = Bundle.preferredLocalizations(from: languages, forPreferences: preferences).first ?? "en"
        return locales[selected] ?? locales["en"] ?? []
    }

    var formattedDate: String? {
        // 日期不包含时区，按当地日历日解释，避免美洲用户看到前一天。
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let value = Calendar(identifier: .gregorian).date(from:
            DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        return value?.formatted(date: .abbreviated, time: .omitted)
    }

    /// 商店导出的每项由「• 标题」和正文组成。其他纯文本保留原有分行。
    static func storeEntries(_ text: String?) -> [Entry] {
        let lines = (text ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var entries = [Entry]()
        var inBullet = false
        for line in lines {
            if ["• ", "- ", "· ", "* "].contains(where: line.hasPrefix) {
                entries.append(Entry(title: String(line.dropFirst(2)), body: ""))
                inBullet = true
            } else if inBullet, let last = entries.popLast() {
                let body = last.body.isEmpty ? line : last.body + "\n" + line
                entries.append(Entry(title: last.title, body: body))
            } else {
                entries.append(Entry(title: line, body: ""))
            }
        }
        return entries
    }
}
