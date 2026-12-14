import Foundation

public struct TVSoundProfile: Codable, Equatable, Sendable {
    public var enabled = false
    public var graphic = EQPreset.flat
    public var custom = EQPreset.custom(bands: EQPreset.flat.bands)
    public var usesPEQ = false
    public var filters = [PEQFilter(kind: .peak, frequency: 1_000, gain: 0, q: 1)]
    public var trimDB: Double = 0
    public var compressor = false
    public var threshold: Double = -18
    public var limiter = true

    public var overlaysGraphic: Bool?
    public var importedPreamp: Double?
    public var toneGains: [Double]?
    public var adaptiveSibilance: Bool?

    public init() {}

    public var isValid: Bool {
        graphic.parametric == nil && graphic.isValid && custom.parametric == nil && custom.isValid
            && ParametricEQ(preamp: importedPreamp ?? 0, filters: filters).isValid && (-12...0).contains(trimDB)
            && (-36 ... -3).contains(threshold) && validTones
    }

    private var validTones: Bool {
        guard let toneGains else { return true }
        return toneGains.count == TVTone.allCases.count
            && TVTone.allCases.allSatisfy { $0.range.contains(toneGains[$0.rawValue]) }
    }

    public var preset: EQPreset {
        usesPEQ ? EQPreset(id: "tv.peq", name: "PEQ", bands: [], parametric: .init(preamp: importedPreamp ?? 0, filters: filters)) : graphic
    }

    public mutating func select(_ preset: EQPreset) {
        guard preset.isValid, preset.parametric == nil else { return }
        graphic = preset
        usesPEQ = false
        overlaysGraphic = nil
        toneGains = nil
        adaptiveSibilance = nil
        enabled = true
    }

    public mutating func setBand(_ index: Int, gain: Float) {
        guard graphic.bands.indices.contains(index), gain.isFinite else { return }
        var bands = graphic.bands
        bands[index] = min(PrimuseConstants.eqMaxGain, max(PrimuseConstants.eqMinGain, gain))
        custom = .custom(bands: bands)
        graphic = custom
        usesPEQ = false
        overlaysGraphic = nil
        enabled = true
    }

    public var stacked: Bool { usesPEQ && overlaysGraphic == true }
    private var hasStaticTone: Bool {
        TVTone.allCases.contains { self[$0] != 0 && ($0 != .sibilance || adaptiveSibilance != true) }
    }

    /// Starting from a graphic preset must not re-enable edits from a previously selected PEQ.
    public mutating func startOverlay() {
        guard !usesPEQ else { return }
        filters = [PEQFilter(kind: .peak, frequency: 1_000, gain: 0, q: 1)]
        importedPreamp = nil
        overlaysGraphic = true
        usesPEQ = true
    }

    public mutating func replacePEQ(_ eq: ParametricEQ) {
        guard eq.isValid else { return }
        if !usesPEQ { startOverlay() }
        filters = eq.filters
        importedPreamp = eq.preamp
        enabled = true
    }

    public subscript(tone: TVTone) -> Double {
        get {
            guard let toneGains, toneGains.indices.contains(tone.rawValue) else { return 0 }
            return toneGains[tone.rawValue]
        }
        set {
            guard tone.range.contains(newValue) else { return }
            if toneGains?.count != TVTone.allCases.count { toneGains = Array(repeating: 0, count: TVTone.allCases.count) }
            toneGains?[tone.rawValue] = newValue
        }
    }

    public var dynamicReductionDB: Double { adaptiveSibilance == true ? self[.sibilance] : 0 }

    /// This is the static EQ transfer function, excluding trim, headroom and signal-dependent effects.
    public func coefficients(sampleRate: Double) -> [EQBiquad]? {
        guard isValid, sampleRate.isFinite, sampleRate >= 8_000 else { return nil }
        var result: [EQBiquad] = []
        if !usesPEQ || stacked {
            result = EQRenderConfiguration.graphicFilters(bands: graphic.bands, sampleRate: sampleRate)
        }
        if usesPEQ {
            for filter in filters where filter.enabled {
                if stacked && filter.gain == 0 { continue }
                guard filter.frequency < sampleRate / 2 else { return nil }
                if filter.gain != 0 { result.append(EQBiquad(filter: filter, sampleRate: sampleRate)) }
            }
        }
        for tone in TVTone.allCases where self[tone] != 0 {
            if tone == .sibilance && adaptiveSibilance == true { continue }
            let filter = tone.filter(amount: self[tone])
            if filter.frequency < sampleRate / 2 { result.append(EQBiquad(filter: filter, sampleRate: sampleRate)) }
        }
        return result
    }

    public func renderConfiguration(sampleRate: Double) -> EQRenderConfiguration? {
        guard enabled else { return .flat }
        guard isValid else { return nil }
        // A neutral overlay must keep the original graphic preset's gain, including its headroom.
        let neutral = stacked && (importedPreamp ?? 0) == 0 && !filters.contains { $0.enabled && $0.gain != 0 }
        if (!stacked || neutral) && !hasStaticTone {
            guard var config = EQRenderConfiguration.make(preset: neutral ? graphic : preset,
                                                          sampleRate: sampleRate, enabled: true) else { return nil }
            config.preampDB += trimDB
            return config
        }
        guard let sections = coefficients(sampleRate: sampleRate) else { return nil }
        let peak = EQRenderConfiguration.peakGainDB(filters: sections, sampleRate: sampleRate)
        let headroom = peak > 0.05 ? -peak - 1 : 0
        let preamp = min(headroom, usesPEQ ? importedPreamp ?? 0 : 0)
        return EQRenderConfiguration(filters: sections, preampDB: preamp + trimDB)
    }

    /// Match estimated power for equal energy per octave. Only attenuate the louder side.
    public func audition(sampleRate: Double, against other: Self?) -> EQRenderConfiguration? {
        guard var config = renderConfiguration(sampleRate: sampleRate) else { return nil }
        guard let other, let reference = other.renderConfiguration(sampleRate: sampleRate) else { return config }
        func level(_ value: EQRenderConfiguration) -> Double {
            let upper = min(16_000, sampleRate * 0.49)
            var sum = 0.0
            for i in 0..<128 {
                let hz = 40 * pow(upper / 40, Double(i) / 127)
                let db = value.filters.reduce(0) { $0 + $1.gainDB(frequency: hz, sampleRate: sampleRate) }
                sum += pow(10, db / 10)
            }
            return 10 * log10(max(1e-30, sum / 128)) + value.preampDB
        }
        config.preampDB += min(0, level(reference) - level(config))
        return config
    }
}

public enum TVTone: Int, CaseIterable, Sendable {
    case depth, bass, body, clarity, sibilance, softness, air

    public var range: ClosedRange<Double> { self == .sibilance ? 0...6 : -6...6 }

    public var title: String {
        switch self {
        case .depth: PMString("ext.tv.tune.depth")
        case .bass: PMString("ext.tv.tune.bass")
        case .body: PMString("ext.tv.tune.body")
        case .clarity: PMString("ext.tv.tune.clarity")
        case .sibilance: PMString("ext.tv.tune.sibilance")
        case .softness: PMString("ext.tv.tune.softness")
        case .air: PMString("ext.tv.tune.air")
        }
    }

    func filter(amount: Double) -> PEQFilter {
        switch self {
        case .depth: .init(kind: .lowShelf, frequency: 45, gain: amount, q: 0.7)
        case .bass: .init(kind: .peak, frequency: 95, gain: amount, q: 0.9)
        case .body: .init(kind: .peak, frequency: 280, gain: amount, q: 0.85)
        case .clarity: .init(kind: .peak, frequency: 2_500, gain: amount, q: 0.9)
        case .sibilance: .init(kind: .peak, frequency: 6_500, gain: -amount, q: 2.2)
        case .softness: .init(kind: .highShelf, frequency: 5_000, gain: -amount, q: 0.7)
        case .air: .init(kind: .highShelf, frequency: 12_500, gain: amount, q: 0.7)
        }
    }
}
