import XCTest
@testable import RoutineCore

final class FeedsCompletionTests: XCTestCase {
    func testBaseURLFromFeed() {
        let feed = URL(string: "https://hyunho-feeds.pages.dev/99cf9e8a101b6d8561a2c2e9aebea93d/feed.xml")!
        XCTAssertEqual(
            FeedsCompletionClient.baseURL(fromFeed: feed)?.absoluteString,
            "https://hyunho-feeds.pages.dev/99cf9e8a101b6d8561a2c2e9aebea93d/"
        )
        XCTAssertNil(FeedsCompletionClient.baseURL(fromFeed: URL(string: "http://example.com/x/feed.xml")!))
    }

    func testCalRidMatchesTodayPageSanitizer() {
        XCTAssertEqual(
            FeedsCompletionIdentity.calRid(todayCalEventID: "pti42aolps46jhrkoj9vv1irck@google.com@1797195600000"),
            "cal-pti42aolps46jhrkoj9vv1irck@google.com@1797195600000"
        )
        XCTAssertEqual(
            FeedsCompletionIdentity.calRid(todayCalEventID: "bad id with spaces!"),
            "cal-bad_id_with_spaces"
        )
        let fallback = FeedsCompletionIdentity.calRid(todayCalEventID: "", fallbackCalendar: "Routine", fallbackStart: "05:00", fallbackTitle: "a")
        XCTAssertEqual(fallback, "cal-Routine_05:00_a")
        XCTAssertTrue(FeedsCompletionIdentity.isValidItemId(fallback))
    }

    func testTaskItemIdRoundTrip() {
        let id = FeedsCompletionIdentity.taskItemId(rid: "cal-abc@1", tid: "brush-teeth")
        XCTAssertEqual(id, "cal-abc@1|brush-teeth")
        XCTAssertEqual(FeedsCompletionIdentity.parseTaskItemId(id)?.rid, "cal-abc@1")
        XCTAssertEqual(FeedsCompletionIdentity.parseTaskItemId(id)?.tid, "brush-teeth")
        XCTAssertNil(FeedsCompletionIdentity.parseTaskItemId("card-only"))
        XCTAssertTrue(FeedsCompletionIdentity.isValidItemId(id))
        XCTAssertFalse(FeedsCompletionIdentity.isValidItemId(""))
        XCTAssertFalse(FeedsCompletionIdentity.isValidItemId(String(repeating: "a", count: 201)))
    }

    func testDayStatusMapping() {
        XCTAssertEqual(FeedsCompletionIdentity.state(from: .completed), .done)
        XCTAssertEqual(FeedsCompletionIdentity.state(from: .skipped), .skip)
        XCTAssertEqual(FeedsCompletionIdentity.state(from: .pending), .open)
        XCTAssertEqual(FeedsCompletionIdentity.status(from: .done), .completed)
        XCTAssertEqual(FeedsCompletionIdentity.status(from: .skip), .skipped)
        XCTAssertEqual(FeedsCompletionIdentity.status(from: .open), .pending)
    }

    func testMockClientGetAndSetDone() async throws {
        let mock = MockFeedsCompletionClient()
        mock.done = FeedsDonePayload(date: "2026-12-14", done: ["cal-x|brush-teeth", "cal-x"], skip: ["cal-y"])
        let got = try await mock.getDone(date: "2026-12-14")
        XCTAssertEqual(got.done, ["cal-x|brush-teeth", "cal-x"])
        XCTAssertEqual(got.skip, ["cal-y"])
        let written = try await mock.setDone(date: "2026-12-14", itemId: "cal-x|brush-teeth", state: .open)
        XCTAssertEqual(written.state, .open)
        XCTAssertEqual(mock.posts.last?.itemId, "cal-x|brush-teeth")
        XCTAssertEqual(mock.posts.last?.state, .open)
    }
}

private final class MockFeedsCompletionClient: FeedsCompletionServing, @unchecked Sendable {
    var done = FeedsDonePayload(date: "2026-12-14", done: [], skip: [])
    var posts: [(date: String, itemId: String, state: FeedsDoneState)] = []
    func getDone(date: String) async throws -> FeedsDonePayload { done }
    func setDone(date: String, itemId: String, state: FeedsDoneState) async throws -> FeedsDoneWriteResult {
        posts.append((date, itemId, state))
        return FeedsDoneWriteResult(date: date, itemId: itemId, state: state, updatedAt: nil)
    }
    func getSubtasks(date: String, cardId: String?) async throws -> FeedsSubtasksPayload {
        FeedsSubtasksPayload(date: date, items: [])
    }
    func createSubtask(date: String, cardId: String, title: String, newId: String?) async throws -> FeedsSubtask {
        FeedsSubtask(cardId: cardId, id: newId ?? "new", title: title, done: false)
    }
    func updateSubtask(date: String, cardId: String, id: String, done: Bool?, title: String?) async throws -> FeedsSubtask {
        FeedsSubtask(cardId: cardId, id: id, title: title ?? "", done: done ?? false)
    }
    func deleteSubtask(date: String, cardId: String, id: String) async throws {}
    func getFixedRoutines() async throws -> [FeedsFixedRoutine] { [] }
    func getTodayCal(date: String) async throws -> [FeedsTodayCalEvent] { [] }
}
