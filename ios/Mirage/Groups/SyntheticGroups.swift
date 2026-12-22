#if DEBUG
import Foundation

// In-memory transport for disposable UI launches. Exercise the same encrypted
// introductions, confirmation queue and authenticated reads as the real app.
actor SyntheticGroups {
    private var snapshots: [UUID: GroupSnapshot] = [:]
    private var capacity = 16
    private let scenario: SyntheticScenario
    private var listed = false
    private var admitted = false
    private var uploaded = false

    init(scenario: SyntheticScenario) { self.scenario = scenario }

    func seed(_ group: GroupState) {
        capacity = 4
        let roster = group.roster
        let head = GroupHead(groupID: roster.id, creator: group.creator, revision: roster.revision,
                             members: roster.members.map(GroupParticipant.init), policy: group.stamp, closed: false)
        snapshots[roster.id] = GroupSnapshot(head: head, introductionRevision: 1, copies: [:], timer: nil)
    }

    func handle(_ request: URLRequest, offline: Bool) throws -> (Int, Data) {
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let body = request.httpBody ?? Data()
        switch request.url?.lastPathComponent {
        case "group-list":
            // Opening recipient details requests an up-to-date roster.
            if listed, scenario == .groupChanging, let old = snapshots.values.first, old.head.revision == 1 {
                let head = GroupHead(groupID: old.head.groupID, creator: old.head.creator, revision: 2,
                                     members: Array(old.head.members.dropLast()), policy: old.head.policy, closed: false)
                snapshots[head.groupID] = GroupSnapshot(head: head, introductionRevision: 1, copies: [:], timer: nil)
            }
            listed = true
            let entries = snapshots.values.map {
                GroupPage.Summary(groupID: $0.head.groupID, revision: $0.head.revision, policy: $0.head.policy)
            }.sorted { $0.groupID.relayID < $1.groupID.relayID }
            return (200, try encoder.encode(GroupPage(capacity: capacity, entries: entries, cursor: nil)))
        case "group-send":
            if scenario == .groupFail && uploaded { return (403, Data()) }
            uploaded = true
            return (204, Data())
        case "group-timer":
            let change = try decoder.decode(TimerChange.self, from: body)
            let id = change.batch.groupID
            guard let old = snapshots[id] else { return (403, Data()) }
            let head = GroupHead(groupID: id, creator: old.head.creator, revision: old.head.revision,
                                 members: old.head.members, policy: change.policy, closed: false)
            snapshots[id] = GroupSnapshot(head: head, introductionRevision: old.introductionRevision,
                                          copies: [:], timer: nil)
            return (200, try encoder.encode(change.policy))
        case "group-admit":
            if scenario == .groupFail && admitted { return (409, Data()) }
            admitted = true
            let batch = try decoder.decode(GroupBatch.self, from: body)
            return (200, try encoder.encode(GroupAdmission(messageID: batch.messageID, deadline: batch.expiresAt)))
        case "group-change":
            if offline { throw URLError(.notConnectedToInternet) }
            let change = try decoder.decode(GroupChange.self, from: body)
            let id = change.groupID, old = snapshots[id]
            guard let creator = old?.head.creator ?? change.members?.first?.id else { return (400, Data()) }
            let receipt = GroupHead(groupID: id, creator: creator, revision: change.expectedRevision + 1,
                                    members: change.members ?? [], policy: change.expectedPolicy,
                                    closed: change.operation == .close)
            switch change.operation {
            case .create, .replace:
                snapshots[id] = GroupSnapshot(head: receipt, introductionRevision: receipt.revision, copies: [:], timer: nil)
            case .remove:
                guard let old else { return (403, Data()) }
                let members = old.head.members.filter { $0 != change.target }
                let head = GroupHead(groupID: id, creator: creator, revision: receipt.revision,
                                     members: members, policy: receipt.policy, closed: false)
                snapshots[id] = GroupSnapshot(head: head, introductionRevision: old.introductionRevision, copies: [:], timer: nil)
            case .leave, .close:
                snapshots[id] = nil
            }
            return (200, try encoder.encode(receipt))
        case "group-read":
            let payload = try decoder.decode([String: UUID].self, from: body)
            guard let id = payload["groupID"], let snapshot = snapshots[id] else { return (403, Data()) }
            return (200, try encoder.encode(snapshot))
        default: throw Relay.Failure.invalidEndpoint
        }
    }
}
#endif
