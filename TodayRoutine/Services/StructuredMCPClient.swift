import Foundation

enum StructuredMCPError: LocalizedError, Equatable {
    case unauthorized
    case http(Int, String)
    case rpc(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Structured MCP 인증이 필요합니다. 설정에서 Structured Cloud로 로그인하세요."
        case .http(let code, let body): return "Structured MCP 오류 (\(code)): \(body)"
        case .rpc(let message): return "Structured MCP 호출 실패: \(message)"
        case .decoding(let message): return "Structured MCP 응답을 읽지 못했습니다. \(message)"
        }
    }
}

protocol StructuredMCPServing: Sendable {
    func getToday() async throws -> [StructuredTask]
    func getTasksForDay(day: String) async throws -> [StructuredTask]
    func completeTask(taskId: String, isCompleted: Bool) async throws
    func editSubtaskCompletion(taskId: String, subtaskId: String, isCompleted: Bool) async throws
}

/// Minimal Streamable-HTTP MCP client for Structured (`get_today`, `complete_task`, …).
struct StructuredMCPClient: StructuredMCPServing, Sendable {
    let endpoint: URL
    private let session: URLSession
    private let auth: StructuredAuthStore

    init(
        auth: StructuredAuthStore = StructuredAuthStore(),
        endpoint: URL = StructuredAuthStore.endpoint,
        session: URLSession = .shared
    ) {
        self.auth = auth
        self.endpoint = endpoint
        self.session = session
    }

    func getToday() async throws -> [StructuredTask] {
        let result = try await callTool(name: "get_today", arguments: [:])
        return StructuredCompletionIdentity.tasks(fromMCPResult: result)
    }

    func getTasksForDay(day: String) async throws -> [StructuredTask] {
        try Self.requireDay(day)
        // Prefer dedicated day tool; fall back to list_tasks range if empty/unavailable.
        do {
            let result = try await callTool(name: "get_tasks_for_day", arguments: ["day": day])
            let tasks = StructuredCompletionIdentity.tasks(fromMCPResult: result)
            if !tasks.isEmpty { return tasks }
        } catch StructuredMCPError.rpc {
            // Fall through to list_tasks.
        } catch StructuredMCPError.http(let code, _) where code == 400 || code == 404 {
            // Fall through.
        }
        let listed = try await callTool(name: "list_tasks", arguments: [
            "day_from": day,
            "day_to": day
        ])
        return StructuredCompletionIdentity.tasks(fromMCPResult: listed)
    }

    func completeTask(taskId: String, isCompleted: Bool) async throws {
        _ = try await callTool(name: "complete_task", arguments: [
            "task_id": taskId,
            "is_completed": isCompleted
        ])
    }

    func editSubtaskCompletion(taskId: String, subtaskId: String, isCompleted: Bool) async throws {
        // Structured documents edit_subtasks for targeted checklist edits.
        _ = try await callTool(name: "edit_subtasks", arguments: [
            "task_id": taskId,
            "subtasks": [
                [
                    "id": subtaskId,
                    "is_completed": isCompleted
                ]
            ]
        ])
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> Any {
        try await withValidToken {
            try await mcpRequest(method: "tools/call", params: [
                "name": name,
                "arguments": arguments
            ])
        }
    }

    private func withValidToken<T>(_ body: () async throws -> T) async throws -> T {
        try await ensureAccessToken()
        do {
            return try await body()
        } catch StructuredMCPError.unauthorized {
            if let refresh = auth.refreshToken, !refresh.isEmpty {
                let tokens = try await StructuredOAuth.refresh(refreshToken: refresh, clientID: auth.clientID, session: session)
                auth.storeTokens(access: tokens.access, refresh: tokens.refresh ?? refresh, expiresIn: tokens.expiresIn)
                return try await body()
            }
            throw StructuredMCPError.unauthorized
        }
    }

    private func ensureAccessToken() async throws {
        if auth.hasUsableAccessToken { return }
        guard let refresh = auth.refreshToken, !refresh.isEmpty else {
            throw StructuredAuthError.missingToken
        }
        let tokens = try await StructuredOAuth.refresh(refreshToken: refresh, clientID: auth.clientID, session: session)
        auth.storeTokens(access: tokens.access, refresh: tokens.refresh ?? refresh, expiresIn: tokens.expiresIn)
    }

    private func mcpRequest(method: String, params: [String: Any]) async throws -> Any {
        guard let token = auth.accessToken, !token.isEmpty else {
            throw StructuredAuthError.missingToken
        }
        // Initialize once per process is enough for many servers; send per-call for simplicity.
        _ = try await sendJSONRPC(method: "initialize", params: [
            "protocolVersion": "2024-11-05",
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "today-routine", "version": "1"] as [String: Any]
        ], token: token, acceptSSE: true)
        let result = try await sendJSONRPC(method: method, params: params, token: token, acceptSSE: true)
        return unwrapToolResult(result)
    }

    private func sendJSONRPC(
        method: String,
        params: [String: Any],
        token: String,
        acceptSSE: Bool
    ) async throws -> Any {
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(acceptSSE ? "application/json, text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": UUID().uuidString,
            "method": method,
            "params": params
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 || code == 403 { throw StructuredMCPError.unauthorized }
        guard (200..<300).contains(code) else {
            throw StructuredMCPError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        let json = try decodeJSONRPCBody(data)
        if let error = json["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? String(describing: error)
            throw StructuredMCPError.rpc(message)
        }
        return json["result"] ?? json
    }

    private func decodeJSONRPCBody(_ data: Data) throws -> [String: Any] {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        // text/event-stream: take the last `data:` JSON object.
        guard let text = String(data: data, encoding: .utf8) else {
            throw StructuredMCPError.decoding("empty body")
        }
        var last: [String: Any]?
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { continue }
            if let data = payload.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                last = obj
            }
        }
        guard let last else { throw StructuredMCPError.decoding("SSE JSON missing") }
        return last
    }

    private func unwrapToolResult(_ result: Any) -> Any {
        guard let dict = result as? [String: Any] else { return result }
        if let structured = dict["structuredContent"] { return structured }
        if let content = dict["content"] as? [Any] {
            var texts: [String] = []
            for item in content {
                guard let row = item as? [String: Any] else { continue }
                if let text = row["text"] as? String { texts.append(text) }
            }
            if texts.count == 1, let data = texts[0].data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) {
                return json
            }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        return result
    }

    private static func requireDay(_ day: String) throws {
        guard day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            throw StructuredMCPError.decoding("invalid day \(day)")
        }
    }
}
