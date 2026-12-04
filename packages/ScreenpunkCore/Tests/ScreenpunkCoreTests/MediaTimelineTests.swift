import Foundation
import XCTest
@testable import ScreenpunkCore

final class MediaTimelineTests: XCTestCase {
    func testCoverageClipsAndPreservesGaps() throws {
        func interval(_ start: Double, _ end: Double) throws -> MediaUTCInterval {
            try XCTUnwrap(MediaUTCInterval(start: Date(timeIntervalSince1970: start),
                                           end: Date(timeIntervalSince1970: end)))
        }
        let left = try interval(10, 20)
        let right = try interval(30, 35)
        let coverage = try MediaTimeline.coverage([interval(30, 40), interval(18, 20), interval(5, 18)],
                                                  within: interval(10, 35))
        XCTAssertEqual(coverage, [left, right])
        XCTAssertFalse(left.contains(left.end))
        XCTAssertTrue(right.contains(right.start))
    }

    func testDetroitDSTDaysUseActualHours() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Detroit"))
        let iso = ISO8601DateFormatter()
        let spring = try XCTUnwrap(iso.date(from: "2026-03-08T12:00:00Z"))
        let fall = try XCTUnwrap(iso.date(from: "2026-11-01T12:00:00Z"))
        let springDay = try XCTUnwrap(MediaTimeline.day(containing: spring, in: zone))
        let fallDay = try XCTUnwrap(MediaTimeline.day(containing: fall, in: zone))
        XCTAssertEqual(MediaTimeline.hours(in: springDay, zone: zone).count, 23)
        let fallHours = MediaTimeline.hours(in: fallDay, zone: zone)
        XCTAssertEqual(fallHours.count, 25)
        XCTAssertEqual(fallHours[1].start, iso.date(from: "2026-11-01T05:00:00Z"))
        XCTAssertEqual(fallHours[2].start, iso.date(from: "2026-11-01T06:00:00Z"))
    }

    func testRejectsReversedIntervalWhenDecoding() {
        XCTAssertThrowsError(try JSONDecoder().decode(MediaUTCInterval.self, from: Data(#"{"start":2,"end":1}"#.utf8)))
    }
}
