import SwiftUI

/// How round a thumbnail is at each of its corners.
typealias Corners = RectangleCornerRadii

/// Takes a picture out of its thumbnail in a chat, and back into it when someone closes it. The viewer never
/// waits for this: it opens and closes at the same moment as without a thumbnail.
@MainActor @Observable
final class SnapZoom {
    /// A thumbnail in the window.
    struct Spot: Equatable {
        let frame: CGRect
        /// Where its list can be seen. The bar and the message field hide the rest.
        let list: CGRect
    }

    /// A copy of the picture on its way back. The viewer has closed already.
    struct Departure {
        let id: UUID
        let image: CGImage
        let isVideo: Bool
        let shape: Corners
        /// Wherever the chat has moved it since.
        fileprivate(set) var thumbnail: Spot
    }

    /// How many seconds the way out takes, and the way back.
    @ObservationIgnored var growth = 0.35
    @ObservationIgnored var flight = 0.3
    /// The message whose picture was opened from its thumbnail, until it is back there.
    private(set) var lifted: UUID?
    private(set) var leaving: Departure?
    /// The picture has reached its place in the viewer.
    private(set) var hasLanded = false
    /// Where the lifted picture's thumbnail is.
    private(set) var thumbnail = Spot(frame: .zero, list: .zero)
    private(set) var shape = Corners()
    /// A video's first frame, from its thumbnail. The viewer shows it until the player has one.
    private(set) var still: CGImage?
    @ObservationIgnored private var spots: [UUID: Spot] = [:]
    @ObservationIgnored private var arrival: Task<Void, Never>?

    // MARK: Out and back

    /// `still` is for a video.
    func lift(_ id: UUID, from spot: Spot, shape: Corners, still: CGImage? = nil) {
        drop()
        lifted = id
        thumbnail = spot
        self.shape = shape
        self.still = still
    }

    /// Nil for a row that has left the screen.
    func place(_ id: UUID, at spot: Spot?) {
        spots[id] = spot
        guard id == lifted else { return }
        if let spot {
            thumbnail = spot
            leaving?.thumbnail = spot
        } else if leaving != nil { drop() }
    }

    func spot(of id: UUID) -> Spot? { spots[id] }

    func land(_ id: UUID) { if id == lifted, leaving == nil { hasLanded = true } }

    /// `image` is nil if it may not be shown any more. Then nothing of it stays, however it ended.
    func closed(by reason: Viewer.Ending, image: CGImage?) {
        guard let lifted, let image, let spot = spots[lifted], reason == .finished || reason == .closed else { return drop() }
        leaving = Departure(id: lifted, image: image, isVideo: still != nil, shape: shape, thumbnail: spot)
        arrival = Task { [flight] in
            do { try await Task.sleep(for: .seconds(flight)) } catch { return }
            drop()
        }
    }

    /// Something else opens. A copy still on its way would cover it.
    func makeWay() { if leaving != nil { drop() } }

    /// Lets go of every picture at once.
    func drop() {
        arrival?.cancel()
        guard lifted != nil else { return }
        lifted = nil
        leaving = nil
        still = nil
        hasLanded = false
    }

    // MARK: Geometry

    static func rect(for image: CGSize, in bounds: CGRect, fill: Bool) -> CGRect {
        guard image.width > 0, image.height > 0 else { return .zero }
        let across = bounds.width / image.width, down = bounds.height / image.height
        let scale = fill ? max(across, down) : min(across, down)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// What shows of a picture on its way. In the thumbnail that is what its list shows, in its place all of it.
    static func window(from spot: Spot, to place: CGRect, progress: Double) -> CGRect {
        // Half of the border is outside the picture.
        frame(from: spot.frame.insetBy(dx: -1, dy: -1).intersection(spot.list), to: place.insetBy(dx: -1, dy: -1), progress: progress)
    }

    static func frame(from: CGRect, to: CGRect, progress: Double) -> CGRect {
        func between(_ start: CGFloat, _ end: CGFloat) -> CGFloat { start + (end - start) * progress }
        return CGRect(x: between(from.minX, to.minX), y: between(from.minY, to.minY),
                      width: between(from.width, to.width), height: between(from.height, to.height))
    }
}

/// Shows what is laid out in its place in the viewer somewhere on the way there from its thumbnail. It is scaled,
/// not laid out again, so a player keeps its size.
struct Zoomed: ViewModifier, Animatable {
    /// 0 in the thumbnail, 1 in its place.
    var progress: Double
    let thumbnail: SnapZoom.Spot
    let shape: Corners
    let picture: CGSize
    let isVideo: Bool
    /// The message whose marks leave with the picture.
    var item: ChatItem?
    var showsMarks = false

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let room = geometry.frame(in: .global)
            // A portrait video covers the screen, and what hangs over is outside it.
            let fills = isVideo && VideoFraming.gravity(for: picture) == .resizeAspectFill
            let place = SnapZoom.rect(for: picture, in: room, fill: fills)
            let end = fills ? room : place
            let frame = SnapZoom.frame(from: thumbnail.frame, to: end, progress: progress)
            let window = SnapZoom.window(from: thumbnail, to: end, progress: progress)
            let drawn = SnapZoom.rect(for: picture, in: frame, fill: true)
            let cutout = Cutout(frame: frame.offsetBy(dx: -room.minX, dy: -room.minY), shape: shape, roundness: max(0, 1 - progress))
            Group {
                content
                    // All of the picture, also what hangs over the screen: a thumbnail shows more of its sides.
                    .frame(width: place.width, height: place.height)
                    .scaleEffect(place.width > 0 ? drawn.width / place.width : 1)
                    .position(x: drawn.midX - room.minX, y: drawn.midY - room.minY)
                    .clipShape(cutout)
                if let item {
                    ThumbnailMarks(item: item, shape: cutout.radii)
                        .opacity(showsMarks ? 1 : 0).animation(.easeOut(duration: 0.1), value: showsMarks)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: cutout.frame.midX, y: cutout.frame.midY)
                }
            }
            // An edge of the list that hides a part of the thumbnail is straight.
            .clipShape(Cutout(frame: window.offsetBy(dx: -room.minX, dy: -room.minY), shape: shape, roundness: 0))
        }
    }

    private struct Cutout: Shape {
        let frame: CGRect
        let shape: Corners
        let roundness: Double
        /// It is already where it belongs on the screen.
        var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed }

        var radii: Corners {
            Corners(topLeading: shape.topLeading * roundness, bottomLeading: shape.bottomLeading * roundness,
                    bottomTrailing: shape.bottomTrailing * roundness, topTrailing: shape.topTrailing * roundness)
        }

        func path(in rect: CGRect) -> Path { UnevenRoundedRectangle(cornerRadii: radii).path(in: frame) }
    }
}

/// A picture as the viewer lays it out. For a video, one of its frames.
struct StillPicture: View {
    let image: CGImage
    let isVideo: Bool

    private var size: CGSize { CGSize(width: image.width, height: image.height) }

    var body: some View {
        let fills = isVideo && VideoFraming.gravity(for: size) == .resizeAspectFill
        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: fills ? .fill : .fit)
    }
}

/// Goes over the chat, which can be used again once this is gone.
struct ReturningPicture: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let copy: SnapZoom.Departure
    let flight: Double
    @State private var progress = 1.0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea().opacity(progress)
            if copy.isVideo { picture.ignoresSafeArea() } else { picture }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
        .onAppear {
            // This curve ends when its time does. A spring would still be on its way.
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .timingCurve(0.3, 0.3, 0.1, 1, duration: flight)) { progress = 0 }
        }
    }

    private var picture: some View {
        StillPicture(image: copy.image, isVideo: copy.isVideo)
            .modifier(Zoomed(progress: reduceMotion ? 1 : progress, thumbnail: copy.thumbnail, shape: copy.shape,
                             picture: CGSize(width: copy.image.width, height: copy.image.height), isVideo: copy.isVideo))
            .opacity(reduceMotion ? progress : 1)
    }
}

/// A picture in a chat that can grow out of its place and return to it. Empty while its picture is elsewhere.
struct Thumbnail: ViewModifier {
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: ChatItem
    let shape: Corners
    let playable: Bool

    private var id: UUID { item.id }

    func body(content: Content) -> some View {
        // Without movement the picture fades over it.
        let isEmpty = session.emptyThumbnail == id && !reduceMotion
        content
            .clipShape(UnevenRoundedRectangle(cornerRadii: shape))
            .opacity(isEmpty ? 0 : 1)
            .overlay {
                // They leave with the picture, but come back only once it is here.
                ThumbnailMarks(item: item, shape: shape, playable: playable)
                    .opacity(isEmpty ? 0 : 1).animation(isEmpty ? nil : .easeOut(duration: 0.15), value: isEmpty)
            }
            .onGeometryChange(for: SnapZoom.Spot?.self) { geometry in
                let frame = geometry.frame(in: .global)
                // The lazy list also lays out rows that nobody sees.
                guard let list = geometry.bounds(of: .scrollView)?.offsetBy(dx: frame.minX, dy: frame.minY), list.intersects(frame) else { return nil }
                return SnapZoom.Spot(frame: frame, list: list)
            } action: { session.zoom.place(id, at: $0) }
            .onDisappear { session.zoom.place(id, at: nil) }
    }
}

/// What a thumbnail shows over its picture: the time and what became of it, for a video also how to play it and
/// how long it is, and its border.
struct ThumbnailMarks: View {
    @Environment(Session.self) private var session
    let item: ChatItem
    let shape: Corners
    var playable = true

    /// Reactions lie over the lower edge.
    private var hasReactions: Bool { item.takesReactions && ReactionSummary(item, me: session.inbox.card?.id) != nil }

    var body: some View {
        let outline = UnevenRoundedRectangle(cornerRadii: shape)
        ZStack {
            Color.clear
            if playable, case .video = item.content {
                Image(systemName: "play.fill").font(.title2).foregroundStyle(.white)
                    .frame(width: 54, height: 54).background(.black.opacity(0.55), in: Circle())
            }
        }
        .overlay(alignment: .bottom) {
            // Legible on any picture.
            BubbleMarks(item: item).foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.bottom, hasReactions ? 15 : 9).padding(.top, 26)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom))
        }
        .overlay(alignment: .topTrailing) {
            if case let .video(_, playback, durationMS) = item.content {
                HStack(spacing: 4) {
                    if playback == .loop { Image(systemName: "repeat") }
                    Text(VideoElapsed.text(Int(ceil(Double(durationMS) / 1000)))).monospacedDigit()
                }
                .font(.caption.bold()).foregroundStyle(.white)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(.black.opacity(0.66), in: Capsule()).padding(10)
            }
        }
        .clipShape(outline)
        .overlay { outline.stroke(.primary.opacity(0.15)) }
        // The border is the chat's, also over the viewer, which is always dark.
        .followsAppearance()
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
