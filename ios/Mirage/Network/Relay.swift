import Foundation

enum Route: String, Sendable {
    case enroll, publish, count, claim, send, list, fetch, ack
    case groupChange = "group-change"
    case groupList = "group-list"
    case groupRead = "group-read"
    case groupAdmit = "group-admit"
    case groupSend = "group-send"
    case groupTimer = "group-timer"

    var status: Int {
        switch self {
        case .enroll: 201
        case .publish, .send, .groupSend, .ack: 204
        default: 200
        }
    }
}

struct Empty: Codable, Sendable {}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

struct Relay: Sendable {
    enum Failure: Error { case invalidEndpoint, unauthorized, invalidResponse, status(Int) }
    typealias Transport = @Sendable (URLRequest) async throws -> (Int, Data)
    private let base: URL
    private let transport: Transport
    private var account: Account?

    init(base: URL, transport: Transport? = nil) throws {
        var allowed = base.scheme == "https"
        #if DEBUG
        if base.scheme == "http", ["127.0.0.1", "[::1]"].contains(base.host) { allowed = true }
        #endif
        guard allowed, let host = base.host, !host.isEmpty, base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil else { throw Failure.invalidEndpoint }
        self.base = base
        self.transport = transport ?? Self.perform
    }

    func authenticated(_ account: Account) -> Relay {
        var copy = self
        copy.account = account
        return copy
    }

    private static func limit(_ request: URLRequest) -> Int {
        request.url?.lastPathComponent == "fetch" ? 8_388_608 : 65_536
    }

    private static func perform(_ request: URLRequest) async throws -> (Int, Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 90
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        let maximum = limit(request)
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= maximum else {
            throw Failure.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximum else { throw Failure.invalidResponse }
            data.append(byte)
        }
        return (http.statusCode, data)
    }

    func post<Request: Encodable, Response: Decodable>(
        _ route: Route, _ request: Request, as type: Response.Type
    ) async throws -> Response {
        var http = URLRequest(url: base.appending(path: "v1").appending(path: route.rawValue))
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if route != .enroll {
            guard let account, account.invite == nil else { throw Failure.unauthorized }
            http.setValue(account.card.id.uuidString.lowercased(), forHTTPHeaderField: "X-Mirage-Device")
            http.setValue("Bearer " + account.credential.base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        http.httpBody = try encoder.encode(request)
        let (status, data) = try await transport(http)
        guard status == route.status else { throw Failure.status(status) }
        guard data.count <= Self.limit(http), status != 204 || data.isEmpty else { throw Failure.invalidResponse }
        return try JSONDecoder().decode(type, from: status == 204 ? Data("{}".utf8) : data)
    }
}
