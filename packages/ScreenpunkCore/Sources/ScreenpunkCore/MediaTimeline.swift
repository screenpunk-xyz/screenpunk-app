import Foundation

/// A half-open interval on a recording provider's wall-clock timeline.
public struct MediaUTCInterval: Codable, Equatable, Sendable {
    public let start: Date
    public let end: Date

    public init?(start: Date, end: Date) {
        guard start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite,
              start < end else { return nil }
        self.start = start
        self.end = end
    }

    private enum CodingKeys: String, CodingKey { case start, end }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let start = try values.decode(Date.self, forKey: .start)
        let end = try values.decode(Date.self, forKey: .end)
        guard let interval = Self(start: start, end: end) else {
            throw DecodingError.dataCorruptedError(forKey: .end, in: values,
                                                   debugDescription: "Expected a nonempty UTC interval.")
        }
        self = interval
    }

    public func contains(_ instant: Date) -> Bool { start <= instant && instant < end }

    public func intersection(_ other: Self) -> Self? {
        Self(start: max(start, other.start), end: min(end, other.end))
    }
}

public enum MediaTimeline {
    public static func coverage(_ intervals: [MediaUTCInterval], within window: MediaUTCInterval) -> [MediaUTCInterval] {
        let clipped = intervals.compactMap { $0.intersection(window) }.sorted { $0.start < $1.start }
        var merged: [MediaUTCInterval] = []
        for interval in clipped {
            if let last = merged.last, interval.start <= last.end,
               let union = MediaUTCInterval(start: last.start, end: max(last.end, interval.end)) {
                merged[merged.count - 1] = union
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    public static func day(containing instant: Date, in zone: TimeZone) -> MediaUTCInterval? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let interval = calendar.dateInterval(of: .day, for: instant) else { return nil }
        return .init(start: interval.start, end: interval.end)
    }

    /// Walks actual instants, so repeated local hours remain independently selectable.
    public static func hours(in day: MediaUTCInterval, zone: TimeZone) -> [MediaUTCInterval] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var result: [MediaUTCInterval] = []
        var cursor = day.start
        while cursor < day.end {
            guard let hour = calendar.dateInterval(of: .hour, for: cursor),
                  let clipped = MediaUTCInterval(start: cursor, end: min(hour.end, day.end)) else { break }
            result.append(clipped)
            cursor = clipped.end
        }
        return result
    }
}
