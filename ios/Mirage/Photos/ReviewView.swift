import SwiftUI

struct ReviewView: View {
    @Environment(Session.self) private var session
    let draft: Session.CaptureDraft
    let replyTo: ConversationID?
    @State private var policy = Retention.once
    @State private var seconds: Int? = 10
    @State private var selection: ConversationID?
    /// Nil until a recipient is chosen here.
    @State private var storyChosen: Bool?
    @State private var inspecting: GroupDestination?
    @State private var sending = false
    @State private var hint: Retention?
    @State private var choosingRecipient = false
    @State private var choosingTime = false
    @State private var approvedTimer: ChatPolicy?
    @State private var checked: Target?
    @State private var retry = 0
    @State private var playbackHint: String?
    @State private var screen = CGSize.zero
    @ScaledMetric private var choiceHeight: CGFloat = 48

    private struct Target: Equatable {
        let thread: ConversationID
        let audience: GroupAudience?
        let card: Card?
        let needs: Capability
        let retry: Int
    }

    private var video: VideoReview? {
        if case .video(let video) = draft { return video }
        return nil
    }
    private var typing: Bool { session.captionDraft.typing }
    private var drawing: Bool { session.drawingDraft.active }
    /// Only a video sends its lines. On a photo they become part of the picture.
    private var drawingLimit: Int? { video == nil ? nil : SnapDrawing.maximumBytes }
    private var textLabel: String { video == nil ? "Text on photo" : "Text on video" }
    /// Where the picture is on the screen. A photo was already cropped to it.
    private var picture: CGRect {
        video.map { VideoFraming.frame(for: $0.draft.picture, in: screen) } ?? CGRect(origin: .zero, size: screen)
    }
    private var discard: String { video == nil ? "Discard photo" : "Discard video" }
    private var target: Target? {
        // Text on a clip can need a newer Mirage than the clip alone.
        guard let needs = session.videoMetadata?.capability, let thread, eligible else { return nil }
        return Target(thread: thread, audience: group?.roster, card: friend?.card, needs: needs, retry: retry)
    }
    private var timerChanged: Bool {
        video != nil && friend != nil && policy == .saved && approvedTimer != savedTimer
    }
    private var friends: [Friend] { session.inbox.friends.filter(\.canSend) }

    private var groups: [GroupDestination] {
        session.inbox.groups.compactMap { session.destination(for: $0.id) }
            .filter(\.canSend).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    private var thread: ConversationID? { replyTo ?? selection }
    /// It goes to My Story and not into a chat.
    private var story: Bool { replyTo == nil && (storyChosen ?? session.postsStory) }
    private var friend: Friend? {
        guard case .direct(let id) = thread else { return nil }
        return friends.first { $0.id == id }
    }
    private var group: GroupDestination? {
        guard case .group(let id) = thread else { return nil }
        return session.destination(for: id)
    }
    private var title: String? { story ? "My Story" : group?.title ?? friend?.groupName }
    private var savedTimer: ChatPolicy? {
        guard policy == .saved, !story else { return nil }
        if let group { return group.roster.unavailablePolicy == nil ? group.roster.policy : nil }
        return friend?.policy
    }
    private var change: String? {
        guard let group, let prior = session.photoReview else { return nil }
        return group.change(since: prior)
    }
    private var ready: Bool {
        story ? session.storyObstacle == nil : eligible && (video == nil || (target != nil && target == checked && video?.capabilityError == nil && !timerChanged))
    }
    private var eligible: Bool {
        if let group { return group.canSend && session.photoReview != nil && change == nil }
        return friend != nil && video?.hasAccess != false
    }
    private var pickerLabel: String { title ?? (groups.isEmpty ? "Choose friend" : "Choose recipient") }
    private var empty: Bool { replyTo == nil && friends.isEmpty && groups.isEmpty }

    var body: some View {
        ZStack {
            if session.canReviewPhoto {
                review
            } else {
                ContentUnavailableView {
                    Label(video == nil ? "Photo review paused" : "Video review paused", systemImage: "lock")
                } description: {
                    Text("Mirage needs to check your group before showing this snap.")
                } actions: {
                    Button("Try Again") { Task { await session.refresh() } }
                    Button(discard, role: .destructive) { session.discardReview() }
                }
                .background(Color.ink.ignoresSafeArea())
                .onAppear { choosingRecipient = false }
            }
        }
        // A membership change pauses the preview before refresh replaces the
        // old access grant. Keep the comparison open across that transition.
        .sheet(item: $inspecting) { prior in
            GroupRecipients(reviewed: prior) { updated in
                guard session.photoReview?.id == updated.id else { return }
                session.photoReview = updated
            }
        }
    }

    private var review: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 10) {
                    Button { session.discardReview() } label: { cornerIcon("xmark") }
                        .accessibilityLabel(discard)
                        .accessibilityHint("Return to the camera")
                        .coversPicture()
                    Button { Task { await session.saveReview() } } label: {
                        cornerIcon(SaveIcon(saved: session.saves.confirms(nil)))
                    }
                    .accessibilityLabel("Save to camera roll")
                    .disabled(!session.canSaveReview)
                    .coversPicture()
                    Button { session.drawingDraft.start() } label: { cornerIcon("scribble.variable") }
                        .accessibilityLabel(video == nil ? "Draw on photo" : "Draw on video")
                        .coversPicture()
                }
                .foregroundStyle(Color.glow)
                Spacer()
                sideControls
                    .coversPicture()
            }
            .padding(.horizontal, 6)
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            ViewThatFits(in: .vertical) {
                footer.fixedSize(horizontal: false, vertical: true)
                ScrollView { footer }.clipsControls()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .foregroundStyle(.white)
        .opacity(typing || drawing ? 0 : 1)
        .allowsHitTesting(!typing && !drawing)
        .accessibilityHidden(typing || drawing)
        .ignoresSafeArea(.keyboard)
        .backgroundPreferenceValue(ControlAreas.self) { areas in
            GeometryReader { geometry in
                Group {
                    switch draft {
                    case .photo(let photo):
                        // The encoder already cropped to this window.
                        Image(photo.image, scale: 1, label: Text("Snap preview"))
                            .resizable()
                    case .video(let video):
                        VideoReviewSurface(review: video)
                            .background(.black)
                            .onAppear { video.start() }
                            .onDisappear { video.stop() }
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .overlay { CameraShading() }
                .overlay {
                    // The canvas shows the lines while they are drawn.
                    if !drawing, let lines = session.drawingDraft.drawing { DrawingOverlay(drawing: lines, picture: picture) }
                }
                .overlay { if !typing, !drawing { text(behind: areas, in: geometry) } }
                .onChange(of: geometry.size, initial: true) { screen = geometry.size }
            }
            .ignoresSafeArea()
        }
        .overlay {
            // The size of the text depends on the screen.
            if typing, screen != .zero {
                @Bindable var session = session
                CaptionEditor(draft: $session.captionDraft, picture: picture, label: textLabel)
            } else if drawing, screen != .zero {
                @Bindable var session = session
                DrawingEditor(draft: $session.drawingDraft, picture: picture, limit: drawingLimit, caption: session.captionDraft.caption)
            }
        }
        .disabled(sending)
        #if DEBUG
        .task { if SyntheticScenario.opened == "sendto" { choosingRecipient = true } }
        #endif
        .sheet(isPresented: $choosingRecipient) {
            RecipientPicker(groups: groups, friends: friends, selection: selection, choseStory: story) {
                selection = nil
                storyChosen = true
                session.photoReview = nil
            } chooseGroup: { group in
                selection = .group(group.id)
                storyChosen = false
                session.photoReview = group
            } chooseFriend: { friend in
                selection = .direct(friend.id)
                storyChosen = false
                approvedTimer = friend.policy
                session.photoReview = nil
                retry += 1
            }
        }
        .onAppear { if approvedTimer == nil { approvedTimer = friend?.policy } }
        .task(id: target) { await checkSupport(target) }
        .task(id: playbackHint) {
            guard playbackHint != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            playbackHint = nil
        }
        .task { if replyTo == nil { await session.refresh() } }
        .task(id: hint) {
            guard hint != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            hint = nil
        }
    }

    @ViewBuilder private func text(behind areas: [ControlAreas.Area], in geometry: GeometryProxy) -> some View {
        let caption = session.captionDraft.caption
        ZStack {
            if let caption {
                CaptionOverlay(caption: caption, picture: picture, label: textLabel)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Edits the text. Swipe up or down to move it.")
                    .accessibilityAction { session.captionDraft.start() }
                    .accessibilityAdjustableAction { direction in
                        session.captionDraft.move(by: picture.height * (direction == .increment ? -0.05 : 0.05), in: picture.size)
                    }
            }
            CaptionSurface(hasText: caption != nil, controls: areas.filter { !$0.isNotice }.compactMap { $0.visible(in: geometry) },
                           notices: areas.filter(\.isNotice).compactMap { $0.visible(in: geometry) }) {
                session.captionDraft.start()
            } move: { distance in
                session.captionDraft.move(by: distance, in: picture.size)
            }
        }
    }

    private func cornerIcon(_ name: String) -> some View { cornerIcon(Image(systemName: name)) }

    private func cornerIcon(_ icon: some View) -> some View {
        icon
            .font(.system(size: 25, weight: .medium))
            .frame(width: 48, height: 48)
            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
            .background(.black.opacity(0.56), in: Circle())
            .contentShape(Rectangle())
    }

    private var sideControls: some View {
        VStack(alignment: .trailing, spacing: 2) {
            if !story {
                ForEach(Retention.allCases, id: \.self) { item in
                    option(item)
                }
            }
            if let video { videoOptions(video) }
            else if !story, policy != .saved { timerMenu }
        }
        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 24))
    }

    @ViewBuilder private var footer: some View {
        if empty || (replyTo != nil && title == nil) {
            VStack(spacing: 6) {
                Text("Choose a connected friend or an active group in Chats to send a snap.")
                Button("Discard and Open Chats") {
                    session.discardReview()
                    session.path = []
                    session.page = .chats
                }.frame(minHeight: 44)
            }
            .multilineTextAlignment(.center)
            .padding().background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
            .coversPicture()
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let group {
                    if let change {
                        Button { inspecting = session.photoReview } label: {
                            Label("\(change). Tap to review before sending.", systemImage: "exclamationmark.circle")
                        }
                        .noticeStyle().coversPicture()
                    } else if !group.canSend {
                        Text("Sending paused. Check group details.").notice()
                    }
                }
                if story, let obstacle = session.storyObstacle { Text(obstacle).notice() }
                if let video, video.soundLost {
                    Text("Recording stopped because the microphone was interrupted.").notice()
                }
                if let video, video.failed {
                    Text("Can’t preview this video. Check your audio output or record again.").notice()
                }
                if let video, !video.hasAccess, friend != nil {
                    Text("Verification changed. Choose the recipient again.").notice()
                }
                if target != nil, checked != target || video?.capabilityError != nil {
                    if let capabilityError = video?.capabilityError {
                        videoNotice(capabilityError)
                    } else {
                        ProgressView("Checking video support…").tint(.white).showsOverPicture()
                    }
                }
                if timerChanged {
                    Button("Chat timer changed. Confirm new timer") { approvedTimer = savedTimer }.noticeStyle().coversPicture()
                }
                if let savedTimer {
                    Text("Chat timer · \(savedTimer.duration.label)")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 18))
                        .showsOverPicture()
                }
                HStack(spacing: 12) {
                    destination.coversPicture()
                    Spacer(minLength: 0)
                    sendButton.coversPicture()
                }
            }
        }
    }

    // Only its button takes touches. Each other part has to let them through by itself.
    private func videoNotice(_ issue: VideoReview.CapabilityError) -> some View {
        HStack(spacing: 12) {
            Image(systemName: issue == .updateRequired ? "arrow.up.circle.fill" : "exclamationmark.circle")
                .font(.title2).foregroundStyle(Color.glow).accessibilityHidden(true)
                .allowsHitTesting(false)
            Text(verbatim: issue.message(friend: friend?.groupName))
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
            Button { retry += 1 } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.body.bold()).foregroundStyle(Color.glow)
                    .frame(width: 44, height: 44)
                    .background(Color.glow.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Check again")
            .coversPicture()
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .background { RoundedRectangle(cornerRadius: 21).fill(Color.ink.opacity(0.92)).allowsHitTesting(false) }
        .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(Color.glow.opacity(0.22)).allowsHitTesting(false) }
        .coversPicture(isNotice: true)
    }

    private var sendButton: some View {
        let label = title.map { "Send to \($0)" } ?? "Send"
        let details = [story ? "My Story, \(session.shelf.audienceLabel)" : group?.count ?? title,
                       story ? nil : policy.label, savedTimer?.duration.label,
                       story ? nil : video.map { $0.playback == .loop ? "Loop" : "Play once" },
                       video.map { $0.muted ? "Muted" : "Sound on" }]
            .compactMap { $0 }.joined(separator: ", ")
        return Button(action: send) {
            ZStack {
                Circle().fill(ready ? Color.glow : Color.white.opacity(0.55))
                if sending {
                    ProgressView().tint(.ink)
                } else {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 24, weight: .bold))
                        .rotationEffect(.degrees(45)).offset(x: 1)
                        .foregroundStyle(Color.ink)
                }
            }
            .frame(width: 56, height: 56)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(group == nil ? "Send" : label)
        .accessibilityValue(details)
        .disabled(!ready)
    }

    @ViewBuilder private var destination: some View {
        if replyTo == nil {
            Button { choosingRecipient = true } label: { recipient }
                .buttonStyle(.plain)
                .accessibilityLabel(pickerLabel)
        } else {
            recipient
        }
    }

    private var recipient: some View {
        RecipientLabel(text: pickerLabel, chosen: title != nil, isGroup: group != nil, isStory: story, emoji: group?.emoji,
                       choosable: replyTo == nil)
    }

    private var timerMenu: some View {
        Button { choosingTime = true } label: {
            ZStack {
                Circle().strokeBorder(lineWidth: 2.3).frame(width: 27, height: 27)
                Capsule().frame(width: 9, height: 2.5).offset(y: -16)
                Capsule().frame(width: 5, height: 2.5).rotationEffect(.degrees(45)).offset(x: 11, y: -11)
                Text(seconds.map(String.init) ?? "∞")
                    .font(.system(size: seconds == nil ? 19 : 13, weight: .bold, design: .rounded))
            }
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Timer").accessibilityValue(seconds.map { "\($0) s" } ?? "∞")
        .popover(isPresented: $choosingTime) {
            List {
                ForEach(1...10, id: \.self) { value in
                    Button("\(value) s") { seconds = value; choosingTime = false }
                }
                Button("∞") { seconds = nil; choosingTime = false }
            }
            .listStyle(.plain)
            .frame(width: 152, height: min(530, choiceHeight * 11))
            .presentationCompactAdaptation(.popover)
        }
    }

    private func option(_ item: Retention) -> some View {
        let selected = policy == item
        return Button {
            policy = item
            hint = item
        } label: {
            Group {
                if item == .once && selected {
                    Text("1").font(.system(size: 21, weight: .bold, design: .rounded))
                } else {
                    Image(systemName: item == .replay ? "arrow.clockwise" : item.icon)
                        .font(.system(size: item == .once ? 27 : 24, weight: .medium))
                }
            }
            .foregroundStyle(selected ? Color.ink : .white)
            .frame(width: 36, height: 36)
            .background(selected ? Color.glow : .clear, in: Circle())
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .overlay(alignment: .trailing) {
            if hint == item { ChoiceHint(text: item.label, screen: screen.width) }
        }
        .accessibilityLabel(item.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func checkSupport(_ request: Target?) async {
        checked = nil
        guard let request, let video else { return }
        video.capabilityError = nil
        do {
            if case .direct(let id) = request.thread {
                let access = try await session.pairing.vault.inspect { state, vault in
                    guard state.canTransferVideo(to: id), state.contacts[id]?.card == request.card
                    else { throw Pairing.Failure.notReady }
                    return vault.viewingAccess(for: id)
                }
                guard !Task.isCancelled, request == target else { return }
                video.bind(access)
            }
            let supported = try await session.exchange.supportsVideo(to: request.thread, audience: request.audience,
                                                                     needs: request.needs)
            guard !Task.isCancelled, request == target else { return }
            if supported { checked = request }
            else { video.capabilityError = .updateRequired }
        } catch {
            guard !Task.isCancelled, request == target else { return }
            video.capabilityError = .checkFailed
            await session.refresh()
        }
    }

    @ViewBuilder private func videoOptions(_ video: VideoReview) -> some View {
        // A story always plays once, and then the next one.
        if !story { playbackChoice(video) }
        Button { video.toggleMute() } label: {
            Image(systemName: video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 23, weight: .medium))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }
        .disabled(!video.draft.hasAudio)
        .background {
            // The system dims a disabled icon. A darker spot keeps it readable over bright video.
            if !video.draft.hasAudio { Circle().fill(.black.opacity(0.5)).frame(width: 36, height: 36) }
        }
        .accessibilityLabel(!video.draft.hasAudio ? "No audio" : video.muted ? "Unmute video" : "Mute video")
        if !video.playing {
            Button { video.replay() } label: {
                Image(systemName: "arrow.counterclockwise.circle.fill").font(.system(size: 27))
                    .frame(width: 48, height: 48).contentShape(Rectangle())
            }
            .accessibilityLabel("Replay preview")
        }
    }

    private func playbackChoice(_ video: VideoReview) -> some View {
        let looping = video.playback == .loop
        return Button {
            video.playback = looping ? .once : .loop
            playbackHint = looping ? "Play once" : "Loop"
            if !looping && !video.playing { video.replay() }
        } label: {
            Image(systemName: looping ? "repeat" : "play.circle")
                .font(.system(size: 27, weight: .medium))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }
        .accessibilityLabel(looping ? "Loop" : "Play once")
        .accessibilityValue("\(Double(video.draft.durationMS) / 1_000, specifier: "%g") seconds")
        .accessibilityHint(looping ? "Change to Play once" : "Change to Loop")
        .overlay(alignment: .trailing) {
            if let playbackHint { ChoiceHint(text: playbackHint, screen: screen.width) }
        }
    }

    private func send() {
        guard ready, !sending else { return }
        sending = true
        if story {
            Task {
                defer { sending = false }
                await session.postStory()
            }
            return
        }
        // Saved photos use the chat timer. Keep the chosen viewing time for switching back.
        let viewingSeconds = policy == .saved ? nil : seconds
        Task { [friend, group, policy, savedTimer, video, thread] in
            defer { sending = false }
            if let video, let thread, session.videoReview === video {
                await session.sendVideo(playback: video.playback, retention: policy, to: thread,
                                        audience: group?.roster, policy: savedTimer)
                if video.capabilityError != nil { checked = nil }
            } else if case .photo(let draft) = draft, let group {
                await session.sendGroup(.photo(draft.photo, seconds: viewingSeconds, retention: policy),
                                        expected: group.roster)
            } else if video == nil, let friend {
                await session.sendPhoto(to: friend.id, seconds: viewingSeconds, retention: policy, expectedPolicy: savedTimer)
            }
        }
    }
}

/// Names a choice for a moment, beside its button.
struct ChoiceHint: View {
    let text: String
    let screen: CGFloat

    // The button offers only its own width.
    var body: some View {
        Text(text).font(.subheadline.bold()).multilineTextAlignment(.trailing)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 18))
            .frame(width: max(0, screen - 64), alignment: .trailing)
            .fixedSize().offset(x: -50)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Who gets the snap, or an invitation to choose. It sits beside the send button.
struct RecipientLabel: View {
    let text: String
    let chosen: Bool
    let isGroup: Bool
    var isStory = false
    var emoji: String?
    let choosable: Bool

    var body: some View {
        HStack(spacing: 9) {
            Group {
                if let emoji {
                    Text(verbatim: emoji).font(.system(size: 17))
                } else if isStory {
                    Image(systemName: "rectangle.stack.fill")
                } else if isGroup {
                    Image(systemName: "person.2.fill")
                } else if chosen {
                    Text(String(text.prefix(1)).uppercased())
                } else {
                    Image(systemName: "person.badge.plus")
                }
            }
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(Color.ink)
            .frame(width: 28, height: 28)
            .background(Color.glow, in: Circle())
            .accessibilityHidden(true)
            // Any larger and a word like "recipient" would break. It is large already.
            Text(text)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .font(.headline).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if choosable {
                Image(systemName: "chevron.down").font(.subheadline.bold())
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 10).padding(.trailing, 16).padding(.vertical, 8)
        .frame(minHeight: 46)
        .background(.black.opacity(0.56), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.16)))
    }
}

struct CameraShading: View {
    var body: some View {
        LinearGradient(stops: [
            .init(color: .black.opacity(0.3), location: 0),
            .init(color: .clear, location: 0.22),
            .init(color: .clear, location: 0.69),
            .init(color: .black.opacity(0.48), location: 1)
        ], startPoint: .top, endPoint: .bottom)
        .allowsHitTesting(false)
    }
}

private extension View {
    func notice() -> some View { noticeStyle().showsOverPicture() }

    func noticeStyle() -> some View {
        font(.subheadline.bold())
            .foregroundStyle(.orange)
            .padding(12)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
    }

    /// For a notice without a button. On iOS 18 its text and background would take touches.
    func showsOverPicture() -> some View { allowsHitTesting(false).coversPicture(isNotice: true) }
}
