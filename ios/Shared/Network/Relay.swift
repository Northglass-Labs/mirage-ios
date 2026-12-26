import CryptoKit
import Foundation
import Synchronization

enum Route: String, Sendable {
    case enroll, publish, count, claim, send, list, fetch, ack, mute, push
    case fetchContent = "fetch-content"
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
        case .publish, .send, .groupSend, .ack, .mute, .push, .videoPart, .videoCancel: 204
        default: 200
        }
    }

    /// The relay compares the time in these with its own. It answers 409, as it does to other conflicts.
    var hasDeadline: Bool {
        [.send, .groupAdmit, .groupSend, .groupTimer, .videoReserve, .videoCommit].contains(self)
    }
}

struct Empty: Codable, Sendable {}

/// Takes one reply in the pieces it comes in, and stops at its limit. It follows no redirection.
private final class ReplyDelegate: NSObject, URLSessionDataDelegate {
    private struct Reply {
        var status = 0
        var data = Data()
        var refusal: Error?
        var waiting: CheckedContinuation<(Int, Data), Error>?
        /// It ended before anyone waited, as its task was cancelled by then.
        var result: Result<(Int, Data), Error>?
    }
    private let maximum: Int
    private let sent: (@Sendable (Int64) -> Void)?
    /// Gets each piece of the body, and the reply then has none of it. It keeps to the limit itself.
    private let take: (@Sendable (Data) throws -> Void)?
    /// Looks at the reply before any of its body.
    private let check: @Sendable (HTTPURLResponse) throws -> Void
    private let reply = Mutex(Reply())

    init(maximum: Int, sent: (@Sendable (Int64) -> Void)?, take: (@Sendable (Data) throws -> Void)?,
         check: @escaping @Sendable (HTTPURLResponse) throws -> Void) {
        self.maximum = maximum
        self.sent = sent
        self.take = take
        self.check = check
    }

    func run(_ task: URLSessionDataTask) async throws -> (Int, Data) {
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting in
                let result = reply.withLock { reply in
                    reply.waiting = waiting
                    return reply.result
                }
                if let result { waiting.resume(with: result) } else { task.resume() }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        sent?(totalBytesSent)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse, response.expectedContentLength <= maximum
            else { throw Relay.Failure.invalidResponse }
            try check(http)
            reply.withLock {
                $0.status = http.statusCode
                if take == nil { $0.data.reserveCapacity(max(0, Int(response.expectedContentLength))) }
            }
            completionHandler(.allow)
        } catch {
            reply.withLock { $0.refusal = error }
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let fits = reply.withLock { reply in
            guard reply.refusal == nil, data.count <= maximum - reply.data.count else {
                reply.refusal = reply.refusal ?? Relay.Failure.invalidResponse
                return false
            }
            guard let take else {
                reply.data.append(data)
                return true
            }
            do { try take(data) } catch { reply.refusal = error }
            return reply.refusal == nil
        }
        if !fits { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (waiting, result) = reply.withLock { reply in
            let result = (reply.refusal ?? error).map(Result.failure) ?? .success((reply.status, reply.data))
            reply.result = result
            return (reply.waiting, result)
        }
        waiting?.resume(with: result)
    }
}

/// What stands for a picture that is in a file and never in memory.
struct PictureDigest: Sendable, Equatable {
    let sha256: Data
    let count: Int
}

struct Relay: Sendable {
    enum Failure: Error { case invalidEndpoint, unauthorized, invalidResponse, status(Int) }
    /// Hears how much of a request body is on its way.
    @TaskLocal private static var bytesSent: (@Sendable (Int64) -> Void)?
    /// Hears when the relay refuses something that has to be sent in time, and how many seconds its clock was
    /// ahead of this phone's.
    @TaskLocal static var refused: (@Sendable (TimeInterval) -> Void)?
    typealias Transport = @Sendable (URLRequest) async throws -> (Int, Data)
    /// Hears from an open connection until the task that reads it ends.
    typealias Listener = @Sendable (URLRequest) -> AsyncThrowingStream<LiveEvent, Error>
    let base: URL
    private let transport: Transport
    /// Only then can a reply be taken piece by piece. Another transport has it whole.
    private let isNetwork: Bool
    private let listener: Listener?
    private var account: Account?
    /// Counts how often the relay has taken new keys of this phone.
    final class Tally: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        fileprivate func add() { count.withLock { $0 += 1 } }
    }
    var tally: Tally?

    init(base: URL, transport: Transport? = nil, listener: Listener? = nil) throws {
        var allowed = base.scheme == "https"
        #if DEBUG
        if base.scheme == "http", ["127.0.0.1", "[::1]"].contains(base.host) { allowed = true }
        #endif
        guard allowed, let host = base.host, !host.isEmpty, base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil else { throw Failure.invalidEndpoint }
        self.base = base
        self.transport = transport ?? { try await Self.perform($0) }
        isNetwork = transport == nil
        // Another transport has nothing to listen to unless it says so.
        self.listener = listener ?? (transport == nil ? LiveSocket.listen : nil)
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

    /// One for the process, so that requests share a connection instead of each opening its own.
    private static let shared = Mutex(session(patience: 30))

    /// Called when the app leaves. iOS can end the connections of an app that it suspends, and a POST that meets a
    /// dead one fails, as the system doesn't repeat it. So the first request after a return opens a new one. What is
    /// under way still ends on the old one.
    static func disconnect() {
        shared.withLock {
            $0.finishTasksAndInvalidate()
            $0 = session(patience: 30)
        }
    }

    /// A request may take as long as it needs while something still comes or goes. Without that for as many
    /// seconds as its `patience`, it fails.
    static func session(patience: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = patience
        // Only for a relay that never ends.
        configuration.timeoutIntervalForResource = 15 * 60
        return URLSession(configuration: configuration)
    }

    /// In the shared session, unless a test has its own. With `take`, the body goes there as it comes and isn't returned.
    static func perform(_ request: URLRequest, in session: URLSession? = nil, maximum: Int? = nil,
                        take: (@Sendable (Data) throws -> Void)? = nil) async throws -> (Int, Data) {
        let asked = Date(), refused = refused
        let delegate = ReplyDelegate(maximum: maximum ?? limit(request), sent: bytesSent, take: take) { http in
            if http.statusCode == 409, let refused, let route = request.url.flatMap({ Route(rawValue: $0.lastPathComponent) }),
               route.hasDeadline, let time = http.value(forHTTPHeaderField: "Date").flatMap(date) {
                // The answer may have waited for a phone that slept, so any moment since the request is right.
                refused(time < asked ? time.timeIntervalSince(asked) : max(0, time.timeIntervalSinceNow))
            }
            if [Route.videoRead, .fetchContent].contains(where: { $0.rawValue == request.url?.lastPathComponent }),
               http.statusCode == 200, http.mimeType != "application/octet-stream" { throw Failure.invalidResponse }
            // One that breaks off would look complete, and what doesn't fit its packet isn't tried again for a while.
            if take != nil, http.statusCode == 200, http.expectedContentLength < 0 { throw Failure.invalidResponse }
        }
        // An invalidated session takes no new task, so it must not be replaced in between.
        return try await delegate.run(session?.dataTask(with: request) ?? shared.withLock { $0.dataTask(with: request) })
    }

    /// The only format that HTTP allows today.
    private static func date(_ header: String) -> Date? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return format.date(from: header)
    }

    private func request(_ route: Route, contentType: String = "application/json") throws -> URLRequest {
        var http = URLRequest(url: base.appending(path: "v1").appending(path: route.rawValue))
        http.httpMethod = "POST"
        http.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if route != .enroll { try authorize(&http) }
        return http
    }

    private func request(_ route: Route, body: some Encodable) throws -> URLRequest {
        var http = try request(route)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        http.httpBody = try encoder.encode(body)
        return http
    }

    private func authorize(_ http: inout URLRequest) throws {
        guard let account, !account.enrollmentPending else { throw Failure.unauthorized }
        http.setValue(account.card.id.uuidString.lowercased(), forHTTPHeaderField: "X-Mirage-Device")
        http.setValue("Bearer " + account.credential.base64EncodedString(), forHTTPHeaderField: "Authorization")
    }

    /// Says when to sync, for as long as someone reads it. Nil if this relay can't.
    func live() throws -> AsyncThrowingStream<LiveEvent, Error>? {
        guard let listener else { return nil }
        guard var parts = URLComponents(url: base.appending(path: "v1/live"), resolvingAgainstBaseURL: false)
        else { throw Failure.invalidEndpoint }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        guard let url = parts.url else { throw Failure.invalidEndpoint }
        var http = URLRequest(url: url)
        try authorize(&http)
        return listener(http)
    }

    private func transmit(_ http: URLRequest, route: Route, limit: Int? = nil) async throws -> Data {
        let (status, data) = try await limit != nil && isNetwork ? Self.perform(http, maximum: limit) : transport(http)
        guard status == route.status else { throw Failure.status(status) }
        if route == .publish { tally?.add() }
        guard data.count <= limit ?? Self.limit(http), status != 204 || data.isEmpty else { throw Failure.invalidResponse }
        return data
    }

    /// `limit` is for a caller that expects a smaller reply than the route can give.
    func post<Request: Encodable, Response: Decodable>(
        _ route: Route, _ request: Request, as type: Response.Type, limit: Int? = nil
    ) async throws -> Response {
        let data = try await transmit(self.request(route, body: request), route: route, limit: limit)
        return try JSONDecoder().decode(type, from: route.status == 204 ? Data("{}".utf8) : data)
    }

    /// Writes the reply to `file` as it comes, hashing it in pieces. Stops past `limit` bytes. The file has to be there
    /// already, and whoever made it chose its protection. If this fails, it is gone.
    func download(_ route: Route, _ request: some Encodable, to file: URL, limit: Int) async throws -> PictureDigest {
        do {
            let http = try self.request(route, body: request), handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            // The digest is of everything in the file.
            try handle.truncate(atOffset: 0)
            let written = Mutex((hash: SHA256(), count: 0))
            let take: @Sendable (Data) throws -> Void = { piece in
                try written.withLock { written in
                    guard piece.count <= limit - written.count else { throw Failure.invalidResponse }
                    try handle.write(contentsOf: piece)
                    written.hash.update(data: piece)
                    written.count += piece.count
                }
            }
            let (status, whole) = try await isNetwork ? Self.perform(http, maximum: limit, take: take) : transport(http)
            guard status == route.status else { throw Failure.status(status) }
            // Empty if it came over the network.
            for start in stride(from: whole.startIndex, to: whole.endIndex, by: 65_536) {
                try take(whole[start..<min(start + 65_536, whole.endIndex)])
            }
            return written.withLock { PictureDigest(sha256: Data($0.hash.finalize()), count: $0.count) }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func uploadPart(_ bytes: Data, uploadID: UUID, index: Int,
                    sent: (@Sendable (Int64) -> Void)? = nil) async throws {
        guard (0..<VideoManifest.maximumParts).contains(index),
              bytes.count > VideoManifest.overhead, bytes.count <= VideoManifest.partSize
        else { throw VideoParts.Failure.invalidPart }
        var http = try request(.videoPart, contentType: "application/octet-stream")
        http.httpBody = bytes
        http.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
        http.setValue(uploadID.relayID, forHTTPHeaderField: "X-Mirage-Upload")
        http.setValue(String(index), forHTTPHeaderField: "X-Mirage-Part")
        _ = try await Self.$bytesSent.withValue(sent) { try await transmit(http, route: .videoPart) }
    }

    func readPart(deliveryID: UUID, index: Int) async throws -> Data {
        struct Read: Encodable { let deliveryID: String; let index: Int }
        guard (0..<VideoManifest.maximumParts).contains(index) else { throw VideoParts.Failure.invalidPart }
        var http = try request(.videoRead)
        http.httpBody = try JSONEncoder().encode(Read(deliveryID: deliveryID.relayID, index: index))
        return try await transmit(http, route: .videoRead)
    }
}
