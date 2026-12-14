import Foundation

/// Pushes/pulls day completion against hyunho-feeds D1 (`api/done`). Last write wins per `(date, item_id)`.
@MainActor final class FeedsCompletionSync {
    private let client: any FeedsCompletionServing
    private weak var model: AppModel?
    private var applyingRemote = false
    private var todayCal: [FeedsTodayCalEvent] = []
    private var fixedRoutines: [FeedsFixedRoutine] = []
    private(set) var lastError: String?
    private(set) var lastPulledDate: String?

    init(client: any FeedsCompletionServing, model: AppModel) {
        self.client = client
        self.model = model
    }

    static func makeDefault(model: AppModel) -> FeedsCompletionSync? {
        guard let base = FeedsCompletionClient.baseURL() else { return nil }
        return FeedsCompletionSync(client: FeedsCompletionClient(baseURL: base), model: model)
    }

    func refresh(date: Date = Date()) async {
        guard let model else { return }
        let day = RoutineRules.dayKey(date)
        do {
            let done = try await client.getDone(date: day)
            if let cal = try? await client.getTodayCal(date: day) { todayCal = cal }
            if let fixed = try? await client.getFixedRoutines() { fixedRoutines = fixed }
            apply(done: done, on: date, to: model)
            lastPulledDate = day
            lastError = nil
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Diff local day records after a successful store mutation and POST matching item_ids.
    func noteLocalChanges(before: [RecordSnapshot], after: StoreSnapshot, events: [AppleCalendarEvent]) {
        guard !applyingRemote, let model else { return }
        let beforeMap = Dictionary(uniqueKeysWithValues: before.map { ("\($0.routineID.uuidString)|\($0.dayKey)", $0) })
        var posts: [(date: String, itemId: String, state: FeedsDoneState)] = []
        for routine in after.routines {
            let steps = after.steps.filter { $0.routineID == routine.id }
            for record in after.records where record.routineID == routine.id {
                let key = "\(routine.id.uuidString)|\(record.dayKey)"
                let previous = beforeMap[key]
                guard let rid = resolveRid(routine: routine, dayKey: record.dayKey, events: events) else { continue }
                if previous?.status != record.status {
                    posts.append((record.dayKey, rid, FeedsCompletionIdentity.state(from: record.status)))
                }
                let prevSteps = Set(previous?.completedStepIDs ?? [])
                let nextSteps = Set(record.completedStepIDs)
                for step in steps {
                    let was = prevSteps.contains(step.id)
                    let isOn = nextSteps.contains(step.id)
                    guard was != isOn else { continue }
                    guard let tid = resolveTid(routine: routine, step: step, events: events, dayKey: record.dayKey) else { continue }
                    let itemId = FeedsCompletionIdentity.taskItemId(rid: rid, tid: tid)
                    posts.append((record.dayKey, itemId, isOn ? .done : .open))
                }
            }
        }
        guard !posts.isEmpty else { return }
        let client = self.client
        Task { [weak self] in
            for post in posts {
                do {
                    _ = try await client.setDone(date: post.date, itemId: post.itemId, state: post.state)
                    await MainActor.run { self?.lastError = nil }
                } catch is CancellationError {
                    return
                } catch {
                    await MainActor.run { self?.lastError = error.localizedDescription }
                }
            }
            _ = model
        }
    }

    private func apply(done: FeedsDonePayload, on _: Date, to model: AppModel) {
        guard let store = model.store else { return }
        let events = model.appleCalendar.events
        applyingRemote = true
        defer { applyingRemote = false }
        var cardState: [String: FeedsDoneState] = [:]
        for id in done.done {
            if FeedsCompletionIdentity.parseTaskItemId(id) == nil { cardState[id] = .done }
        }
        for id in done.skip {
            if FeedsCompletionIdentity.parseTaskItemId(id) == nil { cardState[id] = .skip }
        }
        var taskDone: [String: Set<String>] = [:]
        for id in done.done {
            guard let parsed = FeedsCompletionIdentity.parseTaskItemId(id) else { continue }
            taskDone[parsed.rid, default: []].insert(parsed.tid)
        }

        let day = done.date
        do {
            try store.transaction {
                let snapshot = try store.loadSnapshot()
                for routine in snapshot.routines {
                    guard let rid = resolveRid(routine: routine, dayKey: day, events: events) else { continue }
                    let steps = snapshot.steps.filter { $0.routineID == routine.id }.sorted { $0.sortOrder < $1.sortOrder }
                    let record = ensureRecord(routine: routine, dayKey: day, snapshot: snapshot, store: store)
                    // GET omits open rows — absence means open for a resolved rid.
                    let state = cardState[rid] ?? .open
                    let status = FeedsCompletionIdentity.status(from: state)
                    record.status = status
                    record.completedAt = status == .completed ? (record.completedAt ?? Date()) : nil
                    if status == .completed {
                        record.completedStepIDs = steps.map(\.id)
                    } else if status == .skipped {
                        record.completedStepIDs = []
                    } else if taskDone[rid] != nil {
                        let tids = taskDone[rid] ?? []
                        var completed: [UUID] = []
                        for step in steps {
                            if let tid = resolveTid(routine: routine, step: step, events: events, dayKey: day), tids.contains(tid) {
                                completed.append(step.id)
                            }
                        }
                        record.completedStepIDs = completed
                        let valid = Set(steps.map(\.id))
                        if !valid.isEmpty, valid.isSubset(of: Set(completed)) {
                            record.status = .completed
                            record.completedAt = record.completedAt ?? Date()
                        }
                    } else {
                        record.completedStepIDs = []
                    }
                    record.updatedAt = Date()
                }
            }
            try model.reload()
            model.refreshNotifications()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func ensureRecord(routine: Routine, dayKey: String, snapshot: StoreSnapshot, store: RoutineStore) -> RoutineDayRecord {
        if let existing = snapshot.records.first(where: { $0.routineID == routine.id && $0.dayKey == dayKey }) {
            return existing
        }
        let record = RoutineDayRecord(routineID: routine.id, dayKey: dayKey, name: routine.name)
        store.context.insert(record)
        return record
    }

    func resolveRid(routine: Routine, dayKey: String, events: [AppleCalendarEvent]) -> String? {
        guard let event = CalendarRoutineIdentity.event(for: routine, in: events) else { return nil }
        guard let cal = matchTodayCal(event: event, dayKey: dayKey) else { return nil }
        return FeedsCompletionIdentity.calRid(todayCalEventID: cal.id, fallbackCalendar: cal.calendar, fallbackStart: cal.start, fallbackTitle: cal.title)
    }

    func resolveTid(routine: Routine, step: RoutineStep, events: [AppleCalendarEvent], dayKey: String) -> String? {
        guard let event = CalendarRoutineIdentity.event(for: routine, in: events),
              let cal = matchTodayCal(event: event, dayKey: dayKey) else {
            return tidMatchingTitle(step.name, in: fixedRoutines.flatMap(\.tasks))
        }
        let matched = fixedRoutines.first { fixed in
            (!cal.eventId.isEmpty && fixed.eventId == cal.eventId) || fixed.title == cal.title
        }
        let tasks = matched?.tasks ?? fixedRoutines.flatMap(\.tasks)
        return tidMatchingTitle(step.name, in: tasks)
    }

    private func tidMatchingTitle(_ title: String, in tasks: [FeedsFixedRoutineTask]) -> String? {
        let exact = tasks.filter { $0.title == title }
        if exact.count == 1 { return exact[0].id }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let fuzzy = tasks.filter { $0.title == trimmed }
        return fuzzy.count == 1 ? fuzzy[0].id : nil
    }

    private func matchTodayCal(event: AppleCalendarEvent, dayKey: String) -> FeedsTodayCalEvent? {
        let dayEvents = todayCal
        if let external = event.externalID, !external.isEmpty {
            let byId = dayEvents.filter { !$0.eventId.isEmpty && (external == $0.eventId || external.hasPrefix($0.eventId) || external.contains($0.eventId)) }
            if byId.count == 1 { return byId[0] }
            if byId.count > 1 {
                let titled = byId.filter { $0.title == event.title }
                if titled.count == 1 { return titled[0] }
            }
        }
        let byTitle = dayEvents.filter { $0.title == event.title }
        if byTitle.count == 1 { return byTitle[0] }
        if byTitle.count > 1 {
            let minute = event.allDay ? nil : RoutineRules.calendar.component(.hour, from: event.start) * 60 + RoutineRules.calendar.component(.minute, from: event.start)
            if let minute {
                let label = String(format: "%02d:%02d", minute / 60, minute % 60)
                let timed = byTitle.filter { $0.start == label || $0.allDay == event.allDay }
                if timed.count == 1 { return timed[0] }
            }
        }
        _ = dayKey
        return nil
    }
}

struct RecordSnapshot: Sendable {
    var routineID: UUID
    var dayKey: String
    var status: DayStatus
    var completedStepIDs: [UUID]
}
