#if os(tvOS)
import Foundation
import PrimuseKit

enum TVSpeakerKind: String, Codable, Sendable, CaseIterable {
    case receiver, amplifier, bar, cinema, wireless, bookshelf, floor, television, custom

    var title: String {
        switch self {
        case .receiver: PMString("ext.tv.speaker.receiver")
        case .amplifier: PMString("ext.tv.speaker.amplifier")
        case .bar: PMString("ext.tv.speaker.bar")
        case .cinema: PMString("ext.tv.speaker.cinema")
        case .wireless: PMString("ext.tv.speaker.wireless")
        case .bookshelf: PMString("ext.tv.speaker.bookshelf")
        case .floor: PMString("ext.tv.speaker.floor")
        case .television: PMString("ext.tv.speaker.tv")
        case .custom: PMString("eq.preset.custom")
        }
    }

    var icon: String {
        switch self {
        case .receiver, .amplifier: "hifireceiver"
        case .bar: "rectangle.bottomthird.inset.filled"
        case .cinema: "tv.and.hifispeaker.fill"
        case .wireless: "hifispeaker.fill"
        case .television: "tv"
        case .bookshelf, .floor, .custom: "hifispeaker.2.fill"
        }
    }

    // Optional listening preferences for a class of speakers. A receiver cannot identify
    // the speakers wired to it. Never apply one of these curves just by choosing a model.
    var listeningPreset: EQPreset? {
        let gains: [Float]
        switch self {
        case .receiver, .cinema: gains = [0, 1, 0, -1, -0.5, 0, 1, 1, 0, 0]
        case .amplifier, .floor: gains = [0, 0, -1, -0.5, 0, 0, 0, 0, -0.5, -1]
        case .bar: gains = [-2, -1, 0, -1, 0, 1, 2, 1, 0, 0]
        case .wireless: gains = [-2, -1, -1, -0.5, 0, 0, 1, 0.5, 0, 0]
        case .bookshelf: gains = [-2, 0, 0.5, 0, 0, 0, 0, 0, -0.5, -1]
        case .television: gains = [-4, -3, -1, -1, 0, 1, 2, 1.5, 0, 0]
        case .custom: return nil
        }
        return EQPreset(id: "tv.speaker.\(rawValue)", name: title, bands: gains, isBuiltIn: true)
    }
}

struct TVSpeakerModel: Identifiable, Hashable, Sendable {
    let id: String
    let brand: String
    let model: String
    let kind: TVSpeakerKind
    let alias: String

    var name: String { brand.isEmpty ? model : "\(brand) \(model)" }
    var icon: String { brand == "Apple" ? "homepod.fill" : kind.icon }

    static func personal(_ value: String) -> Self? {
        let name = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !name.isEmpty, name.count <= 64, !TVSpeakerCatalog.fold(name).isEmpty else { return nil }
        return Self(id: "user." + name.lowercased(), brand: "", model: name, kind: .custom, alias: "")
    }
}

enum TVSpeakerCatalog {
    private struct IndexEntry {
        let model: TVSpeakerModel
        let terms: [String]

        init(_ item: TVSpeakerModel, aliases: [String]) {
            model = item
            var names = [item.model, item.alias].map(fold).filter { !$0.isEmpty }
            if let suffix = item.model.split(separator: "-", maxSplits: 1).dropFirst().first {
                names.append(fold(String(suffix)))
            }
            if let number = item.model.firstIndex(where: \.isNumber) {
                names.append(fold(String(item.model[number...])))
            }
            let brands = ([item.brand] + aliases).map(fold)
            let types = [fold(item.kind.title)] + (data.keywords[item.kind.rawValue] ?? []).map(fold)
            terms = names + types + brands.flatMap { brand in
                (names + types).map { brand + $0 }
            }
        }

        func rank(_ words: [String]) -> Int? {
            guard !words.isEmpty else { return 0 }
            let joined = words.joined()
            if terms.contains(joined) { return 0 }
            if terms.contains(where: { $0.hasPrefix(joined) }) { return 1 }
            if terms.contains(where: { $0.contains(joined) }) { return 2 }
            return words.allSatisfy { word in terms.contains { $0.contains(word) } } ? 3 : nil
        }
    }

    fileprivate static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX")).filter { $0.isLetter || $0.isNumber }
    }

    static let brands = data.brands.map(\.brand)
    private static let aliasesByBrand = Dictionary(uniqueKeysWithValues: data.brands.map { ($0.brand, $0.aliases) })
    static let models: [TVSpeakerModel] = data.brands.flatMap { group in
        group.families.flatMap { family in
            family.models.map { code in
                TVSpeakerModel(id: fold(group.brand) + "." + fold(code), brand: group.brand,
                               model: code, kind: family.kind, alias: group.names[code] ?? "")
            }
        }
    }
    static let generic = TVSpeakerKind.allCases.filter { $0 != .custom }.map {
        TVSpeakerModel(id: "type." + $0.rawValue, brand: "", model: $0.title, kind: $0, alias: "")
    }
    static let byID = Dictionary(uniqueKeysWithValues: (models + generic).map { ($0.id, $0) })
    static let counts = Dictionary(grouping: models, by: \.brand).mapValues(\.count)

    static func brandTitle(_ brand: String, language: String) -> String {
        guard language.hasPrefix("zh"), let aliases = aliasesByBrand[brand] else { return brand }
        let chinese = aliases.filter { $0.first?.isASCII == false }
        guard let label = language.contains("Hant") ? chinese.last : chinese.first else { return brand }
        return label + "  " + brand
    }

    // Keep the first page useful with the remote before a brand or search is chosen.
    private static let browseIndex: [IndexEntry] = {
        var seen = Set<String>()
        var first: [IndexEntry] = []
        var remaining: [IndexEntry] = []
        for entry in index {
            if seen.insert(entry.model.brand).inserted { first.append(entry) }
            else { remaining.append(entry) }
        }
        return first + remaining
    }()

    static func search(_ query: String, brand: String? = nil, saved: [TVSpeakerModel] = []) -> [TVSpeakerModel] {
        let words = query.prefix(100).split(whereSeparator: \.isWhitespace).map { fold(String($0)) }.filter { !$0.isEmpty }
        let personal = saved.filter { $0.kind == .custom }.map { IndexEntry($0, aliases: []) }
        let remembered = Set(saved.map(\.id))
        var buckets = Array(repeating: [TVSpeakerModel](), count: 8)
        let catalog = words.isEmpty && brand == nil ? browseIndex : index
        for entry in personal + catalog where brand == nil || entry.model.brand == brand {
            guard let rank = entry.rank(words) else { continue }
            let bucket = rank * 2 + (remembered.contains(entry.model.id) ? 0 : 1)
            buckets[bucket].append(entry.model)
        }
        return buckets.flatMap { $0 }
    }

    private struct Catalog: Decodable {
        let keywords: [String: [String]]
        let brands: [Group]
    }

    private struct Group: Decodable {
        struct Family: Decodable {
            let kind: TVSpeakerKind
            let models: [String]
        }
        let brand: String
        let aliases: [String]
        let families: [Family]
        let names: [String: String]
    }

    private static let data: Catalog = {
        guard let url = Bundle.main.url(forResource: "TVSpeakerCatalog", withExtension: "json"),
              let raw = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: raw) else {
            assertionFailure("TVSpeakerCatalog.json is missing or invalid")
            return Catalog(keywords: [:], brands: [])
        }
        return catalog
    }()

    // Restoring an audio route at launch only needs byID. Build search terms when browsing.
    private static let index = models.map {
        IndexEntry($0, aliases: aliasesByBrand[$0.brand] ?? [])
    }
}
#endif
