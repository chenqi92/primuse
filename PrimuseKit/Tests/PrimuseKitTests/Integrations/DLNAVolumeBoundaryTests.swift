import Testing
import PrimuseKit

struct DLNAVolumeBoundaryTests {
    private func range(_ low: Int, _ high: Int) throws -> DLNAVolumeRange {
        let xml = """
        <stateVariable><name>Volume</name><allowedValueRange>
        <minimum>\(low)</minimum><maximum>\(high)</maximum>
        </allowedValueRange></stateVariable>
        """
        return try #require(DLNAVolumeRange(serviceDescription: xml))
    }

    @Test func nonFiniteSliderValuesUseTheEndpoints() throws {
        let scale = try range(4, 34)
        #expect(scale.value(at: .nan) == 4)
        #expect(scale.value(at: -.infinity) == 4)
        #expect(scale.value(at: .infinity) == 34)
        #expect(scale.value(at: 0.35) == 15)
    }

    @Test func largeRangesStayMonotonicAndWithinBounds() throws {
        let wide = try range(0, .max)
        let steps: [Float] = [0, .leastNonzeroMagnitude, 0.1, 0.5, 0.999, Float(1).nextDown, 1]
        let values = steps.map { wide.value(at: $0) }
        #expect(values == values.sorted())
        #expect(values.last == Int.max)
        #expect(values[values.count - 2] < Int.max)
        #expect(wide.level(of: .max) == 1)
        let shifted = try range(Int.max - 30, Int.max)
        #expect(shifted.value(at: 0.5) == Int.max - 15)
        let justAboveFloatPrecision = try range(0, 16_777_217)
        #expect(justAboveFloatPrecision.value(at: 0.5) == 8_388_609)
    }
}
