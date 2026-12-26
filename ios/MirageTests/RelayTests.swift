import CryptoKit
import Network
import SignalKit
import Synchronization
import XCTest
@testable import Mirage

/// Answers over HTTP and keeps its connections open, as the relay does. The test decides when each byte goes.
final class SlowRelay: Sendable {
    struct Exchange: Sendable {
        let path: String
        let length: Int
        fileprivate let connection: NWConnection

        func send(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { sent.resume(throwing: error) } else { sent.resume() }
                })
            }
        }

        func start(_ status: Int = 200, type: String = "application/json", length: Int? = nil) async throws {
            let body = length.map { "Content-Length: \($0)" } ?? "Transfer-Encoding: chunked"
            try await send(Data("HTTP/1.1 \(status) Answer\r\nContent-Type: \(type)\r\n\(body)\r\n\r\n".utf8))
        }

        /// Part of a body that doesn't say how long it will be. An empty one ends it.
        func chunk(_ data: Data = Data()) async throws {
            try await send(Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8))
        }

        func empty() async throws { try await send(Data("HTTP/1.1 204 Answer\r\n\r\n".utf8)) }
    }

    typealias Answer = @Sendable (Exchange) async throws -> Void
    private let listener: NWListener
    private let opened = Mutex<[NWConnection]>([])
    var connections: Int { opened.withLock { $0.count } }

    /// `pause` is how long to wait before each piece of a request is read.
    init(pause: Duration? = nil, answer: @escaping Answer) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in
            opened.withLock { $0.append(connection) }
            connection.start(queue: .global())
            Task {
                defer { connection.cancel() }
                var bytes = Data()
                // Until the other side closes it.
                while let request = try? await Self.request(on: connection, &bytes, pause: pause) {
                    guard (try? await answer(request)) != nil else { break }
                }
            }
        }
    }

    func start() async throws -> URL {
        let (states, reached) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { reached.yield($0) }
        listener.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        return try XCTUnwrap(URL(string: "http://127.0.0.1:\(XCTUnwrap(listener.port).rawValue)"))
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.cancel()
        opened.withLock { $0.forEach { $0.cancel() } }
    }

    private static func request(on connection: NWConnection, _ bytes: inout Data, pause: Duration?) async throws -> Exchange {
        while true {
            if let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                var received = bytes.count - end.upperBound
                // Counted, not kept.
                while received < length {
                    if let pause { try await Task.sleep(for: pause) }
                    received += try await receive(on: connection).count
                }
                bytes = Data()
                return Exchange(path: String(lines[0].split(separator: " ")[1]), length: received, connection: connection)
            }
            bytes += try await receive(on: connection)
        }
    }

    private static func receive(on connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { next in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                if let data { next.resume(returning: data) }
                else { next.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
            }
        }
    }
}

private extension Relay {
    func downloadPicture(to file: URL, limit: Int = 1_000) async throws -> PictureDigest {
        try await download(.fetchContent, ["deliveryID": "1"], to: file, limit: limit)
    }
}

final class RelayTests: XCTestCase {
    private let account = Account(card: Card(id: UUID(), identityKey: Data()), credential: Data([1]), pending: [])

    private func relay(_ base: URL) throws -> Relay { try Relay(base: base).authenticated(account) }

    private func request(_ route: Route, to base: URL, body: Data = Data("{}".utf8)) -> URLRequest {
        var http = URLRequest(url: base.appending(path: "v1").appending(path: route.rawValue))
        http.httpMethod = "POST"
        http.httpBody = body
        return http
    }

    private func assertFails(_ what: String, with matches: (Error) -> Bool, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Went on: \(what)")
        } catch { XCTAssertTrue(matches(error), "\(what): \(error)") }
    }

    func testRequestsShareOneConnection() async throws {
        let server = try SlowRelay { try await $0.empty() }
        defer { server.stop() }
        let base = try await server.start()
        // Every sync makes its own copy of the relay.
        for _ in 0..<3 { _ = try await relay(base).post(.ack, ["deliveryID": "1"], as: Empty.self) }
        XCTAssertEqual(server.connections, 1)
        // The one from before the app was suspended may be dead.
        Relay.disconnect()
        for _ in 0..<2 { _ = try await relay(base).post(.ack, ["deliveryID": "1"], as: Empty.self) }
        XCTAssertEqual(server.connections, 2)
    }

    func testLeavingEndsNoRequest() async throws {
        let asked = AsyncStream<Void>.makeStream(), released = AsyncStream<Void>.makeStream()
        let server = try SlowRelay { request in
            asked.continuation.yield()
            for await _ in released.stream { break }
            try await request.empty()
        }
        defer { server.stop() }
        let relay = try await relay(server.start())
        async let reply = relay.post(.ack, ["deliveryID": "1"], as: Empty.self)
        for await _ in asked.stream { break }
        Relay.disconnect()
        released.continuation.yield()
        _ = try await reply
    }

    /// The credential goes nowhere else.
    func testARedirectionIsNotFollowed() async throws {
        let paths = Mutex<[String]>([])
        let server = try SlowRelay { request in
            paths.withLock { $0.append(request.path) }
            try await request.send(Data("HTTP/1.1 307 Answer\r\nLocation: /elsewhere\r\nContent-Length: 0\r\n\r\n".utf8))
        }
        defer { server.stop() }
        let relay = try await relay(server.start())
        await assertFails("Redirected", with: { if case Relay.Failure.status(307) = $0 { true } else { false } }) {
            _ = try await relay.post(.ack, ["deliveryID": "1"], as: Empty.self)
        }
        XCTAssertEqual(paths.withLock { $0 }, ["/v1/ack"])
    }

    func testAReplyArrivesWholeUpToItsLimit() async throws {
        let limit = VideoManifest.partSize
        for (extra, announced) in [(0, false), (0, true), (1, false), (1, true)] {
            let part = Data((0..<limit + extra).map { UInt8(truncatingIfNeeded: $0 / 1_000) })
            let server = try SlowRelay { request in
                try await request.start(type: "application/octet-stream", length: announced ? part.count : nil)
                var rest = part[...]
                while !rest.isEmpty {
                    let next = Data(rest.prefix(300_000))
                    rest = rest.dropFirst(next.count)
                    if announced { try await request.send(next) } else { try await request.chunk(next) }
                }
                if !announced { try await request.chunk() }
            }
            defer { server.stop() }
            let relay = try await relay(server.start()), name = "\(extra) more, announced: \(announced)"
            if extra == 0 {
                let read = try await relay.readPart(deliveryID: UUID(), index: 0)
                XCTAssertTrue(read == part, name)
            } else {
                await assertFails(name, with: { if case Relay.Failure.invalidResponse = $0 { true } else { false } }) {
                    _ = try await relay.readPart(deliveryID: UUID(), index: 0)
                }
            }
        }
    }

    func testAnUploadSaysHowFarItIs() async throws {
        let received = Mutex(0)
        let server = try SlowRelay { request in
            received.withLock { $0 = request.length }
            try await request.empty()
        }
        defer { server.stop() }
        let heard = Mutex<[Int64]>([]), part = Data(count: VideoManifest.partSize)
        // Two at once each hear only about themselves.
        let relay = try await relay(server.start())
        async let other: Void = relay.uploadPart(Data(count: 1_000), uploadID: UUID(), index: 1) { XCTAssertLessThanOrEqual($0, 1_000) }
        try await relay.uploadPart(part, uploadID: UUID(), index: 0) { sent in heard.withLock { $0.append(sent) } }
        try await other
        let numbers = heard.withLock { $0 }
        XCTAssertEqual(numbers.last, Int64(part.count))
        XCTAssertEqual(numbers, numbers.sorted())
    }

    func testARequestWaitsForAsLongAsSomethingComes() async throws {
        let configuration = Relay.session(patience: 30).configuration
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 30)
        XCTAssertGreaterThanOrEqual(configuration.timeoutIntervalForResource, 15 * 60)
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)

        // The same with one second instead of thirty: a piece every third of it, twelve times.
        let session = Relay.session(patience: 1)
        defer { session.invalidateAndCancel() }
        let server = try SlowRelay { request in
            try await request.start()
            let stops = request.path.hasSuffix(Route.fetch.rawValue)
            for index in 0..<(stops ? 3 : 12) {
                try await request.chunk(Data([UInt8(index)]))
                try await Task.sleep(for: .seconds(1.0 / 3))
            }
            // One that has stopped keeps its connection.
            if !stops { try await request.chunk() }
        }
        defer { server.stop() }
        let base = try await server.start(), clock = ContinuousClock()
        let slow = clock.now
        let (status, data) = try await Relay.perform(request(.list, to: base), in: session)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(data, Data(0..<12))
        XCTAssertGreaterThan(clock.now - slow, .seconds(3))
        let stopped = clock.now
        await assertFails("Nothing more came", with: { ($0 as? URLError)?.code == .timedOut }) {
            _ = try await Relay.perform(request(.fetch, to: base), in: session)
        }
        XCTAssertLessThan(clock.now - stopped, .seconds(10))
    }

    /// The other way round: a part may take longer than that to go up.
    func testAnUploadGoesOnForAsLongAsTheRelayTakesIt() async throws {
        let session = Relay.session(patience: 2)
        defer { session.invalidateAndCancel() }
        let server = try SlowRelay(pause: .milliseconds(250)) { try await $0.empty() }
        defer { server.stop() }
        let started = ContinuousClock.now
        let (status, _) = try await Relay.perform(request(.videoPart, to: server.start(), body: Data(count: 24 << 20)), in: session)
        XCTAssertEqual(status, 204)
        XCTAssertGreaterThan(.now - started, .seconds(3))
    }

    func testARequestEndsWithItsTask() async throws {
        let asked = AsyncStream<Void>.makeStream()
        let server = try SlowRelay { request in
            try await request.start()
            asked.continuation.yield()
        }
        defer { server.stop() }
        let relay = try await relay(server.start())
        let task = Task { try await relay.post(.list, Empty(), as: Empty.self) }
        for await _ in asked.stream { break }
        task.cancel()
        await assertFails("Cancelled", with: { ($0 as? URLError)?.code == .cancelled }) { _ = try await task.value }
        for _ in 0..<20 {
            let late = Task {
                while !Task.isCancelled { await Task.yield() }
                _ = try await relay.post(.list, Empty(), as: Empty.self)
            }
            late.cancel()
            await assertFails("Cancelled before it began", with: { ($0 as? URLError)?.code == .cancelled }) { try await late.value }
        }
    }

    /// The extension has little memory, so the reply has to end at its header and not once all of it is here.
    func testASmallerLimitEndsAReplyAtItsHeader() async throws {
        for (length, isTooLong) in [(131_072, false), (131_073, true)] {
            let server = try SlowRelay { request in
                try await request.start(length: length)
                try await request.send(Data("{}".utf8))
                // The rest never comes.
                throw CancellationError()
            }
            defer { server.stop() }
            let relay = try await relay(server.start())
            await assertFails("\(length) bytes", with: { error in
                if case Relay.Failure.invalidResponse = error { isTooLong } else { !isTooLong && error is URLError }
            }) { _ = try await relay.post(.fetch, ["deliveryID": "1"], as: Empty.self, limit: 131_072) }
        }
    }

    // MARK: Into a file

    private func emptyFile() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func waitUntil(_ file: URL, holds count: Int) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while try Data(contentsOf: file).count < count, .now < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try Data(contentsOf: file).count, count)
    }

    func testADownloadIsInItsFileWhileMoreIsComing() async throws {
        let picture = Data((0..<PhotoCodec.maximumCiphertextBytes).map { UInt8(truncatingIfNeeded: $0 / 1_000) })
        let first = Data(picture.prefix(1_000_000)), rest = Data(picture.dropFirst(first.count))
        let released = AsyncStream<Void>.makeStream(), paths = Mutex<[String]>([])
        let server = try SlowRelay { request in
            paths.withLock { $0.append(request.path) }
            try await request.start(type: "application/octet-stream", length: picture.count)
            try await request.send(first)
            for await _ in released.stream { break }
            try await request.send(rest)
        }
        defer { server.stop() }
        let relay = try await relay(server.start()), file = try emptyFile()
        let task = Task { try await relay.downloadPicture(to: file, limit: picture.count) }
        try await waitUntil(file, holds: first.count)
        released.continuation.yield()
        let digest = try await task.value
        XCTAssertEqual(digest, PictureDigest(sha256: Data(SHA256.hash(data: picture)), count: picture.count))
        XCTAssertTrue(try Data(contentsOf: file) == picture)
        XCTAssertEqual(paths.withLock { $0 }, ["/v1/fetch-content"])
    }

    func testADownloadThatFailsLeavesNoFile() async throws {
        func isInvalid(_ error: Error) -> Bool { if case Relay.Failure.invalidResponse = error { true } else { false } }
        func isGone(_ error: Error) -> Bool { if case Relay.Failure.status(404) = error { true } else { false } }
        func isLost(_ error: Error) -> Bool { error is URLError }
        let type = "application/octet-stream"
        let cases: [(String, SlowRelay.Answer, (Error) -> Bool)] = [
            ("too long, as it says", {
                try await $0.start(type: type, length: 1_001)
                try await $0.send(Data(count: 1_001))
            }, isInvalid),
            // One that breaks off would look complete, and its photo would be put off as a wrong one.
            ("doesn't say how long it is", {
                try await $0.start(type: type)
                try await $0.chunk(Data(count: 900))
                try await $0.chunk()
            }, isInvalid),
            ("gone", { try await $0.start(404, length: 0) }, isGone),
            ("a page of the network that this phone is in", {
                try await $0.start(type: "text/html", length: 100)
                try await $0.send(Data(count: 100))
            }, isInvalid),
            ("ends midway", {
                try await $0.start(type: type, length: 1_000)
                try await $0.send(Data(count: 500))
                throw CancellationError()
            }, isLost)
        ]
        for (name, answer, isExpected) in cases {
            let server = try SlowRelay(answer: answer)
            defer { server.stop() }
            let relay = try await relay(server.start()), file = try emptyFile()
            await assertFails(name, with: isExpected) { _ = try await relay.downloadPicture(to: file) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), name)
        }
    }

    func testADownloadEndsWithItsTask() async throws {
        let server = try SlowRelay { request in
            try await request.start(type: "application/octet-stream", length: 1_000)
            try await request.send(Data(count: 600))
        }
        defer { server.stop() }
        let relay = try await relay(server.start()), file = try emptyFile()
        let task = Task { try await relay.downloadPicture(to: file) }
        try await waitUntil(file, holds: 600)
        task.cancel()
        await assertFails("Cancelled", with: { ($0 as? URLError)?.code == .cancelled }) { _ = try await task.value }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
