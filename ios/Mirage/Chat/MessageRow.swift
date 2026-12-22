import SwiftUI

struct MessageRow: View {
    @Environment(Session.self) private var session
    @Environment(ThreadControls.self) private var controls
    let item: ChatItem
    @State private var visible = false
    @State private var preview: CGImage?
    @State private var failed = false
    @State private var readFailed = false

    private var savedImage: Bool { item.content == .photo(retention: .saved, seconds: nil) }

    private var readable: Bool {
        visible && !readFailed && item.isUnread && item.inline && (!savedImage || preview != nil)
            && !controls.covered && session.alert == nil && !session.viewer.isOpening
            && !session.viewer.isPresenting && session.isViewing(item.conversation)
    }

    private var alignment: HorizontalAlignment {
        item.content == .setting ? .center : item.outgoing ? .trailing : .leading
    }

    private var author: String {
        if item.outgoing { return "You" }
        if case .group(let id) = item.conversation, let peer = item.author {
            return session.details(for: id)?.name(peer) ?? "Member"
        }
        return session.friend(item.peer)?.name ?? "Your friend"
    }

    var body: some View {
        HStack(spacing: 0) {
            if item.outgoing || item.content == .setting { Spacer(minLength: 32) }
            VStack(alignment: alignment, spacing: 4) {
                if case .group = item.conversation, !item.outgoing, item.content != .setting {
                    Text(author).font(.subheadline.bold()).foregroundStyle(Color.glow)
                }
                content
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
                metadata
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
            if !item.outgoing || item.content == .setting { Spacer(minLength: 32) }
        }
        .onChange(of: item.progress) {
            if let status = item.status, session.isViewing(item.conversation),
               !controls.covered, !session.viewer.isPresenting {
                AccessibilityNotification.Announcement(delivery(status)).post()
            }
        }
        .onDisappear {
            preview = nil
            visible = false
        }
    }

    @ViewBuilder private var content: some View {
        switch item.content {
        case .setting:
            let name = author
            let duration = item.policy?.duration ?? .oneDay
            Label(timerNotice(name, duration), systemImage: "timer")
                .font(.footnote.weight(.medium)).foregroundStyle(Color.muted)
                .multilineTextAlignment(.center)
                .trackVisibility($visible)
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
            .deletable { controls.deletion = item.id }
            .accessibilityHidden(!revealed)
        case let .video(retention, playback, durationMS):
            videoMarker(retention, playback: playback, seconds: Int(ceil(Double(durationMS) / 1000)))
        case .photo(.saved, nil):
            let revealed = session.canReveal(item)
            inlinePhoto(revealed: revealed)
                .trackVisibility($visible)
                .savedMediaGestures(open: openSnap) { controls.deletion = item.id }
                .allowsHitTesting(failed || revealed)
                .accessibilityHidden(!failed && !revealed)
                .task(id: session.viewer.generation) { await loadPreview() }
        case let .photo(.saved, seconds):
            marker("Saved photo", icon: "timer", seconds: seconds, opens: true)
                .contentShape(bubble)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Open saved photo")
                .accessibilityValue(viewingTime(seconds))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openSnap() }
                .savedMediaGestures(open: openSnap) { controls.deletion = item.id }
        case let .photo(retention, seconds):
            let once = retention == .once
            if item.isUnread {
                Button(action: openSnap) {
                    marker(once ? "View once" : "One replay", icon: retention.icon, seconds: seconds, opens: true)
                }
                .accessibilityLabel(once ? "Open view once" : "Open replayable snap")
                .accessibilityValue(viewingTime(seconds))
                .disabled(session.viewer.isOpening || session.viewer.isPresenting)
            } else if item.outgoing {
                marker(once ? "View once" : "One replay", icon: retention.icon, seconds: seconds, opens: false)
            } else if session.viewer.replayID == item.id {
                Button("Replay", systemImage: "arrow.counterclockwise") {
                    do { _ = try session.viewer.replay() }
                    catch { session.alert = "That replay is no longer available." }
                }
                .font(.headline).padding(.horizontal, 16).frame(minHeight: 46)
                .background(Color.lagoon, in: bubble)
            } else {
                Label("Opened", systemImage: "camera").foregroundStyle(Color.muted)
            }
        }
    }

    @ViewBuilder private func videoMarker(_ retention: Retention, playback: VideoPlayback, seconds: Int) -> some View {
        let icon = playback == .loop ? "repeat" : "play.fill"
        let mode = playback == .loop ? "Loop" : "Play once"
        if retention == .saved {
            marker("Saved video", icon: icon, seconds: seconds, opens: true)
                .contentShape(bubble)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Open saved video")
                .accessibilityValue("\(mode), \(viewingTime(seconds))")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openSnap() }
                .savedMediaGestures(open: openSnap) { controls.deletion = item.id }
        } else if item.isUnread {
            let title = retention == .once ? "View once" : "One replay"
            Button(action: openSnap) { marker(title, icon: icon, seconds: seconds, opens: true) }
                .accessibilityLabel("Open video, \(title)")
                .accessibilityValue("\(mode), \(viewingTime(seconds))")
                .disabled(session.viewer.isOpening || session.viewer.isPresenting)
        } else if item.outgoing {
            marker("Video", icon: "video", seconds: seconds, opens: false)
        } else if session.viewer.replayID == item.id {
            Button("Replay video", systemImage: "arrow.counterclockwise") {
                do { try session.viewer.replayVideo() }
                catch { session.alert = "That replay is no longer available." }
            }
            .font(.headline).padding(.horizontal, 16).frame(minHeight: 46)
            .background(Color.lagoon, in: bubble)
        } else {
            Label("Opened", systemImage: "video").foregroundStyle(Color.muted)
        }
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
        guard let progress = item.progress, !progress.recipients.isEmpty else { return status.rawValue.capitalized }
        if status == .queued { return "Queued for \(progress.queued)" }
        let sent = "Sent to \(progress.sent) of \(progress.recipients.count)"
        var parts = [sent]
        if progress.failed > 0 { parts.append("\(progress.failed) failed") }
        if progress.queued > 0 { parts.append("\(progress.queued) queued") }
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
        if item.content != .setting, let duration = item.policy?.duration,
           duration != session.policy(for: item.conversation).duration {
            Label(duration.label, systemImage: "timer")
        }
    }

    private func inlinePhoto(revealed: Bool) -> some View {
        ZStack {
            Color.lagoon
            if let preview, revealed {
                Image(preview, scale: 1, label: Text("Saved photo"))
                    .resizable().scaledToFill().frame(width: 168, height: 218)
                    .accessibilityHint("Opens full screen")
                    .accessibilityAction(named: "Open photo") { openSnap() }
                    .accessibilityRemoveTraits(.isButton)
            } else if failed {
                Label("Open photo", systemImage: "photo")
                    .accessibilityAction { openSnap() }
            } else {
                ProgressView()
            }
        }
        .frame(width: 168, height: 218)
        .overlay(alignment: .bottomTrailing) {
            Text("∞").font(.headline).accessibilityLabel("Unlimited viewing time")
                .padding(.horizontal, 9).padding(.vertical, 2)
                .background(.black.opacity(0.66), in: Capsule()).padding(10)
                .allowsHitTesting(false)
        }
        .clipShape(bubble)
        .overlay { bubble.stroke(.white.opacity(0.15)) }
        .contentShape(bubble)
    }

    private func loadPreview() async {
        failed = false
        preview = nil
        do {
            let image = try await session.viewer.preview(item.id, in: item.conversation)
            guard !Task.isCancelled, session.isViewing(item.conversation) else { return }
            preview = image
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func marker(_ title: String, icon: String, seconds: Int?, opens: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.title3)
            Text(title).font(.subheadline.weight(.semibold))
            Text(seconds.map { "\($0) s" } ?? "∞").font(.subheadline)
            if opens { Image(systemName: "chevron.right").font(.caption.bold()) }
        }
        .padding(.horizontal, 15).frame(minHeight: 48)
        .foregroundStyle(opens ? Color.glow : .muted)
        .background(opens ? Color.lagoon : .white.opacity(0.08), in: bubble)
    }

    private func viewingTime(_ seconds: Int?) -> String {
        seconds.map { $0 == 1 ? "1 second" : "\($0) seconds" } ?? "Unlimited"
    }

    private func openSnap() {
        guard !controls.covered, !session.viewer.isOpening, !session.viewer.isPresenting else { return }
        if let replay = session.viewer.replayID {
            switch item.content {
            case .photo(.replay, _), .video(.replay, _, _):
                controls.replacement = (item.id, replay)
                return
            default: break
            }
        }
        session.openSnap(item.id, in: item.conversation)
    }
}

private extension View {
    // Measure content before adding the bubble padding or timestamp. Even a
    // single visible line can be a tiny fraction of a multiline message.
    func trackVisibility(_ visible: Binding<Bool>) -> some View {
        onScrollVisibilityChange(threshold: 0.0001) { visible.wrappedValue = $0 }
    }

    func deletable(_ action: @escaping () -> Void) -> some View {
        onLongPressGesture(perform: action)
            .accessibilityAction(named: "Delete", action)
    }

    // Holding saved media to delete it must never open it on release.
    func savedMediaGestures(open: @escaping () -> Void, delete: @escaping () -> Void) -> some View {
        gesture(LongPressGesture().exclusively(before: TapGesture()).onEnded { result in
            switch result {
            case .first: delete()
            case .second: open()
            }
        })
        .accessibilityAction(named: "Delete", delete)
    }
}
