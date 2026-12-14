import Foundation

/// Bidirectional completion sync with structured.app via MCP.
///
/// Scope: calendar-linked routines matched to Structured tasks (imported calendar
/// events or same-title timeline tasks). Last write wins per local toggle / remote pull.
@MainActor final class StructuredCompletionSync {
    private let client: any StructuredMCPServing
    private let auth: StructuredAuthStore
    private weak var model: AppModel?
    private var applyingRemote = false
    private(set) var lastError: String?
    private(set) var lastPulledDate: String?
    private(set) var lastTaskCount = 0

    init(client: any StructuredMCPServing, auth: StructuredAuthStore, model: AppModel) {
        self.client = client
        self.auth = auth
        self.model = model
    }

    static func makeDefault(model: AppModel, auth: StructuredAuthStore = StructuredAuthStore()) -> StructuredCompletionSync? {
        guard auth.isSignedIn else { return nil }
        return StructuredCompletionSync(client: StructuredMCPClient(auth: auth), auth: auth, model: model)
    }

    var isConfigured: Bool { auth.isSignedIn }

    func refresh(date: Date = Date()) async {
        guard let model, auth.isSignedIn else { return }
        let day = RoutineRules.dayKey(date)
        do {
            let tasks: [StructuredTask]
            if day == RoutineRules.dayKey(Date()) {
                let today = try await client.getToday()
                tasks = today.isEmpty ? try await client.getTasksForDay(day: day) : today
            } else {
                tasks = try await client.getTasksForDay(day: day)
            }
            apply(tasks: tasks, on: date, to: model)
            lastPulledDate = day
            lastTaskCount = tasks.count
            lastError = nil
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Diff local day records after a successful store mutation and push completion to Structured.
    func noteLocalChanges(before: [RecordSnapshot], after: StoreSnapshot, events: [AppleCalendarEvent]) {
        guard !applyingRemote, auth.isSignedIn else { return }
        let beforeMap = Dictionary(uniqueKeysWithValues: before.map { ("\($0.routineID.uuidString)|\($0.dayKey)", $0) })
        var pending: [(routine: Routine, record: RoutineDayRecord, previous: RecordSnapshot?, steps: [RoutineStep])] = []
        for routine in after.routines {
            guard routine.calendarLink != nil else { continue }
            let steps = after.steps.filter { $0.routineID == routine.id }
            for record in after.records where record.routineID == routine.id {
                let key = "\(routine.id.uuidString)|\(record.dayKey)"
                let previous = beforeMap[key]
                let statusChanged = previous?.status != record.status
                let stepsChanged = Set(previous?.completedStepIDs ?? []) != Set(record.completedStepIDs)
                guard statusChanged || stepsChanged else { continue }
                pending.append((routine, record, previous, steps))
            }
        }
        guard !pending.isEmpty else { return }

        let client = self.client
        Task { [weak self] in
            do {
                let dayKeys = Set(pending.map(\.record.dayKey))
                var remoteByDay: [String: [StructuredTask]] = [:]
                for day in dayKeys {
                    if day == RoutineRules.dayKey(Date()) {
                        let today = try await client.getToday()
                        remoteByDay[day] = today.isEmpty ? try await client.getTasksForDay(day: day) : today
                    } else {
                        remoteByDay[day] = try await client.getTasksForDay(day: day)
                    }
                }
                for item in pending {
                    let event = CalendarRoutineIdentity.event(for: item.routine, in: events)
                    guard let remote = StructuredCompletionIdentity.match(
                        routine: item.routine,
                        event: event,
                        tasks: remoteByDay[item.record.dayKey] ?? []
                    ) else { continue }
                    if item.previous?.status != item.record.status {
                        // Structured has no skip equivalent for imported calendar tasks — map skip → open.
                        let completed = item.record.status == .completed
                        try await client.completeTask(taskId: remote.id, isCompleted: completed)
                    }
                    let prevSteps = Set(item.previous?.completedStepIDs ?? [])
                    let nextSteps = Set(item.record.completedStepIDs)
                    for step in item.steps {
                        let was = prevSteps.contains(step.id)
                        let isOn = nextSteps.contains(step.id)
                        guard was != isOn else { continue }
                        guard let sub = StructuredCompletionIdentity.matchSubtask(stepName: step.name, in: remote) else { continue }
                        try await client.editSubtaskCompletion(taskId: remote.id, subtaskId: sub.id, isCompleted: isOn)
                    }
                }
                await MainActor.run { self?.lastError = nil }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { self?.lastError = error.localizedDescription }
            }
        }
    }

    private func apply(tasks: [StructuredTask], on date: Date, to model: AppModel) {
        guard let store = model.store else { return }
        let events = model.appleCalendar.events
        let day = RoutineRules.dayKey(date)
        applyingRemote = true
        defer { applyingRemote = false }
        do {
            try store.transaction {
                let snapshot = try store.loadSnapshot()
                for routine in snapshot.routines {
                    guard routine.calendarLink != nil else { continue }
                    let event = CalendarRoutineIdentity.event(for: routine, in: events)
                    guard let remote = StructuredCompletionIdentity.match(routine: routine, event: event, tasks: tasks) else { continue }
                    let steps = snapshot.steps.filter { $0.routineID == routine.id }.sorted { $0.sortOrder < $1.sortOrder }
                    let record = ensureRecord(routine: routine, dayKey: day, snapshot: snapshot, store: store)
                    if remote.isCompleted {
                        record.status = .completed
                        record.completedAt = record.completedAt ?? Date()
                        record.completedStepIDs = steps.map(\.id)
                    } else {
                        var completed: [UUID] = []
                        for step in steps {
                            if let sub = StructuredCompletionIdentity.matchSubtask(stepName: step.name, in: remote), sub.isCompleted {
                                completed.append(step.id)
                            }
                        }
                        record.completedStepIDs = completed
                        let valid = Set(steps.map(\.id))
                        if !valid.isEmpty, valid.isSubset(of: Set(completed)) {
                            record.status = .completed
                            record.completedAt = record.completedAt ?? Date()
                        } else {
                            record.status = .pending
                            record.completedAt = nil
                        }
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
}
