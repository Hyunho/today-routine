import Foundation

/// Identity helpers for hyunho-feeds completion-sync-v1 (`docs/completion-sync-v1.md`).
enum FeedsCompletionIdentity {
    /// Matches today page `calRid(e)`: `cal-` + sanitized today-cal `id`.
    static func calRid(todayCalEventID: String, fallbackCalendar: String = "", fallbackStart: String = "", fallbackTitle: String = "") -> String {
        var raw = todayCalEventID
        if raw.isEmpty {
            raw = [fallbackCalendar, fallbackStart, fallbackTitle].joined(separator: "|")
        }
        if raw.range(of: #"^[\w.:@+\-]{1,190}$"#, options: .regularExpression) == nil {
            let cleaned = raw.replacingOccurrences(of: #"[^\w.:@+\-]+"#, with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            raw = String(cleaned.prefix(190))
            if raw.isEmpty { raw = "x" }
        }
        return "cal-" + raw
    }

    /// Checklist / FIXED_ROUTINES task key: `rid|tid`.
    static func taskItemId(rid: String, tid: String) -> String { "\(rid)|\(tid)" }

    static func parseTaskItemId(_ itemId: String) -> (rid: String, tid: String)? {
        // D1 task keys are rid|tid. Card rids never contain '|'.
        guard let i = itemId.firstIndex(of: "|") else { return nil }
        let rid = String(itemId[..<i])
        let tid = String(itemId[itemId.index(after: i)...])
        guard !rid.isEmpty, !tid.isEmpty else { return nil }
        return (rid, tid)
    }

    /// `item_id` charset from the contract / `api/done.js`.
    static func isValidItemId(_ itemId: String) -> Bool {
        itemId.range(of: #"^[\w.:@+\-|]{1,200}$"#, options: .regularExpression) != nil
    }

    static func state(from status: DayStatus) -> FeedsDoneState {
        switch status {
        case .completed: return .done
        case .skipped: return .skip
        case .pending: return .open
        }
    }

    static func status(from state: FeedsDoneState) -> DayStatus {
        switch state {
        case .done: return .completed
        case .skip: return .skipped
        case .open: return .pending
        }
    }
}

enum FeedsDoneState: String, Codable, Sendable {
    case open, done, skip
}
