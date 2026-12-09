import Foundation

public func parseMinutes(_ hhmm: String) -> Int? {
    let parts = hhmm.split(separator: ":")
    guard parts.count == 2,
          let hour = Int(parts[0]),
          let minute = Int(parts[1]),
          (0...23).contains(hour),
          (0...59).contains(minute) else {
        return nil
    }
    return hour * 60 + minute
}

public func parseWeekday(_ token: String) -> Int? {
    switch token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "sun", "sunday": return 1
    case "mon", "monday": return 2
    case "tue", "tuesday": return 3
    case "wed", "wednesday": return 4
    case "thu", "thursday": return 5
    case "fri", "friday": return 6
    case "sat", "saturday": return 7
    default: return nil
    }
}

public func parseDateKey(_ yyyyMMdd: String) -> Int? {
    let trimmed = yyyyMMdd.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = trimmed.split(separator: "-")
    guard parts.count == 3,
          parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
          let year = Int(parts[0]),
          let month = Int(parts[1]),
          let day = Int(parts[2]),
          (1...12).contains(month),
          (1...31).contains(day) else {
        return nil
    }
    return year * 10000 + month * 100 + day
}

private func dateMatchesBounds(_ dateKey: Int, window: TimeWindow) -> Bool {
    if let startDateStr = window.startDate, !startDateStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        guard let startKey = parseDateKey(startDateStr), dateKey >= startKey else { return false }
    }
    if let endDateStr = window.endDate, !endDateStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        guard let endKey = parseDateKey(endDateStr), dateKey <= endKey else { return false }
    }
    return true
}

public func matchesWindow(
    _ window: TimeWindow,
    weekday: Int,
    currentMinutes: Int,
    dateKey: Int? = nil,
    prevDateKey: Int? = nil
) -> Bool {
    guard let start = parseMinutes(window.start),
          let end = parseMinutes(window.end) else { return false }

    let allowedDays: Set<Int>?
    if let days = window.days, !days.isEmpty {
        allowedDays = Set(days.compactMap(parseWeekday))
    } else {
        allowedDays = nil
    }

    let prevWeekday = weekday == 1 ? 7 : weekday - 1
    let todayDateOK = dateKey.map { dateMatchesBounds($0, window: window) } ?? true
    let prevDateOK = prevDateKey.map { dateMatchesBounds($0, window: window) } ?? todayDateOK

    if start == end {
        return todayDateOK && (allowedDays?.contains(weekday) ?? true)
    } else if start < end {
        let dayOK = allowedDays?.contains(weekday) ?? true
        return todayDateOK && dayOK && currentMinutes >= start && currentMinutes < end
    } else {
        // Overnight range, e.g. 23:00 -> 08:00
        if currentMinutes >= start {
            return todayDateOK && (allowedDays?.contains(weekday) ?? true)
        }
        if currentMinutes < end {
            return prevDateOK && (allowedDays?.contains(prevWeekday) ?? true)
        }
        return false
    }
}

public func isWithinBlockedSchedule(
    alwaysBlock: Bool,
    allowedWindows: [TimeWindow]?,
    blockedWindows: [TimeWindow]?,
    now: Date = Date()
) -> Bool {
    if alwaysBlock { return true }

    let cal = Calendar.current
    let comps = cal.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: now)
    guard let year = comps.year,
          let month = comps.month,
          let day = comps.day,
          let weekday = comps.weekday,
          let hour = comps.hour,
          let minute = comps.minute else { return false }
    let currentMinutes = hour * 60 + minute
    let dateKey = year * 10000 + month * 100 + day

    let prevDateKey: Int?
    if let prevDate = cal.date(byAdding: .day, value: -1, to: now) {
        let pComps = cal.dateComponents([.year, .month, .day], from: prevDate)
        if let py = pComps.year, let pm = pComps.month, let pd = pComps.day {
            prevDateKey = py * 10000 + pm * 100 + pd
        } else {
            prevDateKey = nil
        }
    } else {
        prevDateKey = nil
    }

    // Whitelist mode takes precedence if configured
    if let allowed = allowedWindows, !allowed.isEmpty {
        let isAllowed = allowed.contains {
            matchesWindow($0, weekday: weekday, currentMinutes: currentMinutes, dateKey: dateKey, prevDateKey: prevDateKey)
        }
        return !isAllowed
    }

    guard let blocked = blockedWindows, !blocked.isEmpty else { return false }
    return blocked.contains {
        matchesWindow($0, weekday: weekday, currentMinutes: currentMinutes, dateKey: dateKey, prevDateKey: prevDateKey)
    }
}
