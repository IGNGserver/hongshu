import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct LoginResponse: Decodable, Sendable {
    let device: Device
    let token: String
}

struct LoginBody: Encodable, Sendable {
    let kind = "ios"
    let name, password: String
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

protocol SyncTransport: Sendable {
    func me(token: String) async throws -> HubInfo
    func serverTime(token: String) async throws -> Int64
    func sync(token: String, after: Int64, limit: Int) async throws -> SyncPage
    func analysis(token: String, after: Int64) async throws -> AnalysisPage
    func metadata(token: String, since: Int64) async throws -> MetadataPage
    func reads(token: String, parameters: [String: String]) async throws -> ReadPage
    func mark(token: String, intent: ReadIntent) async throws -> ReadReceipt
}

final class HubClient: SyncTransport {
    let origin: HubOrigin
    let waitsForConnectivity: Bool
    let resourceTimeout: TimeInterval
    private let session: URLSession

    init(origin: HubOrigin, waitsForConnectivity: Bool = true, resourceTimeout: TimeInterval = 40) {
        self.origin = origin
        self.waitsForConnectivity = waitsForConnectivity
        self.resourceTimeout = resourceTimeout
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = min(18, resourceTimeout)
        config.timeoutIntervalForResource = resourceTimeout
        #if os(iOS)
        config.waitsForConnectivity = waitsForConnectivity
        #endif
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }

    static func revocation(origin: HubOrigin) -> HubClient {
        HubClient(origin: origin, waitsForConnectivity: false, resourceTimeout: 5)
    }

    deinit { session.invalidateAndCancel() }

    func cancel() { session.invalidateAndCancel() }

    private struct ErrorResponse: Decodable { let error: String }
    private struct Status: Decodable { let status: String }
    private struct ResultOK: Decodable { let ok: Bool }
    private struct ServerTime: Decodable { let server_time: Int64 }
    private struct Counts: Decodable { let counts: [String: Int64] }
    private struct Messages: Decodable { let messages: [Message]; let epoch: Int64 }
    private struct Conversations: Decodable {
        let conversations: [Message]
        let more: Bool
        let head, epoch: Int64
        let next_cursor: String
    }

    private func send<T: Decodable & Sendable>(_ path: String, token: String? = nil,
                                               parameters: [String: String] = [:],
                                               body: Data? = nil) async throws -> T {
        let request = try origin.request(path: path, parameters: parameters, token: token, body: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            let mapped = HubError.transport(error)
            if mapped == .offline && origin.local { throw HubError.localNetwork }
            throw mapped
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw HubError.invalidResponse }
        let decoder = JSONDecoder()
        guard http.statusCode == 200 else {
            let code = (try? decoder.decode(ErrorResponse.self, from: data))?.error ?? ""
            throw HubError.response(status: http.statusCode, code: code, login: path == "/api/login")
        }
        guard let result = try? decoder.decode(T.self, from: data) else { throw HubError.invalidResponse }
        return result
    }

    func testConnection() async throws {
        let health: Status = try await send("/healthz")
        guard health.status == "ok" else { throw HubError.unavailable }
    }

    func login(name: String, password: String) async throws -> LoginResponse {
        guard !password.isEmpty else { throw HubError.invalidPassword }
        guard name.utf8.count <= 100, !name.contains("\0") else { throw HubError.invalidName }
        let body = try JSONEncoder().encode(LoginBody(name: name, password: password))
        return try await send("/api/login", body: body)
    }

    func me(token: String) async throws -> HubInfo {
        try await send("/api/me", token: token)
    }

    func logout(token: String) async throws {
        let response: ResultOK = try await send("/api/logout", token: token, body: Data("{}".utf8))
        guard response.ok else { throw HubError.invalidResponse }
    }

    func socket(token: String) throws -> URLSessionWebSocketTask {
        let request = try origin.request(path: "/api/ws", token: token, socket: true)
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 4096
        return socket
    }

    func serverTime(token: String) async throws -> Int64 {
        let response: ServerTime = try await send("/api/settings", token: token)
        guard response.server_time > 0 else { throw HubError.invalidResponse }
        return response.server_time
    }

    func sync(token: String, after: Int64, limit: Int = 100) async throws -> SyncPage {
        try await send("/api/sync", token: token, parameters: ["after": String(after), "limit": String(limit)])
    }

    func analysis(token: String, after: Int64) async throws -> AnalysisPage {
        try await send("/api/analysis", token: token, parameters: ["after": String(after), "limit": "200"])
    }

    func metadata(token: String, since: Int64) async throws -> MetadataPage {
        try await send("/api/metadata", token: token, parameters: ["since": String(since)])
    }

    func reads(token: String, parameters: [String: String]) async throws -> ReadPage {
        try await send("/api/read-state", token: token, parameters: parameters)
    }

    func mark(token: String, intent: ReadIntent) async throws -> ReadReceipt {
        guard !intent.sender.isEmpty, intent.messageID > 0, intent.expectedEpoch > 0 else {
            throw HubError.staleAction
        }
        return try await send("/api/messages/read", token: token, body: JSONEncoder().encode(intent))
    }

    func counts(token: String, query: MessageQuery) async throws -> [String: Int64] {
        var parameters = query.parameters
        parameters.removeValue(forKey: "group")
        let response: Counts = try await send("/api/analysis/counts", token: token, parameters: parameters)
        return response.counts
    }

    func conversations(token: String, query: MessageQuery, cursor: String?) async throws -> ReaderPage {
        var parameters = query.parameters
        parameters["cursor"] = cursor
        parameters["limit"] = "50"
        let page: Conversations = try await send("/api/conversations", token: token, parameters: parameters)
        guard page.epoch > 0, page.head >= 0, !page.more || (!page.next_cursor.isEmpty &&
            !page.conversations.isEmpty && page.next_cursor != cursor) else { throw HubError.invalidResponse }
        for row in page.conversations { try row.validate() }
        return ReaderPage(messages: page.conversations, more: page.more,
                          nextCursor: page.more ? page.next_cursor : nil, head: page.head,
                          epoch: page.epoch, cached: false)
    }

    func messages(token: String, query: MessageQuery, before: Int64?) async throws -> ReaderPage {
        var parameters = query.parameters
        parameters["before"] = before.map(String.init)
        parameters["limit"] = "50"
        let page: Messages = try await send("/api/messages", token: token, parameters: parameters)
        for row in page.messages {
            try row.validate()
            guard row.id != before else { throw HubError.invalidResponse }
        }
        return ReaderPage(messages: page.messages, more: page.messages.count == 50,
                          nextCursor: nil, head: nil, epoch: page.epoch, cached: false)
    }
}
