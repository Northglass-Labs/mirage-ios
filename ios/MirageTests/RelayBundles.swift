import Foundation
import SignalKit
import XCTest
@testable import Mirage

extension Pairing {
    /// Throws whatever goes wrong. A sync still counts what was done before a last-resort bundle failed.
    func publishKeys(counting: Bool = true, clock: SyncTime) async throws {
        if let problem = try await replenish(counting: counting, clock: clock) { throw problem }
    }
}

/// The bundles that a fake relay keeps, and its answers to `publish` and `claim`, as in contract/v1.json.
struct RelayBundles {
    private struct Shelf {
        var stock: [PublicBundle] = []
        var lastResort: PublicBundle?
        var lastID: UInt32 = 0
        var latest: Data?
    }
    private var shelves: [String: Shelf] = [:]
    /// Set for a relay from before Build 14, which refuses any field that it doesn't know.
    var isOlder = false
    /// Its answer to every last-resort bundle, which it then doesn't take.
    var lastResortAnswer: Int?
    /// Every request, whatever its answer.
    private(set) var publications: [Data] = []
    private(set) var claims: [Data] = []

    /// What the phones have sent, in order. A last-resort bundle comes without others.
    var published: [Pairing.Publish] {
        get throws { try publications.map { try JSONDecoder().decode(Pairing.Publish.self, from: $0) } }
    }

    /// As if a phone had published just these.
    mutating func stock(_ bundles: [PublicBundle], for owner: String) {
        shelves[owner] = Shelf(stock: bundles, lastID: bundles.map(\.oneTimeID).max() ?? 0)
    }

    /// Others have claimed them all.
    mutating func empty(_ owner: UUID) { shelves[owner.relayID]?.stock = [] }

    /// The one that the next claim gets.
    func next(of owner: UUID) -> PublicBundle? { shelves[owner.relayID]?.stock.first }

    func lastResort(of owner: UUID) -> PublicBundle? { shelves[owner.relayID]?.lastResort }

    private func fields(_ body: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    mutating func publish(_ body: Data, by owner: String) throws -> Int {
        publications.append(body)
        let fields = try fields(body), withLastResort = fields.keys.contains("lastResort")
        if withLastResort, isOlder { return 400 }
        if withLastResort, let lastResortAnswer { return lastResortAnswer }
        let request = try JSONDecoder().decode(Pairing.Publish.self, from: body)
        guard Set(fields.keys) == (withLastResort ? ["keys", "lastResort"] : ["keys"]), request.keys.count <= 100,
              withLastResort ? request.lastResort != nil : !request.keys.isEmpty else {
            XCTFail("The relay knows no such request")
            return 400
        }
        var shelf = shelves[owner] ?? Shelf()
        if shelf.latest == body { return 204 }
        let bundles = request.keys + (request.lastResort.map { [$0] } ?? [])
        guard shelf.stock.count + request.keys.count <= 100, bundles.allSatisfy({ $0.owner == owner }) else { return 409 }
        for bundle in bundles {
            guard bundle.oneTimeID > shelf.lastID else { return 409 }
            shelf.lastID = bundle.oneTimeID
        }
        shelf.stock += request.keys
        shelf.lastResort = request.lastResort ?? shelf.lastResort
        shelf.latest = body
        shelves[owner] = shelf
        return 204
    }

    mutating func claim(_ body: Data) throws -> (Int, Data) {
        claims.append(body)
        let fields = try fields(body), asks = fields.keys.contains("lastResort")
        if asks, isOlder { return (400, Data()) }
        guard Set(fields.keys) == (asks ? ["id", "lastResort"] : ["id"]), let owner = fields["id"] as? String,
              !asks || fields["lastResort"] as AnyObject === kCFBooleanTrue else { // Neither 1 nor "true" will do.
            XCTFail("The relay knows no such request")
            return (400, Data())
        }
        if shelves[owner]?.stock.isEmpty == false {
            return (200, try JSONEncoder().encode(shelves[owner]?.stock.removeFirst()))
        }
        guard asks, let bundle = shelves[owner]?.lastResort else { return (409, Data()) }
        return (200, try JSONEncoder().encode(bundle))
    }

    /// Whether the claims since `start` asked for a last-resort bundle, in order.
    func asked(since start: Int = 0) throws -> [Bool] {
        try claims.dropFirst(start).map { try fields($0)["lastResort"] != nil }
    }
}
