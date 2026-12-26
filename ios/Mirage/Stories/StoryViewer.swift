import SwiftUI

extension View {
    /// Stories open over this page and grow out of what was tapped.
    func playsStories(from page: StoryOrigin.Page, in space: Namespace.ID) -> some View {
        modifier(StoryScreen(page: page, space: space))
    }
}

private struct StoryScreen: ViewModifier {
    @Environment(Session.self) private var session
    let page: StoryOrigin.Page
    let space: Namespace.ID

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding {
            session.stories.isOpen && session.storyOrigin?.page == page
        } set: { if !$0 { session.stories.close() } }, onDismiss: {
            if !session.stories.isOpen { session.stories.clear() }
        }) {
            StoryViewer().environment(session).tint(.glow)
                .onAppear { session.stories.isOnScreen = true }
                .onDisappear { session.stories.isOnScreen = false }
                .preferredColorScheme(.dark)
                .navigationTransition(.zoom(sourceID: session.storyOrigin?.author ?? UUID(), in: space))
        }
    }
}

/// Right goes on, left goes back, holding pauses. A drag downward closes, which the zoom brings with it.
struct StoryViewer: View {
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text = ""
    @State private var sending = false
    @State private var note: Note?
    @State private var held: ContinuousClock.Instant?
    @State private var showsViewers = false
    /// The story that was on the screen when the bin was tapped. Another one may be there by the answer.
    @State private var deleting: ItemReference?
    @FocusState private var typing: Bool

    private enum Note: String { case sent = "Sent", failed = "Not sent" }

    private var player: StoryPlayer { session.stories }
    private var mine: Bool { player.reel?.author == session.inbox.card?.id }
    private var name: String {
        guard let author = player.reel?.author else { return "" }
        return mine ? "My Story" : session.friend(author)?.name ?? "Friend"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let item = player.item {
                picture(item).ignoresSafeArea().ignoresSafeArea(.keyboard)
                Group {
                    // Under the buttons and the field, which need their own touches.
                    if reduceMotion { touches.dragsToClose(follows: false) { player.close() } } else { touches }
                }
                .ignoresSafeArea(.keyboard)
                VStack(spacing: 0) {
                    top(item)
                    Spacer()
                    if let note { chip(note).padding(.bottom, 12).transition(.opacity) }
                    Group { if mine { own(item) } else { answer(item) } }.padding(.horizontal, 16).padding(.bottom, 10)
                }
            }
        }
        .foregroundStyle(.white)
        // The zoom's own drag moves the story whatever this setting says.
        .interactiveDismissDisabled(reduceMotion)
        .accessibilityAction(.escape) { player.close() }
        .onChange(of: typing) { if typing { player.pause(.typing) } else { player.resume(.typing) } }
        .onChange(of: showsViewers || deleting != nil) { _, covered in
            if covered { player.pause(.sheet) } else { player.resume(.sheet) }
        }
        .onChange(of: player.item?.id) { text = "" }
        .sheet(isPresented: $showsViewers) {
            if let item = player.item { StoryViewersView(item: item).preferredColorScheme(.dark) }
        }
        .confirmationDialog("Delete from My Story?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                            presenting: deleting) { story in
            Button("Delete", role: .destructive) { Task { await session.deleteStory(story) } }
        }
        #if DEBUG
        .task {
            if SyntheticScenario.opened == "viewers" { showsViewers = true }
            if SyntheticScenario.opened == "answer" { typing = true; text = "The water looks perfect" }
        }
        #endif
        .task(id: note) {
            guard note != nil else { return }
            do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut) { note = nil }
        }
    }

    // MARK: Picture

    private func picture(_ item: StoryShelf.Item) -> some View {
        ZStack {
            StoryBackdrop(item: item)
            if let image = player.image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    // Every one has to appear by itself, or its time would not start.
                    .onAppear { player.didDisplay() }.id(player.turn)
            } else if let video = player.video {
                VideoSurface(video: video).overlay { marks(on: video) }
                    .task { await video.play() }.id(ObjectIdentifier(video))
            }
            if player.failed {
                Button("Try Again", systemImage: "arrow.clockwise") { player.retry() }
                    .labelStyle(.iconOnly).buttonStyle(CircleControl())
            } else if !player.visible { Waiting(loaded: player.loaded).id(item.id) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func marks(on video: VideoPlayer) -> some View {
        GeometryReader { geometry in
            if player.visible, let picture = video.picture {
                let marks = video.marks, frame = VideoFraming.frame(for: picture, in: geometry.size)
                if let drawing = marks.drawing { DrawingOverlay(drawing: drawing, picture: frame) }
                if let caption = marks.caption { CaptionOverlay(caption: caption, picture: frame, label: "Text on video") }
            }
        }
        .allowsHitTesting(false)
    }

    private var touches: some View {
        GeometryReader { geometry in
            Color.clear.contentShape(Rectangle())
                .onTapGesture { place in
                    // A long press ends in a tap too.
                    if let held, .now - held > .milliseconds(350) { return }
                    if typing { typing = false }
                    else if place.x < geometry.size.width * 0.3 { player.back() }
                    else { player.forward() }
                }
                .onLongPressGesture(minimumDuration: 600) {} onPressingChanged: { pressing in
                    if pressing { held = .now; player.pause(.finger) } else { player.resume(.finger) }
                }
        }
        .accessibilityElement()
        .accessibilityLabel(player.item?.isPhoto == false ? "Video" : "Photo")
        .accessibilityAddTraits([.isImage, .isButton])
        .accessibilityAction { player.forward() }
        .accessibilityAction(named: "Next") { player.forward() }
        .accessibilityAction(named: "Previous") { player.back() }
    }

    // MARK: Controls

    private func top(_ item: StoryShelf.Item) -> some View {
        VStack(spacing: 10) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: player.isPaused || !player.visible)) { _ in
                HStack(spacing: 4) {
                    ForEach(Array((player.reel?.items ?? []).enumerated()), id: \.element.id) { index, _ in
                        let part = index < player.index ? 1 : index == player.index ? player.progress() : 0
                        Capsule().fill(.white.opacity(0.38)).frame(height: 3)
                            .overlay(alignment: .leading) {
                                GeometryReader { Capsule().fill(.white).frame(width: $0.size.width * part) }
                            }
                    }
                }
            }
            .accessibilityHidden(true)
            HStack(spacing: 8) {
                Initials(name: mine ? session.inbox.username ?? "" : name, diameter: 36)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: name).font(.callout.weight(.semibold)).lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 30)) { Text(MessageTime.age(item.posted, now: $0.date)).font(.footnote) }
                }
                .shadow(color: .black.opacity(0.6), radius: 3)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                Button("Close", systemImage: "xmark") { player.close() }
                    .labelStyle(.iconOnly).buttonStyle(CircleControl())
            }
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 40)
        .background {
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea().allowsHitTesting(false)
        }
    }

    private func answer(_ item: StoryShelf.Item) -> some View {
        let writing = ChatPacket.isValidText(text)
        return HStack(alignment: .bottom, spacing: 10) {
            TextField("Message", text: $text, prompt: Text("Message \(name)").foregroundStyle(.white.opacity(0.85)), axis: .vertical)
                .lineLimit(1...4).focused($typing)
                .padding(.horizontal, 20).padding(.vertical, 15).frame(minHeight: 52)
                .pictureGlass(in: RoundedRectangle(cornerRadius: 26))
            if writing {
                Button("Send", systemImage: "arrow.up") { send(to: item.id) }
                    .labelStyle(.iconOnly).font(.title3.weight(.bold)).foregroundStyle(Color.ink)
                    .frame(width: 52, height: 52).background(Color.glow, in: Circle())
                    .buttonStyle(.plain).disabled(sending)
            } else {
                Button { Task { await session.heartStory(!item.hearted, item.id) } } label: {
                    Image(systemName: item.hearted ? "heart.fill" : "heart")
                        .foregroundStyle(item.hearted ? Color.glow : .white)
                        .symbolEffect(.bounce, value: item.hearted)
                }
                .buttonStyle(CircleControl())
                .accessibilityLabel("Heart").accessibilityAddTraits(item.hearted ? .isSelected : [])
                .sensoryFeedback(.impact(weight: .light), trigger: item.hearted) { _, on in on }
            }
        }
    }

    private func send(to story: ItemReference) {
        let body = text
        sending = true
        Task {
            defer { sending = false }
            let sent = await session.answerStory(story, body)
            if sent {
                text = ""
                typing = false
            }
            withAnimation(reduceMotion ? nil : .easeOut) { note = sent ? .sent : .failed }
        }
    }

    private func own(_ item: StoryShelf.Item) -> some View {
        HStack {
            Button { showsViewers = true } label: {
                Group {
                    switch item.delivery {
                    case .sent:
                        StoryCounts(views: session.shelf.settings.hidesViews ? nil : item.viewers.count { $0.watched != nil },
                                    hearts: item.viewers.count(where: \.hearted), tint: .white)
                    case .sending: Label("Sending", systemImage: "clock")
                    case .failed: Label("Not sent", systemImage: "exclamationmark.circle")
                    }
                }
                .fontWeight(.semibold).padding(.horizontal, 20).frame(minHeight: 52)
                .pictureGlass(in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(item.delivery != .sent)
            Spacer()
            Button("Delete", systemImage: "trash") { deleting = item.id }
                .labelStyle(.iconOnly).buttonStyle(CircleControl())
        }
    }

    private func chip(_ note: Note) -> some View {
        Label(note.rawValue, systemImage: note == .sent ? "checkmark" : "exclamationmark.circle")
            .font(.subheadline.weight(.medium)).padding(.horizontal, 16).padding(.vertical, 9)
            .pictureGlass(in: Capsule())
            .onAppear { AccessibilityNotification.Announcement(note.rawValue).post() }
    }
}

/// The small picture, framed as what follows it.
private struct StoryBackdrop: View {
    let item: StoryShelf.Item
    @State private var picture: CGImage?

    var body: some View {
        GeometryReader { geometry in
            if let picture {
                let size = CGSize(width: picture.width, height: picture.height)
                let fills = !item.isPhoto && VideoFraming.gravity(for: size) == .resizeAspectFill
                Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: fills ? .fill : .fit)
                    .frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }
        }
        .onChange(of: item.id, initial: true) { picture = try? PhotoCodec.preview(from: item.preview) }
    }
}

/// Not for what is there in a moment.
private struct Waiting: View {
    let loaded: Double
    @State private var shown = false

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().tint(.white).controlSize(.large)
            // A long video takes a while.
            if loaded > 0, loaded < 1 { Text(loaded, format: .percent.precision(.fractionLength(0))).font(.footnote).monospacedDigit() }
        }
        .shadow(color: .black.opacity(0.6), radius: 3).opacity(shown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(400))
                shown = !Task.isCancelled
            }
    }
}

struct StoryViewersView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let item: StoryShelf.Item

    var body: some View {
        let viewers = item.viewers
        NavigationStack {
            List(viewers, id: \.peer) { viewer in
                HStack(spacing: 12) {
                    let name = session.friend(viewer.peer)?.name ?? "Friend"
                    Initials(name: name, diameter: 38)
                    Text(verbatim: name)
                    Spacer(minLength: 8)
                    if viewer.hearted { Image(systemName: "heart.fill").foregroundStyle(Color.glow).accessibilityLabel("Heart") }
                    if let watched = viewer.watched {
                        TimelineView(.periodic(from: watched, by: 60)) { Text(MessageTime.age(watched, now: $0.date)) }
                            .font(.subheadline).foregroundStyle(Color.muted).monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            }
            .listPage()
            .overlay { if viewers.isEmpty { ContentUnavailableView("No Views Yet", systemImage: "eye") } }
            .navigationTitle(viewers.isEmpty ? "" : "Viewed by \(viewers.count)").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
