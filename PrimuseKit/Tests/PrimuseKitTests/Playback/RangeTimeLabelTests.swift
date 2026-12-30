import Testing
@testable import PrimuseKit

struct RangeTimeLabelTests {
    @Test func draggingRoundsAcrossHoursWithoutRoundingWholeSecondMode() {
        #expect(SongPlaybackRangePolicy.timeLabel(3599.96) == "59:59")
        #expect(SongPlaybackRangePolicy.timeLabel(3599.96, showsTenths: true) == "1:00:00")
        #expect(SongPlaybackRangePolicy.timeLabel(60.25, showsTenths: true) == "1:00.3")
        #expect(SongPlaybackRangePolicy.timeLabel(0.05, showsTenths: true) == "0:00.1")
    }

    @Test func malformedAndVeryLargeDurationsCannotOverflow() {
        for value in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude] {
            #expect(SongPlaybackRangePolicy.timeLabel(value, showsTenths: true) == "0:00")
        }
        #expect(SongPlaybackRangePolicy.timeLabel(4_294_967_296 * 3600.0) == "4294967296:00:00")
        #expect(SongPlaybackRangePolicy.timeLabel(3_600_000_000_000_000_000.0, showsTenths: true)
                == "1000000000000000:00:00")
    }
}
