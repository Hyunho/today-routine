import XCTest
@testable import RoutineCore

final class StructuredCompletionTests: XCTestCase {
    func testParseTasksFromStructuredContent() {
        let payload: [String: Any] = [
            "tasks": [
                [
                    "id": "t1",
                    "title": "아침 루틴",
                    "is_completed": true,
                    "external_calendar_id": "ext-1",
                    "subtasks": [
                        ["id": "s1", "title": "양치", "is_completed": true],
                        ["id": "s2", "title": "스트레칭", "done": false]
                    ]
                ],
                [
                    "task_id": "t2",
                    "name": "일과 시작",
                    "completed": false,
                    "start": "09:00"
                ]
            ]
        ]
        let tasks = StructuredCompletionIdentity.tasks(fromMCPResult: payload)
        XCTAssertEqual(tasks.count, 2)
        let morning = tasks.first { $0.id == "t1" }
        XCTAssertEqual(morning?.title, "아침 루틴")
        XCTAssertEqual(morning?.isCompleted, true)
        XCTAssertEqual(morning?.externalCalendarId, "ext-1")
        XCTAssertEqual(morning?.subtasks.count, 2)
        XCTAssertEqual(morning?.subtasks.first { $0.id == "s1" }?.isCompleted, true)
    }

    func testParseTasksFromMCPTextContent() throws {
        let inner: [String: Any] = [
            "items": [
                ["id": "a", "title": "독서", "status": "completed"]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: inner)
        let text = String(data: data, encoding: .utf8)!
        let envelope: [String: Any] = [
            "content": [["type": "text", "text": text]]
        ]
        // Mimic client unwrap: structured identity walks nested JSON strings.
        let tasks = StructuredCompletionIdentity.tasks(fromMCPResult: envelope)
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks[0].id, "a")
        XCTAssertTrue(tasks[0].isCompleted)
    }

    func testMatchPrefersExternalCalendarId() {
        var routine = Routine(name: "아침 루틴")
        routine.calendarLink = CalendarRoutineLink(
            localItemID: "local-1",
            externalID: "ext-abc",
            calendarID: "cal",
            calendarTitle: "개인",
            sourceTitle: "iCloud"
        )
        let event = AppleCalendarEvent(
            id: "e1",
            calendarID: "cal",
            calendarTitle: "개인",
            title: "아침 루틴",
            start: Date(),
            end: Date().addingTimeInterval(1800),
            allDay: false,
            location: "",
            note: "",
            url: nil,
            localItemID: "local-1",
            externalID: "ext-abc",
            sourceTitle: "iCloud"
        )
        let tasks = [
            StructuredTask(id: "wrong", title: "아침 루틴", isCompleted: false),
            StructuredTask(id: "right", title: "다른 이름", isCompleted: true, externalCalendarId: "ext-abc")
        ]
        let matched = StructuredCompletionIdentity.match(routine: routine, event: event, tasks: tasks)
        XCTAssertEqual(matched?.id, "right")
    }

    func testMatchFallsBackToUniqueTitle() {
        let routine = Routine(name: "Valley AI 확인")
        let tasks = [
            StructuredTask(id: "only", title: "Valley AI 확인", isCompleted: false, start: "10:00")
        ]
        XCTAssertEqual(
            StructuredCompletionIdentity.match(routine: routine, event: nil, tasks: tasks)?.id,
            "only"
        )
        let ambiguous = tasks + [StructuredTask(id: "dup", title: "Valley AI 확인", isCompleted: true)]
        XCTAssertNil(StructuredCompletionIdentity.match(routine: routine, event: nil, tasks: ambiguous))
    }

    func testAuthStoreRoundTrip() {
        let defaults = UserDefaults(suiteName: "structured-test-\(UUID().uuidString)")!
        let store = StructuredAuthStore(defaults: defaults)
        XCTAssertFalse(store.isSignedIn)
        store.storeTokens(access: "access-1", refresh: "refresh-1", expiresIn: 3600)
        XCTAssertTrue(store.isSignedIn)
        XCTAssertTrue(store.hasUsableAccessToken)
        XCTAssertEqual(store.accessToken, "access-1")
        XCTAssertEqual(store.refreshToken, "refresh-1")
        store.clear()
        XCTAssertFalse(store.isSignedIn)
        XCTAssertEqual(store.clientID, StructuredAuthStore.defaultClientID)
    }

    func testPKCEChallengeShape() {
        let pkce = StructuredOAuth.makePKCE()
        XCTAssertFalse(pkce.verifier.isEmpty)
        XCTAssertFalse(pkce.challenge.isEmpty)
        XCTAssertFalse(pkce.challenge.contains("+"))
        XCTAssertFalse(pkce.challenge.contains("/"))
        XCTAssertFalse(pkce.challenge.contains("="))
    }

    func testMockClientCompleteTask() async throws {
        let mock = MockStructuredMCPClient()
        mock.tasks = [
            StructuredTask(id: "t1", title: "아침 루틴", isCompleted: false)
        ]
        let today = try await mock.getToday()
        XCTAssertEqual(today.count, 1)
        try await mock.completeTask(taskId: "t1", isCompleted: true)
        XCTAssertEqual(mock.completions.last?.taskId, "t1")
        XCTAssertEqual(mock.completions.last?.isCompleted, true)
    }
}

private final class MockStructuredMCPClient: StructuredMCPServing, @unchecked Sendable {
    var tasks: [StructuredTask] = []
    var completions: [(taskId: String, isCompleted: Bool)] = []
    var subtaskEdits: [(taskId: String, subtaskId: String, isCompleted: Bool)] = []

    func getToday() async throws -> [StructuredTask] { tasks }
    func getTasksForDay(day: String) async throws -> [StructuredTask] { tasks }
    func completeTask(taskId: String, isCompleted: Bool) async throws {
        completions.append((taskId, isCompleted))
        if let index = tasks.firstIndex(where: { $0.id == taskId }) {
            tasks[index].isCompleted = isCompleted
        }
    }
    func editSubtaskCompletion(taskId: String, subtaskId: String, isCompleted: Bool) async throws {
        subtaskEdits.append((taskId, subtaskId, isCompleted))
    }
}
