import SignalKit
import Synchronization
import UserNotifications
import XCTest
@testable import Mirage

/// What the notification extension does around its pass, run here by the app. `PushPassTests` has the pass itself.
@MainActor
final class PushReceiverTests: XCTestCase {
    private let namespaces = (0..<4).map { _ in UUID() }
    private let mail = ReactionRelay()
    /// As the App Group's folder on a phone: the store's folder is in it, and the files of the lock.
    private let container = URL.applicationSupportDirectory.appending(path: UUID().uuidString)
    private let store = UUID()
    private var location: StoreLocation { StoreLocation(directory: container.appending(path: store.uuidString), keychainGroup: nil) }
    private var database: URL { location.directory.appending(path: "store.sqlite") }
    private var key: DeviceKey { DeviceKey(account: store.uuidString) }
    private let address = URL(string: "https://fixture.invalid")!

    override func tearDown() async throws {
        key.rollbackCreation()
        try? FileManager.default.removeItem(at: container)
        for id in namespaces {
            DeviceKey(account: id.uuidString).rollbackCreation()
            try? FileManager.default.removeItem(at: StoreLocation.namespace(id).directory)
        }
    }

    // MARK: Setup

    /// B has one unread text from A. B's app was left: its store lies in the container, and nobody has it open.
    private func left(at address: URL? = nil) async throws -> (GroupPhone, GroupPhone) {
        await mail.groups.listAttachments()
        let all = try await mail.groups.phones(namespaces)
        // This relay knows everyone's version. A receipt needs that.
        let phones = try [all.0, all.1].map { phone in
            GroupPhone(namespace: phone.namespace, card: phone.card, vault: phone.vault,
                       relay: try Relay(base: phone.relay.base) { [mail] in try await mail.respond($0) })
        }
        let (a, b) = (phones[0], phones[1])
        try await text("Before", from: a, to: b)
        for phone in [b, a] { try await phone.sync() }
        let state = try await b.state(), address = address ?? self.address
        // As the app does on a launch.
        let app = try Vault(location: location, moving: nil), lock = RelayLock(directory: location.lockDirectory)
        try await lock.takeForApp()
        try await app.transaction { stored in
            stored = state
            stored.relayAddress = address
        }
        await app.cutLogNow()
        await app.close()
        lock.release()
        return (a, b)
    }

    private func text(_ body: String, from sender: GroupPhone, to recipient: GroupPhone) async throws {
        _ = try await sender.exchange.sendText(body, to: recipient.id, expectedPolicy: .initial)
        try await sender.sync()
    }

    /// What B's app finds when it is back.
    private func stored() async throws -> LocalState {
        let vault = try Vault(location: location, recovers: false), state = try await vault.inspect { state, _ in state }
        await vault.close()
        return state
    }

    private func change(_ body: @Sendable (inout LocalState) throws -> Void) async throws {
        let vault = try Vault(location: location, recovers: false)
        try await vault.transaction(body)
        await vault.cutLogNow()
        await vault.close()
    }

    private func texts() async throws -> Set<String> {
        Set(try await stored().history.values.compactMap { if case .text(let text) = $0.content { text } else { nil } })
    }

    private func line(_ answer: @escaping Line.Answer = { _ in nil }) -> Line {
        Line({ [mail] in try await mail.respond($0) }, answer: answer)
    }

    private func receive(_ line: Line, deviceKey: DeviceKey? = nil, for time: Duration = .seconds(60),
                         stop: @escaping @Sendable () -> Bool = { false }) async -> Int? {
        await PushReceiver.receive(location: location, deviceKey: deviceKey, deadline: .now + time, stop: stop) {
            try await line.respond($0)
        }
    }

    private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Never \(what)", line: line)
    }

    /// Everything in the container, each file with its size, its number and when it was written, and the key.
    private func traces() throws -> [String: String] {
        var traces = ["key": try key.load().map { $0.withUnsafeBytes { Data($0).base64EncodedString() } } ?? "none"]
        guard FileManager.default.fileExists(atPath: container.path) else { return traces }
        traces["container"] = "here"
        for name in try FileManager.default.subpathsOfDirectory(atPath: container.path) {
            let file = try FileManager.default.attributesOfItem(atPath: container.appending(path: name).path)
            guard file[.type] as? FileAttributeType != .typeDirectory else {
                traces[name] = "folder"
                continue
            }
            let written = try XCTUnwrap(file[.modificationDate] as? Date).timeIntervalSince1970
            traces[name] = "\(file[.size] ?? "") \(file[.systemFileNumber] ?? "") \(written)"
        }
        return traces
    }

    private func isFree() -> Bool {
        let lock = RelayLock(directory: location.lockDirectory)
        defer { lock.release() }
        return lock.tryForExtension()
    }

    /// iOS can suspend the extension from now on. The log goes with the last one who has the database open.
    private func assertIsOver(_ lines: Line..., name: String = "", line: UInt = #line) async throws {
        XCTAssertTrue(isFree(), "\(name): the lock", line: line)
        let traces = try traces(), requests = lines.map(\.routes)
        XCTAssertNil(traces["\(store.uuidString)/store.sqlite-wal"], "\(name): the store is open", line: line)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try self.traces(), traces, name, line: line)
        XCTAssertEqual(lines.map(\.routes), requests, name, line: line)
    }

    // MARK: What it leaves alone

    /// A push can come before the first launch, and before the app has moved the store of an older build. A folder, a
    /// lock or a key that the extension made would then be in the app's way.
    func testWithoutADatabaseNothingIsMade() async throws {
        let line = line()
        for (name, prepare) in [
            ("no container", {}),
            ("an empty container", { [container] in
                try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
            }),
            ("a folder without a database", { [location] in
                try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
            })
        ] as [(String, () throws -> Void)] {
            try prepare()
            let before = try traces(), unread = await receive(line)
            XCTAssertNil(unread, name)
            XCTAssertEqual(try traces(), before, name)
            XCTAssertEqual(before["key"], "none")
        }
        XCTAssertEqual(line.routes, [])
    }

    func testAStoreThatIsNotForItStaysClosed() async throws {
        let (a, b) = try await left(), line = line()
        try await text("Hello", from: a, to: b)
        let app = RelayLock(directory: location.lockDirectory), other = RelayLock(directory: location.lockDirectory)
        var locked = key
        // Before the first unlock.
        locked.copy = { _, _ in errSecInteractionNotAllowed }
        func check(_ name: String, deviceKey: DeviceKey? = nil, isFree: Bool = true, stopped: Bool = false) async throws {
            let before = try traces(), unread = await receive(line, deviceKey: deviceKey) { stopped }
            XCTAssertNil(unread, name)
            XCTAssertEqual(try traces(), before, name)
            XCTAssertEqual(self.isFree(), isFree, name)
        }
        try await app.takeForApp()
        try await check("The app has the relay", isFree: false)
        app.release()
        XCTAssertTrue(other.tryForExtension())
        try await check("Another process has it", isFree: false)
        other.release()
        try await check("The key can't be read yet", deviceKey: locked)
        try await check("The time is up", stopped: true)
        let limit: off_t = 4 * 1024 * 1024
        XCTAssertEqual(truncate(database.path, limit + 1), 0)
        try await check("Too large")
        // What the app stored before it could cut its log is only there, and is read with the rest.
        XCTAssertEqual(truncate(database.path, limit), 0)
        let log = location.directory.appending(path: "store.sqlite-wal")
        try Data(count: 1).write(to: log)
        try await check("Too large with its log")
        try FileManager.default.removeItem(at: log)
        XCTAssertEqual(line.routes, [])

        // The largest one that it opens.
        let unread = await receive(line)
        XCTAssertEqual(unread, 2)
    }

    /// The app hasn't been opened since the update that stores it.
    func testWithoutTheRelaysAddressItOnlyCounts() async throws {
        let (a, b) = try await left(), line = line()
        try await text("Hello", from: a, to: b)
        try await change { $0.relayAddress = nil }
        let before = try traces(), unread = await receive(line)
        XCTAssertEqual(unread, 1)
        XCTAssertEqual(try traces(), before)
        XCTAssertEqual(line.routes, [])
        try await assertIsOver(line)
    }

    // MARK: A pass

    func testWhatArrivedIsStoredAndCounted() async throws {
        let (a, b) = try await left(), line = line()
        try await text("Hello", from: a, to: b)
        var unread = await receive(line)
        XCTAssertEqual(unread, 2)
        XCTAssertEqual(line.routes, [.list, .fetch, .ack, .groupList, .send])
        try await assertIsOver(line)
        let texts = try await texts(), here = try await stored().unreadCount(now: Date())
        XCTAssertEqual(texts, ["Before", "Hello"])
        XCTAssertEqual(here, 2)

        // A push for a reaction, for one. The number is taken off the icon.
        try await change { state in
            for id in state.history.keys { state.markSeen(id, at: Date()) }
        }
        unread = await receive(line)
        XCTAssertEqual(unread, 0)
    }

    func testWhatIsStoredIsCountedHoweverThePassEnds() async throws {
        _ = try await left()
        let ends: [(String, Duration, Line.Answer)] = [
            ("The list fails", .seconds(60), { _ in throw URLError(.notConnectedToInternet) }),
            ("The deadline", .milliseconds(300), { _ in try await Task.sleep(for: .seconds(60)); return nil }),
            ("No time at all", .zero, { _ in nil })
        ]
        for (name, time, answer) in ends {
            let line = line(answer), start = ContinuousClock.now, unread = await receive(line, for: time)
            XCTAssertEqual(unread, 1, name)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(4), name)
            XCTAssertEqual(line.count(.list), time == .zero ? 0 : 1, name)
            XCTAssertEqual(line.routes.count, line.count(.list), name)
            try await assertIsOver(line, name: name)
        }
        // Nobody has set this phone up.
        try await change { $0.account = nil }
        let line = line(), unread = await receive(line)
        XCTAssertEqual(unread, 1)
        XCTAssertEqual(line.routes, [])
        try await assertIsOver(line, name: "No account")
    }

    /// The app takes over within what is left of the delivery in hand.
    func testAPassGivesWayToTheApp() async throws {
        let (a, b) = try await left()
        for body in ["One", "Two"] { try await text(body, from: a, to: b) }
        let app = RelayLock(directory: location.lockDirectory), fetching = Flag()
        let line = line { request in
            if request.route == .fetch {
                fetching.raise()
                // Longer than it takes to notice.
                try await Task.sleep(for: .milliseconds(500))
            }
            return nil
        }
        let log = location.directory.appending(path: "store.sqlite-wal")
        let asking = Task {
            try await wait("fetched") { fetching.isUp }
            try await app.takeForApp()
            XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "The store is still open")
        }
        let start = ContinuousClock.now, unread = await receive(line)
        XCTAssertEqual(unread, 2, "The one that was in hand")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
        XCTAssertEqual(line.routes, [.list, .fetch, .ack])
        try await asking.value
        let late = await receive(line)
        XCTAssertNil(late, "The app counts")
        XCTAssertEqual(line.routes.count, 3)
        app.release()
        try await assertIsOver(line)
    }

    /// The app looks for the lock 20 times a second and can miss a wrong order. This one doesn't.
    func testTheStoreIsClosedBeforeTheRelayIsAnyones() async throws {
        let (a, b) = try await left()
        try await text("Hello", from: a, to: b)
        let log = location.directory.appending(path: "store.sqlite-wal").path
        let file = open(location.lockDirectory.appending(path: "relay.lock").path, O_RDWR)
        XCTAssertGreaterThanOrEqual(file, 0)
        defer { close(file) }
        let fetching = Flag(), line = line { request in
            if request.route == .fetch { fetching.raise() }
            return nil
        }
        let pass = Task { await receive(line) }
        try await wait("fetched") { fetching.isUp }
        XCTAssertTrue(FileManager.default.fileExists(atPath: log))
        let isOpen = await Task.detached {
            for _ in 0..<500_000 {
                if flock(file, LOCK_EX | LOCK_NB) == 0 { return FileManager.default.fileExists(atPath: log) as Bool? }
                usleep(10)
            }
            return nil
        }.value
        XCTAssertEqual(isOpen, false)
        let unread = await pass.value
        XCTAssertEqual(unread, 2)
    }

    /// On a return the app can write before it has the relay, and for longer than a store waits. That is a pass like any
    /// other that fails: what it couldn't store stays with the relay.
    func testAStoreThatStaysBusyOnlyCostsTheText() async throws {
        let (a, b) = try await left()
        try await text("Hello", from: a, to: b)
        let app = try Vault(location: location, recovers: false), holds = Flag()
        let line = line { request in
            guard request.route == .fetch, holds.take() else { return nil }
            let writes = Flag()
            Task {
                // The name shows that it worked.
                try? await app.transaction { state in
                    writes.raise()
                    Thread.sleep(forTimeInterval: 6)
                    state.friendRequestName = "App"
                }
            }
            while !writes.isUp { try await Task.sleep(for: .milliseconds(10)) }
            return nil
        }
        let start = ContinuousClock.now
        var unread = await receive(line)
        XCTAssertEqual(unread, 1)
        XCTAssertGreaterThan(ContinuousClock.now - start, .seconds(5), "It waited for the app")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(12))
        XCTAssertEqual(line.count(.ack), 0)
        XCTAssertTrue(isFree())
        let name = try await app.inspect { state, _ in state.friendRequestName }
        XCTAssertEqual(name, "App")
        await app.close()

        unread = await receive(line)
        XCTAssertEqual(unread, 2, "The next push takes it")
        try await assertIsOver(line)
    }

    /// A process that iOS ended during a download leaves its file.
    func testAnInterruptedDownloadIsRemoved() async throws {
        _ = try await left()
        let names = [".arriving-" + UUID().uuidString, ".arriving-", ".pending-" + UUID().uuidString, "arriving-", UUID().uuidString]
        func here() -> [String] {
            names.filter { FileManager.default.fileExists(atPath: location.directory.appending(path: $0).path) }
        }
        for name in names { try Data([1]).write(to: location.directory.appending(path: name)) }
        let outside = container.appending(path: ".arriving-outside")
        try Data([1]).write(to: outside)
        let app = RelayLock(directory: location.lockDirectory)
        try await app.takeForApp()
        _ = await receive(line())
        XCTAssertEqual(here(), names, "The app can be using them")
        app.release()
        let folder = location.directory, found = Mutex<[String]>([])
        _ = await receive(line { _ in
            let there = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            found.withLock { $0 += there.filter { $0.hasPrefix(".arriving-") } }
            return nil
        })
        XCTAssertEqual(found.withLock { $0 }, [], "The pass began first")
        XCTAssertEqual(here(), Array(names.dropFirst(2)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    /// iOS suspends the process in between, and then a kept connection is dead.
    func testEveryPassHasAConnectionOfItsOwn() async throws {
        let server = try SlowRelay { request in
            let list = Data(#"{"entries":[]}"#.utf8)
            try await request.start(length: list.count)
            try await request.send(list)
        }
        defer { server.stop() }
        _ = try await left(at: server.start())
        for passes in 1...3 {
            let unread = await PushReceiver.receive(location: location, stop: { false })
            XCTAssertEqual(unread, 1)
            XCTAssertEqual(server.connections, passes)
        }
    }

    // MARK: Several pushes in one process

    func testAPushWaitsForTheOneBeforeItAndThenTakesTheRest() async throws {
        let (a, b) = try await left()
        for (count, end) in ["done", "stopped", "late"].enumerated() {
            try await text(end, from: a, to: b)
            let asked = Flag(), go = Flag()
            let first = line { request in
                asked.raise()
                while request.route == .list, !go.isUp { try await Task.sleep(for: .milliseconds(10)) }
                return nil
            }, second = line()
            let time: Duration = end == "late" ? .milliseconds(800) : .seconds(60)
            let before = Task { await receive(first, for: time) { end == "stopped" && go.isUp } }
            try await wait("asked") { asked.isUp }
            let next = Task { await receive(second) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(second.routes, [], end)
            if end != "late" { go.raise() }
            let (early, late) = await (before.value, next.value)
            XCTAssertEqual(early.map { $0 > count }, true, end)
            XCTAssertEqual(late, count + 2, end)
            // It has its own time and nobody has told it to stop, so it takes what the first one left.
            XCTAssertEqual(second.routes.first, .list, end)
            if end == "late" { XCTAssertEqual(first.routes, [.list], end) }
            try await assertIsOver(first, second, name: end)
        }
        let texts = try await texts()
        XCTAssertEqual(texts, ["Before", "done", "stopped", "late"])
    }

    func testPushesTakeTheirTurnsInOrder() async throws {
        _ = try await left()
        let order = Mutex<[Int]>([]), started = Mutex(0)
        var all: [Task<Int?, Never>] = []
        for number in 0..<4 {
            let line = line { request in
                order.withLock { $0.append(number) }
                started.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(200))
                return nil
            }
            all.append(Task { await receive(line) })
            // Each is in line before the next one comes.
            try await Task.sleep(for: .milliseconds(30))
        }
        for push in all {
            let unread = await push.value
            XCTAssertEqual(unread, 1)
        }
        XCTAssertEqual(order.withLock { $0 }, [0, 1, 2, 3])
        XCTAssertEqual(started.withLock { $0 }, 4)
        XCTAssertTrue(isFree())
    }

    /// Its notification can't wait any longer. The number is that of the store as the other pass has it by then.
    func testAPushWhoseTimeEndsWhileItWaitsOnlyCounts() async throws {
        let (a, b) = try await left()
        for body in ["One", "Two"] { try await text(body, from: a, to: b) }
        let fetched = Mutex(0), go = Flag(), isDone = Flag()
        let first = line { request in
            guard request.route == .fetch, fetched.withLock({ $0 += 1; return $0 }) == 2 else { return nil }
            while !go.isUp { try await Task.sleep(for: .milliseconds(10)) }
            return nil
        }, second = line()
        let before = Task {
            defer { isDone.raise() }
            return await receive(first)
        }
        try await wait("came to the second text") { fetched.withLock { $0 } == 2 }
        var start = ContinuousClock.now, unread = await receive(second, for: .milliseconds(300))
        XCTAssertEqual(unread, 2)
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(290))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        // iOS has ended its time, and it has appeared.
        let stopped = Flag()
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            stopped.raise()
        }
        start = .now
        unread = await receive(second) { stopped.isUp }
        XCTAssertNil(unread)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertFalse(isDone.isUp, "The first one goes on")
        XCTAssertEqual(second.routes, [])
        go.raise()
        unread = await before.value
        XCTAssertEqual(unread, 3)
        try await assertIsOver(first, second)
    }

    // MARK: The notification

    func testOnceIsOnce() async throws {
        let heard = Mutex<[Int]>([]), once = Once<Int> { value in heard.withLock { $0.append(value) } }
        once(1)
        once(2)
        XCTAssertEqual(heard.withLock { $0 }, [1])
        let count = Mutex(0), race = Once<Int> { _ in count.withLock { $0 += 1 } }
        await withTaskGroup(of: Void.self) { group in
            for number in 0..<50 { group.addTask { race(number) } }
        }
        XCTAssertEqual(count.withLock { $0 }, 1)
    }

    /// The name, the text and the number of each notification that appeared.
    private final class Shown: Sendable {
        private let all = Mutex<[[String]]>([])
        var values: [[String]] { all.withLock { $0 } }
        func add(_ content: UNNotificationContent) {
            let value = [content.title, content.body, content.badge.map { "\($0)" } ?? "none", "\(content.userInfo["m"] ?? "")"]
            all.withLock { $0.append(value) }
        }
    }

    private var content: UNNotificationContent {
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.userInfo) = ("Mirage", "New message", ["m": "sealed"])
        return content
    }

    private func notice(_ shown: Shown) -> PushNotice { PushNotice(content) { shown.add($0) } }

    func testANotificationAppearsOnceWithWhatIsKnown() async throws {
        for (unread, badge) in [(3, "3"), (0, "0"), (nil, "none")] as [(Int?, String)] {
            let shown = Shown(), notice = notice(shown)
            notice.describe { $0.title = "Avery" }
            XCTAssertEqual(shown.values, [])
            XCTAssertFalse(notice.hasEnded)
            notice.appear(unread: unread)
            notice.appear(unread: 5)
            notice.end()
            XCTAssertEqual(shown.values, [["Avery", "New message", badge, "sealed"]])
        }
        // The time is up before anyone could be named.
        let shown = Shown(), notice = notice(shown)
        notice.end()
        notice.describe { $0.title = "Avery" }
        notice.appear(unread: 1)
        XCTAssertEqual(shown.values, [["Mirage", "New message", "none", "sealed"]])
    }

    func testANotificationWaitsForItsPassWhoseTimeRunsFromTheStart() async throws {
        let shown = Shown(), given = Mutex<ContinuousClock.Instant?>(nil), go = Flag()
        let notices = PushNotices { deadline, _ in
            given.withLock { $0 = deadline }
            while !go.isUp { try? await Task.sleep(for: .milliseconds(10)) }
            return 3
        }
        let before = ContinuousClock.now, notice = notices.begin(content) { shown.add($0) }, after = ContinuousClock.now
        // To find the words can take a while.
        try await Task.sleep(for: .milliseconds(300))
        notice.describe { $0.title = "Avery" }
        XCTAssertEqual(shown.values, [])
        let pass = notices.receive(for: notice)
        try await wait("began") { given.withLock { $0 } != nil }
        let deadline = try XCTUnwrap(given.withLock { $0 })
        XCTAssertGreaterThanOrEqual(deadline, before + .seconds(15))
        XCTAssertLessThanOrEqual(deadline, after + .seconds(15))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(shown.values, [])
        go.raise()
        await pass.value
        XCTAssertEqual(shown.values, [["Avery", "New message", "3", "sealed"]])
    }

    /// iOS says that the time is up while the relay is silent.
    func testNoNotificationWaitsOnceTheTimeIsUp() async throws {
        let (a, b) = try await left()
        try await text("Hello", from: a, to: b)
        let shown = Shown(), isDone = Flag(), line = line { request in
            // It takes longer than a pass needs to end.
            if request.route == .fetch { await Task.detached { try? await Task.sleep(for: .seconds(2)) }.value }
            return nil
        }
        let notices = PushNotices { [location] deadline, stop in
            await PushReceiver.receive(location: location, deadline: deadline, stop: stop) { try await line.respond($0) }
        }
        let notice = notices.begin(content) { shown.add($0) }
        notice.describe { $0.title = "Avery" }
        let pass = notices.receive(for: notice)
        let watching = Task {
            await pass.value
            isDone.raise()
        }
        // This one still looks for its words.
        let next = notices.begin(content) { shown.add($0) }
        try await wait("asked") { line.routes.last == .fetch }
        XCTAssertEqual(shown.values, [])
        notices.end()
        let both = [["Avery", "New message", "none", "sealed"], ["Mirage", "New message", "none", "sealed"]]
        XCTAssertEqual(shown.values, both)
        XCTAssertFalse(isDone.isUp)
        // iOS can use the process again. What it means by then is over.
        let later = notices.begin(content) { shown.add($0) }
        XCTAssertFalse(later.hasEnded)
        await watching.value
        await notices.receive(for: next).value
        XCTAssertEqual(shown.values, both)
        try await assertIsOver(line)
    }

    // MARK: The relay's address

    func testALaunchStoresWhereTheRelayIs() async throws {
        let location = location
        func launch(_ configured: String, isLeft: Bool = false) async throws -> (Session, stored: URL?) {
            var isOpen = false
            let session = try await Session.make(configured: configured, isAway: { isOpen && isLeft }) {
                defer { isOpen = true }
                return try Vault(location: location, moving: nil)
            }
            return (session, try await session.pairing.vault.inspect { state, _ in state.relayAddress })
        }
        var (session, stored) = try await launch(address.absoluteString)
        XCTAssertEqual(stored, address)
        XCTAssertEqual(session.relayAddress, address)

        // It was left while the store opened. The return knows what to store.
        let other = URL(string: "https://other.invalid")
        (session, stored) = try await launch("https://other.invalid", isLeft: true)
        XCTAssertEqual(stored, address)
        XCTAssertEqual(session.relayAddress, other)

        (session, stored) = try await launch("")
        XCTAssertNil(stored)
        XCTAssertNil(session.relayAddress)
    }

    func testTheAppStoresTheRelaysAddressWhenItIsAnother() async throws {
        let vault = try Vault(location: location, moving: nil), other = URL(string: "https://other.invalid")
        for (next, isNew) in [(address, true), (address, false), (other, true), (nil, true), (nil, false)] as [(URL?, Bool)] {
            let writes = vault.writes
            await Session.keep(next, in: vault)
            let stored = try await vault.inspect { state, _ in state.relayAddress }
            XCTAssertEqual(stored, next)
            XCTAssertEqual(vault.writes - writes, isNew ? 1 : 0)
        }
        // The app was left.
        vault.rest()
        await Session.keep(address, in: vault)
        vault.wake()
        let stored = try await vault.inspect { state, _ in state.relayAddress }
        XCTAssertNil(stored)
    }
}
