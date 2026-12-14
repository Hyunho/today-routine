import Foundation

struct StructuredTask: Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var isCompleted: Bool
    var day: String?
    var externalCalendarId: String?
    var start: String?
    var subtasks: [StructuredSubtask] = []
}

struct StructuredSubtask: Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var isCompleted: Bool
}

/// Match calendar-linked today-routine rows to Structured tasks.
enum StructuredCompletionIdentity {
    /// Prefer EventKit external / local ids on imported calendar tasks; fall back to unique title.
    static func match(
        routine: Routine,
        event: AppleCalendarEvent?,
        tasks: [StructuredTask]
    ) -> StructuredTask? {
        if let event {
            let ids = [event.externalID, event.localItemID, event.seriesID, event.id]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            let byExternal = tasks.filter { task in
                guard let external = task.externalCalendarId, !external.isEmpty else { return false }
                return ids.contains(where: { id in
                    external == id || external.contains(id) || id.contains(external)
                })
            }
            if byExternal.count == 1 { return byExternal[0] }
            if byExternal.count > 1 {
                let titled = byExternal.filter { $0.title == event.title || $0.title == routine.name }
                if titled.count == 1 { return titled[0] }
            }
        }

        let titles = Set([routine.name, event?.title].compactMap { $0 }.filter { !$0.isEmpty })
        let byTitle = tasks.filter { titles.contains($0.title) }
        if byTitle.count == 1 { return byTitle[0] }
        if byTitle.count > 1, let event, !event.allDay {
            let minute = RoutineRules.calendar.component(.hour, from: event.start) * 60
                + RoutineRules.calendar.component(.minute, from: event.start)
            let label = String(format: "%02d:%02d", minute / 60, minute % 60)
            let timed = byTitle.filter { task in
                guard let start = task.start, !start.isEmpty else { return false }
                return start.hasPrefix(label) || start.contains(label)
            }
            if timed.count == 1 { return timed[0] }
        }
        return nil
    }

    static func matchSubtask(stepName: String, in task: StructuredTask) -> StructuredSubtask? {
        let exact = task.subtasks.filter { $0.title == stepName }
        if exact.count == 1 { return exact[0] }
        let trimmed = stepName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fuzzy = task.subtasks.filter { $0.title == trimmed }
        return fuzzy.count == 1 ? fuzzy[0] : nil
    }

    /// Flexible decode of MCP tool payloads (`structuredContent`, JSON text, or nested arrays).
    static func tasks(fromMCPResult json: Any) -> [StructuredTask] {
        var found: [StructuredTask] = []
        walk(json, into: &found)
        // De-dupe by id, prefer richer rows.
        var byID: [String: StructuredTask] = [:]
        for task in found {
            if let existing = byID[task.id] {
                if task.subtasks.count > existing.subtasks.count || task.externalCalendarId != nil {
                    byID[task.id] = task
                }
            } else {
                byID[task.id] = task
            }
        }
        return byID.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private static func walk(_ value: Any, into found: inout [StructuredTask]) {
        if let dict = value as? [String: Any] {
            if let task = parseTask(dict) {
                found.append(task)
            }
            for nested in dict.values { walk(nested, into: &found) }
        } else if let array = value as? [Any] {
            for item in array { walk(item, into: &found) }
        } else if let text = value as? String, let data = text.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) {
            walk(json, into: &found)
        }
    }

    private static func parseTask(_ dict: [String: Any]) -> StructuredTask? {
        let id = string(dict["id"])
            ?? string(dict["task_id"])
            ?? string(dict["taskId"])
        let title = string(dict["title"])
            ?? string(dict["name"])
        guard let id, !id.isEmpty, let title, !title.isEmpty else { return nil }
        // Avoid treating subtasks / connections as top-level tasks when they lack schedule markers
        // but look like tasks — still accept if completion fields exist.
        let completed = bool(dict["is_completed"])
            ?? bool(dict["isCompleted"])
            ?? bool(dict["completed"])
            ?? bool(dict["done"])
            ?? (string(dict["status"])?.lowercased()).map { $0 == "done" || $0 == "completed" }
            ?? false
        let external = string(dict["external_calendar_id"])
            ?? string(dict["externalCalendarId"])
            ?? string(dict["calendar_event_id"])
            ?? string(dict["calendarEventId"])
        let day = string(dict["day"])
            ?? string(dict["date"])
            ?? string(dict["day_key"])
        let start = string(dict["start"])
            ?? string(dict["start_time"])
            ?? string(dict["startTime"])
        let subtasks = parseSubtasks(dict["subtasks"] ?? dict["checklist"] ?? dict["tasks"])
        return StructuredTask(
            id: id,
            title: title,
            isCompleted: completed,
            day: day,
            externalCalendarId: external,
            start: start,
            subtasks: subtasks
        )
    }

    private static func parseSubtasks(_ value: Any?) -> [StructuredSubtask] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { row in
            guard let dict = row as? [String: Any] else { return nil }
            let id = string(dict["id"]) ?? string(dict["task_id"])
            let title = string(dict["title"]) ?? string(dict["name"])
            guard let id, let title else { return nil }
            let completed = bool(dict["is_completed"])
                ?? bool(dict["isCompleted"])
                ?? bool(dict["completed"])
                ?? bool(dict["done"])
                ?? false
            return StructuredSubtask(id: id, title: title, isCompleted: completed)
        }
    }
}

private func string(_ value: Any?) -> String? {
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return n.stringValue }
    return nil
}

private func bool(_ value: Any?) -> Bool? {
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.boolValue }
    if let s = value as? String {
        switch s.lowercased() {
        case "1", "true", "yes", "done", "completed": return true
        case "0", "false", "no", "open", "pending": return false
        default: return nil
        }
    }
    return nil
}
