import Foundation

/// How far back this Mac archives its own conversations. Each Mac keeps its own setting.
/// There is deliberately no "everything" option: one year is the hard ceiling.
public enum HistoryRange: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case week
    case month
    case quarter
    case halfYear
    case year

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .week: return "最近 7 天"
        case .month: return "最近 1 个月"
        case .quarter: return "最近 3 个月"
        case .halfYear: return "最近 6 个月"
        case .year: return "最近 1 年"
        }
    }

    public var detail: String {
        switch self {
        case .week: return "按本地日历从扫描时刻往前推 7 天"
        case .month: return "默认。按本地日历从扫描时刻往前推 1 个月"
        case .quarter: return "按本地日历从扫描时刻往前推 3 个月"
        case .halfYear: return "按本地日历从扫描时刻往前推 6 个月"
        case .year: return "上限。按本地日历从扫描时刻往前推 1 年"
        }
    }

    /// Calendar arithmetic, so "1 month" from 31 March is 28/29 February rather than a fixed 30 days.
    /// Never nil: the widest range is still bounded by one year.
    public func earliestDate(at now: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .week: return calendar.date(byAdding: .day, value: -7, to: now) ?? now
        case .month: return calendar.date(byAdding: .month, value: -1, to: now) ?? now
        case .quarter: return calendar.date(byAdding: .month, value: -3, to: now) ?? now
        case .halfYear: return calendar.date(byAdding: .month, value: -6, to: now) ?? now
        case .year: return calendar.date(byAdding: .year, value: -1, to: now) ?? now
        }
    }

    /// Decodes persisted or hand-edited values defensively. Anything unknown or no longer offered
    /// (for example the retired "all") falls back to the default instead of widening the range.
    public static func safe(rawValue: String?) -> HistoryRange {
        guard let rawValue, let range = HistoryRange(rawValue: rawValue) else { return .month }
        return range
    }
}

/// Pure range rules shared by the importer, the UI and the self-check harness.
public enum HistoryRangePolicy {
    /// An event is admitted only when its time is known and not before the boundary.
    /// The boundary itself counts as inside. Unknown time is never admitted.
    public static func includes(eventDate: Date?, range: HistoryRange, earliest: Date) -> Bool {
        guard let eventDate else { return false }
        return eventDate >= earliest
    }

    public struct Decision: Sendable, Hashable {
        public var included: Bool
        public var skippedUnknownTime: Bool
    }

    public static func decide(eventDate: Date?, range: HistoryRange, earliest: Date) -> Decision {
        if eventDate == nil {
            return Decision(included: false, skippedUnknownTime: true)
        }
        return Decision(included: includes(eventDate: eventDate, range: range, earliest: earliest), skippedUnknownTime: false)
    }

    /// The effective boundary for a scan. `range` has already been sanitised, so this is never nil.
    public static func boundary(range: HistoryRange, now: Date = Date(), calendar: Calendar = .current) -> Date {
        range.earliestDate(at: now, calendar: calendar)
    }
}
