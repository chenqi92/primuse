#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVSpeakerGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var radius: CGFloat = 28

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if opaque {
            content.background(TVColor.bgElev, in: shape)
        } else if #available(tvOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(TVColor.cardBorder, lineWidth: 1))
        }
    }
}

struct TVSpeakerPicker: View {
    @Environment(\.dismiss) private var dismiss
    let sound: TVSoundSettings
    @State var query = ""
    @State private var section: Section = .all
    @State private var kind: TVSpeakerKind?
    @FocusState private var focused: String?

    private enum Section: Hashable {
        case all, saved, generic, brand(String)
    }

    private struct Filter: Hashable {
        let section: Section
        let query: String
        let kind: TVSpeakerKind?
    }

    var body: some View {
        let saved = sound.savedSpeakers
        let results = results(saved)
        let savedIDs = Set(saved.map(\.id))
        ZStack {
            TVAmbientBackdrop(strength: 0.6)
            VStack(alignment: .leading, spacing: 30) {
                header.zIndex(1)
                HStack(alignment: .top, spacing: 38) {
                    brands(saved: saved.count).frame(width: 390).focusSection()
                    VStack(alignment: .leading, spacing: 8) {
                        search(first: results.first?.id).focusSection()
                        grid(results, savedIDs: savedIDs)
                            .id(Filter(section: section, query: query, kind: kind))
                            .focusSection()
                    }
                }
            }
            .padding(.horizontal, 70).padding(.vertical, 42)
            .foregroundStyle(TVColor.text)
        }
        .onChange(of: sound.outputID) { _, _ in dismiss() }
        .onExitCommand { dismiss() }
    }

    private func results(_ saved: [TVSpeakerModel]) -> [TVSpeakerModel] {
        let models: [TVSpeakerModel]
        switch section {
        case .saved: models = saved
        case .generic: models = TVSpeakerCatalog.generic
        case .brand(let brand): models = TVSpeakerCatalog.search(query, brand: brand, saved: saved)
        case .all: models = TVSpeakerCatalog.search(query, saved: saved)
        }
        guard let kind else { return models }
        return models.filter { $0.kind == kind }
    }

    private var header: some View {
        HStack(spacing: 24) {
            Text(PMString("ext.tv.speaker.title")).tvFont(.pageTitle)
            if !sound.outputName.isEmpty {
                Label(sound.outputName, systemImage: "speaker.wave.2")
                    .tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(1)
            }
            Spacer()
            if let speaker = sound.speaker {
                Text(speaker.name).tvFont(.cardTitle).lineLimit(1)
                TVPillButton(title: PMString("ext.tv.speaker.unassign"), systemImage: "arrow.uturn.backward") {
                    choose(nil)
                }
                .accessibilityIdentifier("tv.speaker.unassign")
            }
        }
        .frame(height: 76)
    }

    private func search(first: String?) -> some View {
        HStack(spacing: 24) {
            TVTextFieldBox {
                TextField(PMString("ext.tv.speaker.search"), text: Binding(get: { query }, set: { value in
                    query = String(value.prefix(64))
                    section = .all
                    kind = nil
                }))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { if let first { focused = first } }
                    .accessibilityIdentifier("tv.speaker.search")
            }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(Text("clear"))
                if let custom = TVSpeakerModel.personal(query), first != nil {
                    Button { choose(custom) } label: {
                        Label(PMString("eq.preset.custom"), systemImage: "plus").tvFont(.caption)
                    }
                    .accessibilityIdentifier("tv.speaker.custom")
                }
            }
            Menu {
                Button(String(localized: "search_chip_all")) { kind = nil }
                ForEach(TVSpeakerKind.allCases.filter { $0 != .custom && $0 != .television }, id: \.self) { option in
                    Button(option.title, systemImage: option.icon) {
                        if section == .saved || section == .generic { section = .all }
                        kind = option
                    }
                }
            } label: {
                Label(kind?.title ?? String(localized: "filter_by"), systemImage: "line.3.horizontal.decrease")
                    .tvFont(.caption).lineLimit(1)
            }
            .accessibilityIdentifier("tv.speaker.type")
        }
        .padding(.horizontal, 16)
    }

    private func brands(saved: Int) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 8) {
                if saved > 0 {
                    category(.saved, PMString("ext.tv.speaker.saved"), count: saved, icon: "bookmark.fill")
                }
                category(.generic, PMString("ext.tv.speaker.types"), count: nil, icon: "hifispeaker.2.fill")
                Divider().padding(.vertical, 10)
                category(.all, String(localized: "search_chip_all"), count: TVSpeakerCatalog.models.count)
                ForEach(TVSpeakerCatalog.brands, id: \.self) { brand in
                    category(.brand(brand), TVSpeakerCatalog.brandTitle(brand, language: Bundle.main.preferredLocalizations.first ?? "en"),
                             count: TVSpeakerCatalog.counts[brand])
                }
            }
            .padding(20)
        }
        .tvScrollEdgeFade()
        .modifier(TVSpeakerGlass())
    }

    private func category(_ item: Section, _ title: String, count: Int?, icon: String? = nil) -> some View {
        let selected = section == item
        return TVFocusButton(radius: 16, scale: 1.025, lift: 0, action: {
            query = ""
            kind = nil
            section = item
        }) { active in
            HStack(spacing: 14) {
                if let icon { Image(systemName: icon).font(.system(size: 25)) }
                Text(title).tvFont(.rowTitle).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                if let count {
                    Text(verbatim: "\(count)").tvFont(.caption).monospacedDigit()
                        .foregroundStyle(selected ? TVColor.onBrand : TVColor.textMuted)
                }
            }
            .foregroundStyle(selected ? TVColor.onBrand : TVColor.text)
            .padding(.horizontal, 20).frame(height: 64)
            .background(selected ? TVColor.brand : (active ? TVColor.surfaceStrong : .clear))
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func grid(_ models: [TVSpeakerModel], savedIDs: Set<String>) -> some View {
        let custom = TVSpeakerModel.personal(query)
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 2), spacing: 20) {
                if models.isEmpty, let custom, !savedIDs.contains(custom.id) {
                    TVFocusButton(radius: 22, scale: 1.025, lift: 0, action: { choose(custom) }) { active in
                        tile(icon: "plus", title: custom.name, detail: PMString("eq.preset.custom"),
                             focused: active, selected: false, saved: false)
                    }
                    .accessibilityIdentifier("tv.speaker.custom")
                }
                ForEach(models) { model in
                    let selected = sound.speaker?.id == model.id
                    TVFocusButton(radius: 22, scale: 1.025, lift: 0, action: { choose(model) },
                                  focusBinding: $focused, focusID: model.id) { active in
                        tile(icon: model.icon, title: model.name, detail: subtitle(model),
                             focused: active, selected: selected, saved: savedIDs.contains(model.id))
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("tv.speaker.\(model.id)")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 26)
            if models.isEmpty {
                Text("no_results").tvFont(.body).foregroundStyle(TVColor.textMuted)
                    .padding(.top, 76).frame(maxWidth: .infinity)
            }
        }
        .tvScrollEdgeFade()
    }

    private func subtitle(_ model: TVSpeakerModel) -> String {
        if model.brand.isEmpty && model.kind != .custom { return String(localized: "eq_preset") }
        return model.alias.isEmpty ? model.kind.title : model.kind.title + " · " + model.alias
    }

    private func tile(icon: String, title: String, detail: String,
                      focused: Bool, selected: Bool, saved: Bool) -> some View {
        HStack(spacing: 20) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(selected ? TVColor.onBrand : TVColor.text)
                .frame(width: 72, height: 72)
                .background(selected ? TVColor.brand : TVColor.surfaceStrong,
                            in: .rect(cornerRadius: 18))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).tvFont(.cardTitle).lineLimit(1).minimumScaleFactor(0.74)
                Text(detail).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            if saved {
                Image(systemName: selected ? "checkmark.circle.fill" : "bookmark.fill")
                    .font(.system(size: 26)).foregroundStyle(selected ? TVColor.brand : TVColor.textMuted)
            }
        }
        .padding(.horizontal, 24).frame(height: 126)
        .background(focused ? TVColor.surfaceStrong : TVColor.card, in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(TVColor.cardBorder, lineWidth: 1) }
    }

    private func choose(_ model: TVSpeakerModel?) {
        sound.selectSpeaker(model)
        dismiss()
    }
}
#endif
