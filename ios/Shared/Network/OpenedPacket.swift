import Foundation
import SignalKit

/// Signal opened this packet, and nothing in it can be used, now or later. It has a shape or a kind that
/// this build doesn't know, it breaks its own rules, or only a friend could have sent it. Opening it moved
/// the session, so these records have to be saved although the content is dropped.
struct UnusablePacket: Error { let records: SignalRecords }

/// What Signal opened belongs to another delivery than the one the relay put it in, or doesn't fit what this
/// phone knows today. Both can still change, so the session has to stay as it was. Signal opens a packet once.
struct MismatchedPacket: Error {}

/// It's for a group, although it may have come without the receipt that says which one.
func isForGroup(_ bytes: Data) -> Bool {
    let decoder = JSONDecoder()
    return (try? decoder.decode(GroupPacket.self, from: bytes)) != nil
        || (try? decoder.decode(VerificationPacket.self, from: bytes)) != nil
}

extension SignalEngine {
    /// Reads what a packet held once it's open. An error says what to do with the packet: this phone's
    /// clock is against it, it doesn't match its delivery, or it's of no use.
    func reading<Content>(_ bytes: Data, _ content: () throws -> Content) throws -> Content {
        do { return try content() }
        catch let error as MismatchedPacket { throw error }
        catch ChatPacket.Failure.wrongClock { throw ChatPacket.Failure.wrongClock }
        catch is DecodingError where isForGroup(bytes) { throw MismatchedPacket() }
        catch { throw UnusablePacket(records: try records()) }
    }
}

extension LocalState {
    /// Accepts what a packet held, or changes nothing except what this phone remembers about the delivery.
    /// Reporting it would show Mirage as offline for the next day, for something that a sync can't mend.
    /// The app and its extension can both have the same delivery in hand. Signal opens a packet once, so the second of
    /// them only acknowledges it.
    mutating func opening(_ receipt: Receipt, until end: Int64, now: Int64,
                          _ accept: (inout LocalState) throws -> Exchange.Action) throws -> Exchange.Action {
        guard (receipts[receipt] ?? 0) <= now else { return .acknowledge }
        var next = self
        do {
            let action = try accept(&next)
            self = next
            return action
        } catch let packet as UnusablePacket {
            records = packet.records
            settle(receipt, until: end)
        } catch is MismatchedPacket {
            putOff(receipt, until: end, now: now)
        }
        return .skip
    }

    /// Finished with, although the relay lists it until then.
    mutating func settle(_ receipt: Receipt, until end: Int64) {
        var rejection = RejectedVideo(deadline: end)
        rejection.settle()
        videoRejections[receipt] = rejection
    }

    /// It can't be used yet. Don't download it again on every sync.
    mutating func putOff(_ receipt: Receipt, until end: Int64, now: Int64) {
        var rejection = videoRejections[receipt] ?? RejectedVideo(deadline: end)
        rejection.putOff(now: now)
        videoRejections[receipt] = rejection
    }
}
