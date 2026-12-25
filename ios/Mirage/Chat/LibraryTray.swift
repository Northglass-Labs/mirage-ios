import SwiftUI

/// Photos chosen from the library, waiting above the message field. Session decides whose they are and
/// when they go.
@MainActor @Observable
final class LibraryTray {
    typealias Load = @Sendable () async throws -> LibraryFile

    struct Item: Identifiable {
        enum State {
            case loading
            case ready(SealedPhoto, CGImage)
            case failed
        }
        let id: UUID
        /// Its place among the chosen photos. Sending the others doesn't change it.
        fileprivate(set) var number: Int
        var state: State

        var isLoading: Bool { if case .loading = state { true } else { false } }
        var problem: String? { if case .failed = state { "Photo \(number) couldn’t be loaded" } else { nil } }
    }

    static let limit = 10
    private(set) var items: [Item] = []
    var picking = false
    /// Stays true until a send ends, even if the person has left, so that no two sends overlap.
    var sending = false

    @ObservationIgnored private var waiting: [(id: UUID, load: Load)] = []
    @ObservationIgnored private var current: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private let importer = LibraryImporter()

    var isFull: Bool { items.count >= Self.limit }
    var isLoading: Bool { items.contains(where: \.isLoading) }
    /// A photo that failed isn't going anywhere, so it holds nothing up.
    var hasPhotos: Bool { items.contains { $0.problem == nil } }
    var canSend: Bool { hasPhotos && !isLoading && !sending }
    var ready: [(id: UUID, photo: SealedPhoto)] {
        items.compactMap { if case .ready(let photo, _) = $0.state { ($0.id, photo) } else { nil } }
    }

    func add(_ loads: [Load]) {
        guard !sending else { return }
        for load in loads.prefix(Self.limit - items.count) {
            let item = Item(id: UUID(), number: (items.last?.number ?? 0) + 1, state: .loading)
            items.append(item)
            waiting.append((item.id, load))
        }
        loadNext()
    }

    func remove(_ id: UUID) {
        guard !sending else { return }
        items.removeAll { $0.id == id }
        for index in items.indices { items[index].number = index + 1 }
        waiting.removeAll { $0.id == id }
        if current?.id == id {
            current?.task.cancel()
            current = nil
            loadNext()
        }
    }

    /// The vault has this photo.
    func sent(_ id: UUID) { items.removeAll { $0.id == id } }

    func clear() {
        items = []
        waiting = []
        current?.task.cancel()
        current = nil
        picking = false
    }

    /// One at a time bounds memory and storage. A canceled download may take its time to end, so the next
    /// one doesn't wait for it. The importer still decodes them in turn.
    private func loadNext() {
        guard current == nil, !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        current = (next.id, Task { [importer] in
            var state = Item.State.failed
            do {
                let (photo, image) = try await importer.photo(from: next.load())
                state = .ready(photo, image)
            } catch {}
            guard current?.id == next.id else { return }
            if let index = items.firstIndex(where: { $0.id == next.id }) { items[index].state = state }
            current = nil
            loadNext()
        })
    }
}

struct LibraryTrayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tray: LibraryTray
    let items: [LibraryTray.Item]
    @ScaledMetric(relativeTo: .caption) private var side: CGFloat = 84

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    tile(item)
                        .frame(width: item.problem == nil ? side : side * 1.7, height: side)
                        .background(Color.lagoon)
                        .clipShape(.rect(cornerRadius: 16))
                        // A wide photo hangs over its neighbour's button, unseen.
                        .contentShape(Rectangle())
                        .overlay { RoundedRectangle(cornerRadius: 16).stroke(.primary.opacity(0.11)) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(item.problem ?? "Photo \(item.number)")
                        .accessibilityValue(item.isLoading ? "Loading" : "")
                        .overlay(alignment: .topTrailing) { remove(item) }
                }
            }
            .animation(reduceMotion ? nil : .snappy, value: items.map(\.id))
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: side)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder private func tile(_ item: LibraryTray.Item) -> some View {
        switch item.state {
        case .loading: ProgressView().tint(.glow)
        case .ready(_, let image):
            Image(decorative: image, scale: 1).resizable().scaledToFill()
        case .failed:
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
                Text(item.problem ?? "").foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption.weight(.medium))
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private func remove(_ item: LibraryTray.Item) -> some View {
        Button { tray.remove(item.id) } label: {
            Image(systemName: "xmark").font(.caption2.bold()).foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.black.opacity(0.6), in: Circle())
                .padding(6)
                .frame(width: 44, height: 44, alignment: .topTrailing)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Remove photo \(item.number)")
        .disabled(tray.sending)
    }
}
