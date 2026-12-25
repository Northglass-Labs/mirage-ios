import SwiftUI

/// Your story, then your friends' in a grid.
struct StoriesView: View {
    @Environment(Session.self) private var session
    @Namespace private var space

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 16), count: 2)

    var body: some View {
        let shelf = session.shelf
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            ScrollView {
                VStack(spacing: 20) {
                    MyStoryCard(shelf: shelf, space: space)
                    if shelf.friends.isEmpty {
                        ContentUnavailableView("No Stories Yet", systemImage: "rectangle.stack").padding(.top, 60)
                    }
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(shelf.friends) { reel in StoryTile(reel: reel, now: clock.date, space: space) }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .background(Color.ink.ignoresSafeArea())
        .refreshable { session.sync() }
        .playsStories(from: .stories, in: space)
    }
}

/// The small picture that came with a story.
struct StoryPicture: View {
    let item: StoryShelf.Item
    @State private var picture: CGImage?

    var body: some View {
        // Takes whatever room it's given, and fills it.
        Color.lagoon
            .overlay {
                if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill() }
            }
            .clipped()
            // What is clipped isn't drawn, but it would still take the taps of whatever it hangs over.
            .contentShape(Rectangle())
            .onAppear { load() }
            .onChange(of: item.id) { load() }
    }

    private func load() { picture = try? PhotoCodec.preview(from: item.preview) }
}

private struct MyStoryCard: View {
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var typeSize
    let shelf: StoryShelf
    let space: Namespace.ID

    /// Large text needs the whole width.
    private var layout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
    }

    var body: some View {
        layout {
            Button {
                if let mine = shelf.mine { session.openStory(of: mine.author, from: .stories) } else { session.addToStory() }
            } label: {
                HStack(spacing: 12) {
                    picture
                    VStack(alignment: .leading, spacing: 4) {
                        Text("My Story").font(.title3.weight(.semibold))
                        if let mine = shelf.mine { status(mine) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            Button { session.addToStory() } label: {
                Label("Add", systemImage: "plus").font(.callout.weight(.semibold))
                    .padding(.leading, 13).padding(.trailing, 16).frame(minHeight: 44)
                    .foregroundStyle(Color.onGlow).background(Color.glow, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add to My Story")
        }
        .padding(12)
        .background(Color.lagoon, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private var picture: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        if let mine = shelf.mine {
            StoryPicture(item: mine.latest).frame(width: 62, height: 88).clipShape(shape)
                .matchedTransitionSource(id: mine.author, in: space) { $0.clipShape(shape) }
        } else {
            Image(systemName: "camera").font(.title2).foregroundStyle(Color.glow)
                .frame(width: 62, height: 88)
                .overlay { shape.strokeBorder(Color.glow.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [5, 4])) }
        }
    }

    @ViewBuilder private func status(_ mine: StoryShelf.Reel) -> some View {
        switch mine.latest.delivery {
        case .sent: StoryCounts(views: shelf.settings.hidesViews ? nil : shelf.views, hearts: shelf.hearts)
        case .sending: ProgressView().accessibilityLabel("Sending")
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.danger).accessibilityLabel("Not sent")
        }
    }
}

/// An eye and a heart with their numbers. Without `views` they are hidden, as you hide yours.
struct StoryCounts: View {
    let views: Int?
    let hearts: Int
    var tint = Color.glow

    var body: some View {
        HStack(spacing: 14) {
            if let views { count("eye", views) }
            count("heart.fill", hearts)
        }
        .fontWeight(.semibold).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([views.map { "\($0) \($0 == 1 ? "view" : "views")" }, "\(hearts) \(hearts == 1 ? "heart" : "hearts")"]
            .compactMap { $0 }.joined(separator: ", "))
    }

    private func count(_ icon: String, _ number: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(tint)
            Text("\(number)")
        }
        // Two numbers of the same length share the room equally, and the eye is wider than the heart.
        // Without this the views lose part of their last digit.
        .fixedSize()
    }
}

private struct StoryTile: View {
    @Environment(Session.self) private var session
    let reel: StoryShelf.Reel
    let now: Date
    let space: Namespace.ID

    private var name: String { session.friend(reel.author)?.name ?? "Friend" }

    var body: some View {
        let unseen = reel.unseen, shape = RoundedRectangle(cornerRadius: 18)
        let state = unseen > 0 ? "\(unseen) new" : "Viewed"
        Button { session.openStory(of: reel.author, from: .stories) } label: {
            StoryPicture(item: reel.cover)
                .aspectRatio(171 / 232, contentMode: .fit)
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: name).font(.callout.weight(.semibold)).lineLimit(2)
                        Text("\(state) · \(MessageTime.age(reel.latest.posted, now: now))").font(.footnote)
                    }
                    // Any larger and most names would be cut off.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.bottom, 11).padding(.top, 44)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LinearGradient(colors: [.black.opacity(0), .black.opacity(0.78)], startPoint: .top, endPoint: .bottom))
                }
                .clipShape(shape)
                .matchedTransitionSource(id: reel.author, in: space) { $0.clipShape(shape) }
                .overlay {
                    if unseen > 0 { RoundedRectangle(cornerRadius: 23).strokeBorder(Color.glow, lineWidth: 3).padding(-5) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name)’s story").accessibilityValue(state)
        .accessibilityAddTraits(.isButton)
    }
}
