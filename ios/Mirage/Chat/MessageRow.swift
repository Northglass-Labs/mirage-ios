import SwiftUI

struct MessageRow: View {
    @Environment(Session.self) private var session
    @Environment(ThreadControls.self) private var controls
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: ChatItem
    @State private var visible = false
    @State private var preview: CGImage?
    @State private var failed = false
    @State private var readFailed = false
    @State private var liked = 0
    @ScaledMetric(relativeTo: .body) private var markerSize = 20.0

    private var savedImage: Bool { item.content == .photo(retention: .saved, seconds: nil) }

    private var uncovered: Bool {
        visible && !controls.covered && session.alert == nil && !session.viewer.isOpening
            && !session.viewer.isPresenting && session.isViewing(item.conversation)
    }

    private var readable: Bool {
        uncovered && !readFailed && item.isUnread && item.inline && (!savedImage || preview != nil)
    }

    private var alignment: HorizontalAlignment {
        item.isNotice ? .center : item.outgoing ? .trailing : .leading
    }

    private var author: String { session.authorName(of: item) }

    private var idle: Bool { !controls.covered && !session.viewer.isOpening && !session.viewer.isPresenting }

    var body: some View {
        @Bindable var controls = controls
        HStack(spacing: 0) {
            if item.outgoing || item.isNotice { Spacer(minLength: 32) }
            VStack(alignment: alignment, spacing: 4) {
                if case .group = item.conversation, !item.outgoing, !item.isNotice {
                    Text(author).font(.subheadline.bold()).foregroundStyle(Color.glow)
                }
                ReactedBubble(trailing: item.outgoing) {
                content
                    .confirmDeletion(of: item.id, $controls.deletion)
                    .anchorPreference(key: ItemMenuAnchor.self, value: .bounds) { controls.menu?.id == item.id ? $0 : nil }
                    .task(id: readable) {
                        guard readable, !Task.isCancelled else { return }
                        let committed = await session.markSeen(item.id)
                        if !committed && !Task.isCancelled { readFailed = true }
                    }
                    if bubbled, let reactions { counts(reactions, solid: true) }
                }
                if readFailed && item.isUnread {
                    Button("Couldn’t update history. Retry", systemImage: "arrow.clockwise") {
                        readFailed = false
                    }
                    .font(.footnote).frame(minHeight: 44)
                }
                if bubbled {
                    // The marks in the bubble say everything else.
                    if item.status == .failed, let status = item.status {
                        Text(delivery(status)).font(.caption).foregroundStyle(Color.caution).padding(.horizontal, 5)
                    }
                } else if item.isNotice {
                    metadata
                } else {
                    if let openers {
                        Text(verbatim: openers).font(.footnote).foregroundStyle(Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let reactions { counts(reactions) }
                    if let savedLifetime {
                        savedLifetime
                            .font(.caption).foregroundStyle(Color.muted)
                    }
                }
                if let progress = session.videoProgress(for: item) {
                    Text(progress).font(.footnote).foregroundStyle(Color.muted)
                } else if case .video = item.content, item.status == .failed,
                          item.progress?.requiresReview != true {
                    Text("Check the recipients and timer, then record a new video.")
                        .font(.footnote).foregroundStyle(Color.muted)
                }
                if item.group != nil, item.status == .failed, let progress = item.progress {
                    failureAdvice(progress).font(.footnote).foregroundStyle(Color.muted)
                }
            }
            if !item.outgoing || item.isNotice { Spacer(minLength: 32) }
        }
        .modifier(MessageDragModifier(drag: drag, enabled: { idle }) { action in
            switch action {
            case .reply: answer()
            case .details: controls.details = item.id
            }
        })
        .background {
            RoundedRectangle(cornerRadius: 14).fill(.primary.opacity(controls.highlighted == item.id ? 0.1 : 0))
                .padding(.horizontal, -8).padding(.vertical, -5)
                .animation(.easeOut(duration: 0.3), value: controls.highlighted == item.id)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: liked)
        // Not for receipts, which would talk over the conversation.
        .onChange(of: item.status) { _, status in
            if let status, session.isViewing(item.conversation),
               !controls.covered, !session.viewer.isPresenting {
                AccessibilityNotification.Announcement(delivery(status)).post()
            }
        }
        .onDisappear {
            preview = nil
            visible = false
            // The lazy list can drop the row. A question that nobody sees must not block the conversation.
            if controls.deletion == item.id { controls.deletion = nil }
        }
    }

    private var me: UUID? { session.inbox.card?.id }

    private var reactions: ReactionSummary? { item.takesReactions ? ReactionSummary(item, me: me) : nil }

    private func counts(_ reactions: ReactionSummary, solid: Bool = false) -> some View {
        var show: (() -> Void)?
        if case .group = item.conversation { show = { controls.reactors = item.id } }
        return ReactionCounts(summary: reactions, solid: solid, show: show)
    }

    /// Texts, and photos and videos shown in the chat. Their marks are inside.
    private var bubbled: Bool { !item.isNotice && (item.inline || item.showsFrame) }

    private var drag: MessageDrag { MessageDrag(replies: item.canAnswer, details: item.hasDetails) }

    private func answer() {
        guard idle, session.setReply(item, in: item.conversation) else { return }
        controls.typing = true
    }

    /// The sender of a snap sees at once who in the group opened it. The others hold it to see.
    private var openers: String? {
        guard item.isSnap, item.outgoing, item.group != nil else { return nil }
        return session.openers(of: item)
    }

    /// Nil if holding this row has nothing to offer.
    private var menu: (() -> Void)? {
        guard item.takesReactions || item.canDelete || session.openNote(for: item) != nil else { return nil }
        return { openMenu() }
    }

    private var likes: (() -> Void)? {
        guard item.takesReactions else { return nil }
        return { like() }
    }

    /// Adds the default reaction, or takes it away again.
    private func like() {
        guard item.takesReactions, idle, session.isViewing(item.conversation) else { return }
        let favorite = session.inbox.defaultReaction
        Task {
            guard await session.reactionSupport(for: item.id) == .ready else { return openMenu() }
            liked += 1
            await session.react(item.reaction(of: me) == favorite ? nil : favorite, to: item.id)
        }
    }

    private func openMenu() {
        guard !controls.covered, !session.viewer.isOpening, !session.viewer.isPresenting else { return }
        Task {
            let support = await session.reactionSupport(for: item.id)
            guard !controls.covered, !session.viewer.isOpening, !session.viewer.isPresenting,
                  session.isViewing(item.conversation), support != .unavailable || item.canDelete
                    || session.openNote(for: item) != nil else { return }
            controls.menu = .init(id: item.id, support: support)
        }
    }

    @ViewBuilder private var spokenActions: some View {
        if item.canAnswer { Button("Reply", action: answer) }
        if item.hasDetails { Button("Message details") { if idle { controls.details = item.id } } }
        if item.takesReactions {
            let reacted = item.reaction(of: me) != nil
            Button(reacted ? "Change reaction" : "React", action: openMenu)
            if reacted {
                Button("Remove reaction") { Task { await session.react(nil, to: item.id) } }
            }
        }
        if item.savedKind != nil {
            Button("Save to camera roll") { Task { await session.saveItem(item.id) } }
        }
        if item.canDelete { Button("Delete") { controls.deletion = item.id } }
    }

    @ViewBuilder private var content: some View {
        switch item.content {
        case .setting:
            notice(timerNotice(author, item.policy?.duration ?? .oneDay), icon: "timer")
        case .savedNotice(let kind):
            notice(kind.notice(from: author), icon: "square.and.arrow.down")
        case let .text(body):
            let revealed = session.canReveal(item)
            let shared = BubbleMarks.shareLine(with: body)
            let text = shared ? Text(verbatim: body) + BubbleMarks.room(for: item)
                : Text(verbatim: body)
            let layout = shared ? AnyLayout(ZStackLayout(alignment: .bottomTrailing))
                : AnyLayout(VStackLayout(alignment: .trailing, spacing: 3))
            QuotedText {
                if let reply = item.reply { quote(reply).opacity(revealed ? 1 : 0) }
                layout {
                    Group {
                        if revealed {
                            text.accessibilityLabel(Text(verbatim: body)).accessibilityValue(spokenMarks)
                        } else {
                            // Lazy stacks can query a prefetched label even when the
                            // bubble is accessibility-hidden. Only use the body for layout.
                            text.hidden().accessibilityLabel("Unread message")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    // Under a wider quote, the marks still go to the edge.
                    .frame(maxWidth: item.reply == nil ? nil : .infinity, alignment: .leading)
                    .trackVisibility($visible)
                    BubbleMarks(item: item).accessibilityHidden(true)
                        .foregroundStyle(item.outgoing ? Color.onGlow.opacity(0.78) : .muted)
                }
            }
            .padding(.horizontal, 15).padding(.top, 10).padding(.bottom, reactions == nil ? 10 : 15)
            .foregroundStyle(item.outgoing ? Color.onGlow : .primary)
            .background(item.outgoing ? Color.glow : .bubble, in: bubble)
            .onTapGesture(count: 2, perform: like)
            .onLongPressGesture { menu?() }
            .accessibilityActions { spokenActions }
            .accessibilityHidden(!revealed)
        case let .video(_, playback, durationMS) where item.showsFrame:
            inlineVideo(playback, seconds: Int(ceil(Double(durationMS) / 1000)))
        case let .video(retention, playback, durationMS):
            mediaRow(retention, seconds: Int(ceil(Double(durationMS) / 1000)), playback: playback)
        case .photo(.saved, nil):
            let revealed = session.canReveal(item)
            inlinePhoto(revealed: revealed)
                .trackVisibility($visible)
                .mediaGestures(open: openSnap, menu: menu, twice: likes)
                .accessibilityActions { spokenActions }
                .allowsHitTesting(failed || revealed)
                .accessibilityHidden(!failed && !revealed)
                .task(id: session.viewer.generation) { await loadPreview() }
        case let .photo(retention, seconds):
            mediaRow(retention, seconds: seconds)
        }
    }

    private func notice(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.footnote.weight(.medium)).foregroundStyle(Color.muted)
            .multilineTextAlignment(.center)
            .trackVisibility($visible)
    }

    private func mediaRow(_ retention: Retention, seconds: Int?, playback: VideoPlayback? = nil) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: alignment, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 9))
        let video = playback != nil
        let kind = video ? "Video" : "Photo"
        let time = viewingTime(seconds)
        let value = playback.map { ($0 == .loop ? "Loop, " : "Play once, ") + time } ?? time
        return layout {
            if retention == .saved {
                let status = item.status.map(delivery)
                marker(status ?? "Open \(kind.lowercased())", video: video, accessory: "bookmark.fill",
                       seconds: seconds)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Open saved \(kind.lowercased())")
                    .accessibilityValue(status.map { "\($0), \(value)" } ?? value)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { openSnap() }
                    .mediaGestures(open: openSnap, menu: menu, twice: likes)
                    .accessibilityActions { spokenActions }
            } else if let status = item.status {
                opened(marker(delivery(status), video: video))
            } else if item.isUnread {
                let once = retention == .once
                marker("Open \(kind.lowercased())", video: video,
                       accessory: once ? nil : "arrow.counterclockwise", seconds: seconds)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openSnap() }
                .mediaGestures(open: openSnap, menu: menu)
                .accessibilityActions { spokenActions }
                .accessibilityLabel(video ? (once ? "Open video, View once" : "Open video, One replay")
                                          : (once ? "Open view once" : "Open replayable snap"))
                .accessibilityValue(video ? value : "Photo, \(value)")
                .disabled(session.viewer.isOpening || session.viewer.isPresenting)
            } else if session.viewer.replayIDs.contains(item.id) {
                marker(video ? "Replay video" : "Replay", video: video, accessory: "arrow.counterclockwise")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(video ? "Replay video" : "Replay")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { replay(video: video) }
                    .mediaGestures(open: { replay(video: video) }, menu: menu)
                    .accessibilityActions { spokenActions }
            } else {
                opened(marker("Opened", video: video))
            }
            Text(item.sent, style: .time).font(.caption).foregroundStyle(Color.muted).fixedSize()
        }
        .buttonStyle(.plain)
    }

    /// A row with nothing to open, but perhaps something to react to.
    @ViewBuilder private func opened(_ marker: some View) -> some View {
        if let menu {
            marker.onLongPressGesture(perform: menu).accessibilityActions { spokenActions }
        } else { marker.accessibilityActions { spokenActions } }
    }

    @ViewBuilder private func quote(_ reply: ItemReference) -> some View {
        if item.answersStory == true {
            Quote(original: nil, story: session.story(reply), answersStory: true, name: session.storyName(of: reply.author), bright: item.outgoing)
        } else {
            let original = session.original(of: reply, in: item.conversation)
            Quote(original: original, name: original.map(session.authorName), bright: item.outgoing)
                .contentShape(Rectangle())
                .onTapGesture { if idle, let original { controls.jump = original.id } }
                .accessibilityHint(original == nil ? "" : "Shows the original message")
        }
    }

    /// What the marks in the bubble mean, for VoiceOver.
    private var spokenMarks: String {
        var parts = [item.sent.formatted(date: .omitted, time: .shortened)]
        if let stage = item.stage, let status = item.status {
            parts.append(stage == .failed || item.group != nil ? delivery(status) : stage.rawValue.capitalized)
        }
        if let deadline = item.deadline { parts.append("Disappears in \(MessageTime.left(until: deadline, now: .now))") }
        return parts.joined(separator: ", ")
    }

    private func timerNotice(_ name: String, _ duration: ChatDuration) -> String {
        if item.group != nil && item.outgoing && item.status != .sent {
            let action = item.status == .failed ? "Couldn’t set" : "Setting"
            return "\(action) the chat timer to \(duration.label)"
        }
        return duration == .never ? "\(name) turned off the chat timer" :
            "\(name) set the chat timer to \(duration.label)"
    }

    private func delivery(_ status: SendStatus) -> String {
        if status == .sent, let opened = item.openedLabel { return opened }
        if status == .sent, item.isSnap == false, item.group == nil, let stage = item.stage { return stage.rawValue.capitalized }
        guard let progress = item.progress, !progress.recipients.isEmpty else { return status.rawValue.capitalized }
        if status == .queued { return "Queued for \(progress.queued)" }
        let sent = "Sent to \(progress.sent) of \(progress.recipients.count)"
        var parts = [sent]
        if progress.failed > 0 { parts.append("\(progress.failed) failed") }
        if progress.queued > 0 { parts.append("\(progress.queued) queued") }
        if let opened = item.openedLabel { parts.append(opened) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func failureAdvice(_ progress: GroupProgress) -> some View {
        if case .photo(let retention, _) = item.content, retention != .saved {
            Text("Take a new photo to try again.")
        } else if progress.requiresReview {
            switch item.content {
            case .text: Text("Check the recipients and timer, then compose a new message.")
            case .photo: Text("Check the recipients and timer, then take a new photo.")
            case .video: Text("Check the recipients and timer, then record a new video.")
            case .setting: Text("Check the recipients and choose a new timer.")
            case .savedNotice: EmptyView()
            }
        }
    }

    private var bubble: some Shape {
        UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: item.outgoing ? 20 : 6,
                               bottomTrailingRadius: item.outgoing ? 6 : 20, topTrailingRadius: 20)
    }

    private var metadata: some View {
        let layout = ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { details }
            VStack(alignment: alignment, spacing: 2) { details }
        }
        return layout.font(.caption).foregroundStyle(Color.muted).padding(.horizontal, 5)
    }

    @ViewBuilder private var details: some View {
        Text(item.sent, style: .time)
        if let status = item.status {
            Text(delivery(status))
                .foregroundStyle(status == .failed ? Color.caution : .muted)
        }
    }

    private var priorDuration: ChatDuration? {
        guard let duration = item.policy?.duration,
              duration != session.policy(for: item.conversation).duration else { return nil }
        return duration
    }

    // The chat's deletion policy can change after a photo or video was saved.
    private var savedLifetime: Text? {
        switch item.content {
        case .photo(.saved, _), .video(.saved, _, _):
            guard let duration = priorDuration else { return nil }
            return Text("Saved · \(duration.label)")
        default:
            return nil
        }
    }

    /// Legible on any picture.
    private var mediaMarks: some View {
        BubbleMarks(item: item).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.bottom, reactions == nil ? 9 : 15).padding(.top, 26)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func inlinePhoto(revealed: Bool) -> some View {
        ZStack {
            Color.lagoon
            if let preview, revealed {
                let displayed = uncovered && item.seenAt != nil
                Image(preview, scale: 1, label: Text("Saved photo"))
                    .resizable().scaledToFill().frame(width: 168, height: 218)
                    .accessibilityValue(spokenMarks)
                    .accessibilityHint("Opens full screen")
                    .accessibilityAction(named: "Open photo") { openSnap() }
                    .accessibilityRemoveTraits(.isButton)
                    .task(id: displayed) {
                        if displayed { await session.viewer.didDisplayInline(item) }
                    }
            } else if failed {
                Label("Open Photo", systemImage: "photo")
                    .accessibilityAction { openSnap() }
            } else {
                ProgressView()
            }
        }
        .frame(width: 168, height: 218)
        .overlay(alignment: .bottom) { mediaMarks }
        .clipShape(bubble)
        .overlay { bubble.stroke(.primary.opacity(0.15)) }
        .contentShape(bubble)
    }

    private func inlineVideo(_ playback: VideoPlayback, seconds: Int) -> some View {
        let value = [spokenMarks, playback == .loop ? "Loop" : "Play once", viewingTime(seconds)]
        return ZStack {
            Color.lagoon
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFill().frame(width: 168, height: 218)
            }
            if preview != nil || failed {
                Image(systemName: "play.fill").font(.title2).foregroundStyle(.white)
                    .frame(width: 54, height: 54).background(.black.opacity(0.55), in: Circle())
            } else {
                ProgressView()
            }
        }
        .frame(width: 168, height: 218)
        .overlay(alignment: .bottom) { mediaMarks }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 4) {
                if playback == .loop { Image(systemName: "repeat") }
                Text(VideoElapsed.text(seconds)).monospacedDigit()
            }
            .font(.caption.bold()).foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(.black.opacity(0.66), in: Capsule()).padding(10)
        }
        .clipShape(bubble)
        .overlay { bubble.stroke(.primary.opacity(0.15)) }
        .contentShape(bubble)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open saved video")
        .accessibilityValue(value.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openSnap() }
        .trackVisibility($visible)
        .mediaGestures(open: openSnap, menu: menu, twice: likes)
        .accessibilityActions { spokenActions }
        .task(id: session.viewer.generation) { await loadPreview() }
    }

    private func loadPreview() async {
        failed = false
        preview = nil
        do {
            let image = item.showsFrame ? try await session.viewer.frame(of: item.id, in: item.conversation)
                : try await session.viewer.preview(item.id, in: item.conversation)
            guard !Task.isCancelled, session.isViewing(item.conversation) else { return }
            preview = image
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func marker(_ title: String, video: Bool, accessory: String? = nil, seconds: Int? = nil) -> some View {
        let accent = video ? Color.glow : .photo
        return HStack(spacing: 7) {
            MediaGlyph(outgoing: item.outgoing, filled: item.outgoing ? item.openedLabel == nil : item.isUnread,
                       video: video, size: markerSize)
                .foregroundStyle(accent)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(item.status == .failed ? Color.caution : accent)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityValue(video ? "Video" : "Photo")
            if let accessory {
                Image(systemName: accessory).font(.caption.bold()).foregroundStyle(accent)
                    .accessibilityHidden(true)
            }
            if !item.outgoing, let seconds {
                if case .video(_, .loop, _) = item.content {
                    Image(systemName: "repeat").font(.caption.bold()).foregroundStyle(accent)
                        .accessibilityHidden(true)
                }
                Text("\(seconds)s").font(.caption.monospacedDigit()).foregroundStyle(Color.muted)
                    .fixedSize()
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func viewingTime(_ seconds: Int?) -> String {
        seconds.map { $0 == 1 ? "1 second" : "\($0) seconds" } ?? "Unlimited"
    }

    private func replay(video: Bool) {
        guard !controls.covered else { return }
        do {
            if video { try session.viewer.replayVideo(item.id) }
            else { _ = try session.viewer.replay(item.id) }
        } catch {
            // AirPlay leaves it for later.
            session.alert = session.viewer.replayIDs.contains(item.id) ? "Couldn’t play this video."
                : "That replay is no longer available."
        }
    }

    private func openSnap() {
        guard !controls.covered, !session.viewer.isOpening, !session.viewer.isPresenting else { return }
        session.openSnap(item.id, in: item.conversation)
    }
}

/// A bubble with reactions over its lower edge, on the side towards the middle of the screen.
private struct ReactedBubble: Layout {
    let trailing: Bool
    private let overlap: CGFloat = 9, inset: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        guard let bubble = sizes.first else { return .zero }
        guard sizes.count == 2 else { return bubble }
        return CGSize(width: max(bubble.width, sizes[1].width), height: bubble.height + sizes[1].height - overlap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let room = ProposedViewSize(width: proposal.width, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(room) }
        guard let bubble = sizes.first else { return }
        let x = trailing ? bounds.maxX - bubble.width : bounds.minX
        subviews[0].place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(bubble))
        guard sizes.count == 2 else { return }
        let counts = sizes[1], fits = counts.width + 2 * inset <= bubble.width
        // Counts wider than the bubble grow away from the screen's edge.
        let start = trailing ? (fits ? x + inset : bounds.maxX - counts.width)
            : (fits ? x + bubble.width - inset - counts.width : bounds.minX)
        subviews[1].place(at: CGPoint(x: start, y: bounds.minY + bubble.height - overlap), proposal: ProposedViewSize(counts))
    }
}

/// A quote as wide as the text below it, or wider if it needs to be.
private struct QuotedText: Layout {
    private let spacing: CGFloat = 7

    private func width(_ proposal: ProposedViewSize, _ subviews: Subviews) -> CGFloat {
        guard subviews.count == 2 else {
            return subviews.last?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)).width ?? 0
        }
        return min(proposal.width ?? .infinity, subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = width(proposal, subviews)
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for view in subviews {
            let room = ProposedViewSize(width: bounds.width, height: nil)
            view.place(at: CGPoint(x: bounds.minX, y: y), proposal: room)
            y += view.sizeThatFits(room).height + spacing
        }
    }
}

struct MediaGlyph: View {
    let outgoing: Bool
    let filled: Bool
    let video: Bool
    let size: CGFloat

    var body: some View {
        ZStack {
            if outgoing {
                let arrow = Path { path in
                    path.move(to: CGPoint(x: 0, y: 0))
                    path.addLine(to: CGPoint(x: size * 1.15, y: size / 2))
                    path.addLine(to: CGPoint(x: 0, y: size))
                    path.addLine(to: CGPoint(x: size * 0.17, y: size / 2))
                    path.closeSubpath()
                }
                if filled {
                    arrow
                } else {
                    // Keep the inner half of the stroke, including the notch.
                    arrow.stroke(style: StrokeStyle(lineWidth: size * 0.18, lineJoin: .miter))
                        .clipShape(arrow)
                }
            } else if filled {
                RoundedRectangle(cornerRadius: size * 0.22).fill()
            } else {
                RoundedRectangle(cornerRadius: size * 0.22).strokeBorder(lineWidth: size * 0.12)
            }
            if video && !outgoing {
                Image(systemName: "play.fill")
                    .font(.system(size: size * 0.39))
                    .foregroundStyle(filled ? Color.onGlow : .glow)
            }
        }
        .frame(width: outgoing ? size * 1.15 : size, height: size)
        .flipsForRightToLeftLayoutDirection(outgoing)
        .accessibilityHidden(true)
    }
}

private extension View {
    // Measure content before adding the bubble padding or timestamp. Even a
    // single visible line can be a tiny fraction of a multiline message.
    func trackVisibility(_ visible: Binding<Bool>) -> some View {
        onScrollVisibilityChange(threshold: 0.0001) { visible.wrappedValue = $0 }
    }

    // Holding media for its menu must never open it on release. With `twice`, a single tap waits to see
    // whether another follows.
    @ViewBuilder func mediaGestures(open: @escaping () -> Void, menu: (() -> Void)?, twice: (() -> Void)? = nil) -> some View {
        if let twice {
            gesture(LongPressGesture().exclusively(before: TapGesture(count: 2).exclusively(before: TapGesture())).onEnded { result in
                switch result {
                case .first: menu?()
                case .second(.first): twice()
                case .second(.second): open()
                }
            })
        } else {
            gesture(LongPressGesture().exclusively(before: TapGesture()).onEnded { result in
                switch result {
                case .first: menu?()
                case .second: open()
                }
            })
        }
    }
}
