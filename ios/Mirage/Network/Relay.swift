import Foundation

enum Route: String, Sendable {
    case enroll, publish, count, claim, send, list, fetch, ack
    case groupChange = "group-change"
    case groupList = "group-list"
    case groupRead = "group-read"
    case groupAdmit = "group-admit"
    case groupSend = "group-send"
    case groupTimer = "group-timer"
    case videoCapability = "video-capability"
    case videoReserve = "video-reserve"
    case videoStatus = "video-status"
    case videoPart = "video-part"
    case videoCommit = "video-commit"
    case videoRead = "video-read"
    case videoCancel = "video-cancel"

    var status: Int {
        switch self {
        case .enroll: 201
        case .publish, .send, .groupSend, .ack, .videoPart, .videoCancel: 204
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
    let base: URL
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
        switch request.url?.lastPathComponent {
        case Route.fetch.rawValue: 8_388_608
        case Route.videoRead.rawValue: VideoManifest.partSize
        default: 65_536
        }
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
        if request.url?.lastPathComponent == Route.videoRead.rawValue, http.statusCode == 200,
           http.mimeType != "application/octet-stream" { throw Failure.invalidResponse }
        var data = Data(capacity: max(0, Int(response.expectedContentLength)))
        for try await byte in bytes {
            guard data.count < maximum else { throw Failure.invalidResponse }
            data.append(byte)
        }
        return (http.statusCode, data)
    }

    private func request(_ route: Route, contentType: String = "application/json") throws -> URLRequest {
        var http = URLRequest(url: base.appending(path: "v1").appending(path: route.rawValue))
        http.httpMethod = "POST"
        http.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if route != .enroll {
            guard let account, !account.enrollmentPending else { throw Failure.unauthorized }
            http.setValue(account.card.id.uuidString.lowercased(), forHTTPHeaderField: "X-Mirage-Device")
            http.setValue("Bearer " + account.credential.base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        return http
    }

    private func transmit(_ http: URLRequest, route: Route) async throws -> Data {
        let (status, data) = try await transport(http)
        guard status == route.status else { throw Failure.status(status) }
        guard data.count <= Self.limit(http), status != 204 || data.isEmpty else { throw Failure.invalidResponse }
        return data
    }

    func post<Request: Encodable, Response: Decodable>(
        _ route: Route, _ request: Request, as type: Response.Type
    ) async throws -> Response {
        var http = try self.request(route)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        http.httpBody = try encoder.encode(request)
        let data = try await transmit(http, route: route)
        return try JSONDecoder().decode(type, from: route.status == 204 ? Data("{}".utf8) : data)
    }

    func uploadPart(_ bytes: Data, uploadID: UUID, index: Int) async throws {
        guard (0..<VideoManifest.maximumParts).contains(index),
              bytes.count > VideoManifest.overhead, bytes.count <= VideoManifest.partSize
        else { throw VideoParts.Failure.invalidPart }
        var http = try request(.videoPart, contentType: "application/octet-stream")
        http.httpBody = bytes
        http.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
        http.setValue(uploadID.relayID, forHTTPHeaderField: "X-Mirage-Upload")
        http.setValue(String(index), forHTTPHeaderField: "X-Mirage-Part")
        _ = try await transmit(http, route: .videoPart)
    }

    func readPart(deliveryID: UUID, index: Int) async throws -> Data {
        struct Read: Encodable { let deliveryID: String; let index: Int }
        guard (0..<VideoManifest.maximumParts).contains(index) else { throw VideoParts.Failure.invalidPart }
        var http = try request(.videoRead)
        http.httpBody = try JSONEncoder().encode(Read(deliveryID: deliveryID.relayID, index: index))
        return try await transmit(http, route: .videoRead)
    }
}
