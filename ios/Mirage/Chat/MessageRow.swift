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

    private var author: String {
        if item.outgoing { return "You" }
        if case .group(let id) = item.conversation, let peer = item.author {
            return session.details(for: id)?.name(peer) ?? "Member"
        }
        return session.friend(item.peer)?.name ?? "Your friend"
    }

    var body: some View {
        @Bindable var controls = controls
        HStack(spacing: 0) {
            if item.outgoing || item.isNotice { Spacer(minLength: 32) }
            VStack(alignment: alignment, spacing: 4) {
                if case .group = item.conversation, !item.outgoing, !item.isNotice {
                    Text(author).font(.subheadline.bold()).foregroundStyle(Color.glow)
                }
                content
                    .confirmDeletion(of: item.id, $controls.deletion)
                    .anchorPreference(key: ItemMenuAnchor.self, value: .bounds) { controls.menu?.id == item.id ? $0 : nil }
                    .task(id: readable) {
                        guard readable, !Task.isCancelled else { return }
                        let committed = await session.markSeen(item.id)
                        if !committed && !Task.isCancelled { readFailed = true }
                    }
                if readFailed && item.isUnread {
                    Button("Couldn’t update history. Retry", systemImage: "arrow.clockwise") {
                        readFailed = false
                    }
                    .font(.footnote).frame(minHeight: 44)
                }
                if item.inline || item.showsFrame, let reactions {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { counts(reactions); metadata }
                        VStack(alignment: alignment, spacing: 6) { counts(reactions); metadata }
                    }
                } else if item.inline || item.showsFrame {
                    metadata
                } else {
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
        .onChange(of: item.status.map(delivery)) { _, status in
            if let status, session.isViewing(item.conversation),
               !controls.covered, !session.viewer.isPresenting {
                AccessibilityNotification.Announcement(status).post()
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

    private func counts(_ reactions: ReactionSummary) -> some View {
        var show: (() -> Void)?
        if case .group = item.conversation { show = { controls.reactors = item.id } }
        return ReactionCounts(summary: reactions, show: show)
    }

    /// Nil if holding this row has nothing to offer.
    private var menu: (() -> Void)? {
        guard item.takesReactions || item.canDelete else { return nil }
        return { openMenu() }
    }

    private func openMenu() {
        guard !controls.covered, !session.viewer.isOpening, !session.viewer.isPresenting else { return }
        Task {
            let support = await session.reactionSupport(for: item.id)
            guard !controls.covered, !session.viewer.isOpening, !session.viewer.isPresenting,
                  session.isViewing(item.conversation), support != .unavailable || item.canDelete else { return }
            controls.menu = .init(id: item.id, support: support)
        }
    }

    @ViewBuilder private var spokenActions: some View {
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
            Group {
                if revealed {
                    Text(verbatim: body)
                } else {
                    // Lazy stacks can query a prefetched label even when the
                    // bubble is accessibility-hidden. Only use the body for layout.
                    Text(verbatim: body).hidden().accessibilityLabel("Unread message")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .trackVisibility($visible)
            .padding(.horizontal, 15).padding(.vertical, 10)
            .foregroundStyle(item.outgoing ? Color.ink : .white)
            .background(item.outgoing ? Color.glow : .white.opacity(0.1), in: bubble)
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
                .mediaGestures(open: openSnap, menu: menu)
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
                    .mediaGestures(open: openSnap, menu: menu)
                    .accessibilityActions { spokenActions }
            } else if let status = item.status {
                opened(marker(delivery(status), video: video))
            } else if item.isUnread {
                let once = retention == .once
                Button(action: openSnap) {
                    marker("Open \(kind.lowercased())", video: video,
                           accessory: once ? nil : "arrow.counterclockwise", seconds: seconds)
                }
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
        } else { marker }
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
                .foregroundStyle(status == .failed ? .orange : Color.muted)
        }
        if case .text = item.content, let duration = priorDuration {
            Label(duration.label, systemImage: "timer")
        } else if savedImage || item.showsFrame, let savedLifetime {
            savedLifetime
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

    private func inlinePhoto(revealed: Bool) -> some View {
        ZStack {
            Color.lagoon
            if let preview, revealed {
                let displayed = uncovered && item.seenAt != nil
                Image(preview, scale: 1, label: Text("Saved photo"))
                    .resizable().scaledToFill().frame(width: 168, height: 218)
                    .accessibilityHint("Opens full screen")
                    .accessibilityAction(named: "Open photo") { openSnap() }
                    .accessibilityRemoveTraits(.isButton)
                    .task(id: displayed) {
                        if displayed { await session.viewer.didDisplayInline(item) }
                    }
            } else if failed {
                Label("Open photo", systemImage: "photo")
                    .accessibilityAction { openSnap() }
            } else {
                ProgressView()
            }
        }
        .frame(width: 168, height: 218)
        .overlay(alignment: .bottomTrailing) {
            if !item.outgoing {
                Text("∞").font(.headline).accessibilityLabel("Unlimited viewing time")
                    .padding(.horizontal, 9).padding(.vertical, 2)
                    .background(.black.opacity(0.66), in: Capsule()).padding(10)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(bubble)
        .overlay { bubble.stroke(.white.opacity(0.15)) }
        .contentShape(bubble)
    }

    private func inlineVideo(_ playback: VideoPlayback, seconds: Int) -> some View {
        let status = item.status.map(delivery)
        let value = [status, playback == .loop ? "Loop" : "Play once", viewingTime(seconds)].compactMap { $0 }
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
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 4) {
                if playback == .loop { Image(systemName: "repeat") }
                Text(VideoElapsed.text(seconds)).monospacedDigit()
            }
            .font(.caption.bold())
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(.black.opacity(0.66), in: Capsule()).padding(10)
        }
        .clipShape(bubble)
        .overlay { bubble.stroke(.white.opacity(0.15)) }
        .contentShape(bubble)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open saved video")
        .accessibilityValue(value.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openSnap() }
        .trackVisibility($visible)
        .mediaGestures(open: openSnap, menu: menu)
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
        let accent = video ? Color.glow : MediaGlyph.photoColor
        return HStack(spacing: 7) {
            MediaGlyph(outgoing: item.outgoing, filled: item.outgoing ? item.openedLabel == nil : item.isUnread,
                       video: video, size: markerSize)
                .foregroundStyle(accent)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(item.status == .failed ? .orange : accent)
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

struct MediaGlyph: View {
    static let photoColor = Color(red: 1, green: 0.42, blue: 0.59)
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
                    .foregroundStyle(filled ? Color.ink : Color.glow)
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

    // Holding media for its menu must never open it on release.
    func mediaGestures(open: @escaping () -> Void, menu: (() -> Void)?) -> some View {
        gesture(LongPressGesture().exclusively(before: TapGesture()).onEnded { result in
            switch result {
            case .first: menu?()
            case .second: open()
            }
        })
    }
}
