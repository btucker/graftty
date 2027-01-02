import Foundation

/// How Chat names a time that is still to come, and waits for it.
enum ConversationTime {
    static func name(_ date: Date, now: Date = Date()) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return isToday(date, now) ? time : "\(date.formatted(.dateTime.month().day())) at \(time)"
    }

    static func phrase(_ date: Date, now: Date = Date()) -> String { (isToday(date, now) ? "at " : "on ") + name(date, now: now) }

    static func wait(until date: Date) async {
        // In steps, because a sleep until a far date overflows.
        while date > Date(), !Task.isCancelled { try? await Task.sleep(for: .seconds(min(date.timeIntervalSinceNow, 3_600))) }
    }

    private static func isToday(_ date: Date, _ now: Date) -> Bool { Calendar.current.isDate(date, inSameDayAs: now) }
}
