import Foundation

struct FeedsDonePayload: Equatable, Sendable {
    var date: String
    var done: [String]
    var skip: [String]
}

struct FeedsDoneWriteResult: Equatable, Sendable {
    var date: String
    var itemId: String
    var state: FeedsDoneState
    var updatedAt: String?
}

struct FeedsSubtask: Equatable, Sendable, Identifiable {
    var cardId: String
    var id: String
    var title: String
    var done: Bool
    var createdAt: String?
    var updatedAt: String?
}

struct FeedsSubtasksPayload: Equatable, Sendable {
    var date: String
    var items: [FeedsSubtask]
}

struct FeedsFixedRoutineTask: Equatable, Sendable {
    var id: String
    var title: String
}

struct FeedsFixedRoutine: Equatable, Sendable {
    var eventId: String
    var title: String
    var calendar: String
    var tasks: [FeedsFixedRoutineTask]
}

struct FeedsTodayCalEvent: Equatable, Sendable {
    var id: String
    var title: String
    var calendar: String
    var start: String
    var eventId: String
    var allDay: Bool
}

enum FeedsCompletionError: LocalizedError, Equatable {
    case invalidBaseURL
    case invalidItemId(String)
    case invalidDate(String)
    case http(Int, String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "hyunho-feeds 완료 API 주소가 올바르지 않습니다."
        case .invalidItemId(let id): return "item_id가 올바르지 않습니다: \(id)"
        case .invalidDate(let date): return "날짜가 올바르지 않습니다: \(date)"
        case .http(let code, let body): return "완료 API 오류 (\(code)): \(body)"
        case .decoding(let message): return "완료 API 응답을 읽지 못했습니다. \(message)"
        }
    }
}

protocol FeedsCompletionServing: Sendable {
    func getDone(date: String) async throws -> FeedsDonePayload
    func setDone(date: String, itemId: String, state: FeedsDoneState) async throws -> FeedsDoneWriteResult
    func getSubtasks(date: String, cardId: String?) async throws -> FeedsSubtasksPayload
    func createSubtask(date: String, cardId: String, title: String, newId: String?) async throws -> FeedsSubtask
    func updateSubtask(date: String, cardId: String, id: String, done: Bool?, title: String?) async throws -> FeedsSubtask
    func deleteSubtask(date: String, cardId: String, id: String) async throws
    func getFixedRoutines() async throws -> [FeedsFixedRoutine]
    func getTodayCal(date: String) async throws -> [FeedsTodayCalEvent]
}

/// HTTP client for hyunho-feeds `api/done` + `api/subtasks` (+ helpers for identity).
struct FeedsCompletionClient: FeedsCompletionServing, Sendable {
    let baseURL: URL
    private let session: URLSession

    /// Default secret path matches the inbox seed feed under hyunho-feeds.pages.dev.
    static let defaultFeedURL = URL(string: "https://hyunho-feeds.pages.dev/99cf9e8a101b6d8561a2c2e9aebea93d/feed.xml")!

    /// Prefer the inbox seed feed host/secret: `…/<secret>/feed.xml` → `…/<secret>/`.
    static func baseURL(fromFeed feed: URL = defaultFeedURL) -> URL? {
        var path = feed.path
        if path.hasSuffix("/feed.xml") { path = String(path.dropLast("/feed.xml".count)) }
        else if path.hasSuffix("feed.xml") { path = String(path.dropLast("feed.xml".count)) }
        while path.hasSuffix("/") { path = String(path.dropLast()) }
        guard !path.isEmpty, let host = feed.host, feed.scheme?.lowercased() == "https" else { return nil }
        return URL(string: "https://\(host)\(path)/")
    }

    init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL.absoluteString.hasSuffix("/") ? baseURL : baseURL.appendingPathComponent("")
        self.session = session
    }

    func getDone(date: String) async throws -> FeedsDonePayload {
        try Self.requireDate(date)
        let url = try url("api/done", query: ["date": date, "_": String(Int(Date().timeIntervalSince1970 * 1000))])
        let json = try await getJSON(url)
        return FeedsDonePayload(
            date: string(json["date"]) ?? date,
            done: stringArray(json["done"]),
            skip: stringArray(json["skip"])
        )
    }

    func setDone(date: String, itemId: String, state: FeedsDoneState) async throws -> FeedsDoneWriteResult {
        try Self.requireDate(date)
        guard FeedsCompletionIdentity.isValidItemId(itemId) else { throw FeedsCompletionError.invalidItemId(itemId) }
        let json = try await postJSON(try url("api/done"), body: [
            "date": date,
            "item_id": itemId,
            "state": state.rawValue
        ])
        let resolved = string(json["state"]).flatMap(FeedsDoneState.init(rawValue:)) ?? state
        return FeedsDoneWriteResult(
            date: string(json["date"]) ?? date,
            itemId: string(json["item_id"]) ?? itemId,
            state: resolved,
            updatedAt: string(json["updated_at"])
        )
    }

    func getSubtasks(date: String, cardId: String? = nil) async throws -> FeedsSubtasksPayload {
        try Self.requireDate(date)
        var query = ["date": date, "_": String(Int(Date().timeIntervalSince1970 * 1000))]
        if let cardId, !cardId.isEmpty { query["card_id"] = cardId }
        let json = try await getJSON(try url("api/subtasks", query: query))
        let items = array(json["items"]).compactMap(Self.parseSubtask)
        return FeedsSubtasksPayload(date: string(json["date"]) ?? date, items: items)
    }

    func createSubtask(date: String, cardId: String, title: String, newId: String? = nil) async throws -> FeedsSubtask {
        try Self.requireDate(date)
        var body: [String: Any] = ["date": date, "card_id": cardId, "title": title]
        if let newId, !newId.isEmpty { body["new_id"] = newId }
        let json = try await postJSON(try url("api/subtasks"), body: body)
        guard let item = Self.parseSubtask(json) else { throw FeedsCompletionError.decoding("subtask create") }
        return item
    }

    func updateSubtask(date: String, cardId: String, id: String, done: Bool?, title: String?) async throws -> FeedsSubtask {
        try Self.requireDate(date)
        var body: [String: Any] = ["date": date, "card_id": cardId, "id": id]
        if let done { body["done"] = done }
        if let title { body["title"] = title }
        let json = try await postJSON(try url("api/subtasks"), body: body)
        guard let item = Self.parseSubtask(json) else { throw FeedsCompletionError.decoding("subtask update") }
        return item
    }

    func deleteSubtask(date: String, cardId: String, id: String) async throws {
        try Self.requireDate(date)
        _ = try await sendJSON(try url("api/subtasks"), method: "DELETE", body: [
            "date": date, "card_id": cardId, "id": id
        ])
    }

    func getFixedRoutines() async throws -> [FeedsFixedRoutine] {
        let json = try await getJSON(try url("api/fixed-routines"))
        return array(json["routines"]).compactMap { row -> FeedsFixedRoutine? in
            guard let dict = row as? [String: Any] else { return nil }
            let tasks = array(dict["tasks"]).compactMap { task -> FeedsFixedRoutineTask? in
                guard let t = task as? [String: Any], let id = string(t["id"]), let title = string(t["title"]) else { return nil }
                return FeedsFixedRoutineTask(id: id, title: title)
            }
            return FeedsFixedRoutine(
                eventId: string(dict["eventId"]) ?? "",
                title: string(dict["title"]) ?? "",
                calendar: string(dict["calendar"]) ?? "",
                tasks: tasks
            )
        }
    }

    func getTodayCal(date: String) async throws -> [FeedsTodayCalEvent] {
        try Self.requireDate(date)
        let json = try await getJSON(try url("api/today-cal", query: ["date": date]))
        return array(json["events"]).compactMap { row -> FeedsTodayCalEvent? in
            guard let dict = row as? [String: Any], let id = string(dict["id"]), let title = string(dict["title"]) else { return nil }
            return FeedsTodayCalEvent(
                id: id,
                title: title,
                calendar: string(dict["calendar"]) ?? "",
                start: string(dict["start"]) ?? "",
                eventId: string(dict["eventId"]) ?? "",
                allDay: bool(dict["allDay"])
            )
        }
    }

    private func url(_ path: String, query: [String: String] = [:]) throws -> URL {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw FeedsCompletionError.invalidBaseURL
        }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }.sorted { $0.name < $1.name }
        }
        guard let url = components.url else { throw FeedsCompletionError.invalidBaseURL }
        return url
    }

    private func getJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await send(request)
    }

    private func postJSON(_ url: URL, body: [String: Any]) async throws -> [String: Any] {
        try await sendJSON(url, method: "POST", body: body)
    }

    private func sendJSON(_ url: URL, method: String, body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw FeedsCompletionError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FeedsCompletionError.decoding("object expected")
        }
        if let error = obj["error"] as? [String: Any] {
            throw FeedsCompletionError.http(code, string(error["message"]) ?? "error")
        }
        return obj
    }

    private static func requireDate(_ date: String) throws {
        guard date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            throw FeedsCompletionError.invalidDate(date)
        }
    }

    private static func parseSubtask(_ row: Any) -> FeedsSubtask? {
        guard let dict = row as? [String: Any],
              let id = string(dict["id"]),
              let cardId = string(dict["card_id"]),
              let title = string(dict["title"]) else { return nil }
        return FeedsSubtask(
            cardId: cardId, id: id, title: title, done: bool(dict["done"]),
            createdAt: string(dict["created_at"]), updatedAt: string(dict["updated_at"])
        )
    }
}

private func string(_ value: Any?) -> String? {
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return n.stringValue }
    return nil
}
private func bool(_ value: Any?) -> Bool {
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.boolValue }
    if let s = value as? String { return s == "1" || s.lowercased() == "true" }
    return false
}
private func array(_ value: Any?) -> [Any] { value as? [Any] ?? [] }
private func stringArray(_ value: Any?) -> [String] { array(value).compactMap { string($0) } }
