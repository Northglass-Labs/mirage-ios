import SwiftUI

struct ReviewView: View {
    @Environment(Session.self) private var session
    @Environment(\.dynamicTypeSize) private var typeSize
    let draft: Session.CaptureDraft
    let replyTo: ConversationID?
    @State private var inspecting: GroupDestination?
    /// What the button that was tapped sends.
    @State private var sending: Retention?
    @State private var choosingRecipient = false
    @State private var choosingTime = false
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
    private var options: ShotOptions { session.shotOptions }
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
        // Until one was shown here, none can have changed.
        guard friend != nil, let shown = options.approvedTimer else { return false }
        return shown != chatTimer
    }
    private var friends: [Friend] { session.inbox.friends.filter(\.canSend) }

    private var groups: [GroupDestination] {
        session.inbox.groups.compactMap { session.destination(for: $0.id) }
            .filter(\.canSend).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    private var thread: ConversationID? { replyTo ?? options.recipient }
    /// It goes to My Story and not into a chat.
    private var story: Bool { replyTo == nil && (options.story ?? session.postsStory) }
    private var friend: Friend? {
        guard case .direct(let id) = thread else { return nil }
        return friends.first { $0.id == id }
    }
    private var group: GroupDestination? {
        guard case .group(let id) = thread else { return nil }
        return session.destination(for: id)
    }
    private var title: String? { story ? "My Story" : group?.title ?? friend?.groupName }
    /// The camera was opened for a chat or for My Story, so the review says who gets it. Otherwise Send To does.
    private var named: Bool { replyTo != nil || session.postsStory }
    /// How long what is sent into the chat stays there.
    private var chatTimer: ChatPolicy? {
        guard !story else { return nil }
        if let group { return group.roster.unavailablePolicy == nil ? group.roster.policy : nil }
        return friend?.policy
    }
    private var change: String? {
        guard let group, let prior = session.photoReview else { return nil }
        return group.change(since: prior)
    }
    /// For the one who is chosen.
    private var choices: SendChoices {
        SendChoices(target: story ? .story : group != nil ? .group : friend != nil ? .friend : .none,
                    isVideo: video != nil, holdsBoth: isHeld, timerChanged: timerChanged)
    }
    /// On the review itself. From the camera page it names nobody, also after somebody was marked in the list.
    private var reviewChoices: SendChoices {
        var choices = choices
        if !named { choices.target = .none }
        return choices
    }
    private var isHeld: Bool {
        if story { return session.storyObstacle != nil }
        return !eligible || (video != nil && (target == nil || target != checked || video?.capabilityError != nil))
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
        .disabled(sending != nil)
        #if DEBUG
        .task { await showSendTo() }
        #endif
        .sheet(isPresented: $choosingRecipient) {
            RecipientPicker(groups: groups, friends: friends, selection: options.recipient, choseStory: story,
                            chooseStory: chooseStory, chooseGroup: choose, chooseFriend: choose) { sendBar }
                .disabled(sending != nil)
                // An alert's buttons are blue, and so would be everything before it.
                .tint(.glow)
                // The app's own alert can't appear over a sheet, and would be lost.
                .alert(Binding { session.listsRecipients ? session.alert : nil } set: { session.alert = $0 })
                .onAppear { session.listsRecipients = true }
                .onDisappear { session.listsRecipients = false }
        }
        .onChange(of: friend?.policy, initial: true) { _, timer in
            if options.approvedTimer == nil { session.shotOptions.approvedTimer = timer }
        }
        .task(id: target) { await checkSupport(target) }
        .task(id: playbackHint) {
            guard playbackHint != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            playbackHint = nil
        }
        .task { if replyTo == nil { await session.refresh() } }
    }

    private func chooseStory() {
        session.shotOptions.recipient = nil
        session.shotOptions.story = true
        session.photoReview = nil
    }

    private func choose(_ group: GroupDestination) {
        session.shotOptions.recipient = .group(group.id)
        session.shotOptions.story = false
        session.photoReview = group
    }

    private func choose(_ friend: Friend) {
        session.shotOptions.recipient = .direct(friend.id)
        session.shotOptions.story = false
        session.shotOptions.approvedTimer = friend.policy
        session.photoReview = nil
        retry += 1
    }

    #if DEBUG
    /// `-mirage-open sendtofriend`, `sendtogroup` and `sendtostory` choose one as well.
    private func showSendTo() async {
        guard let screen = SyntheticScenario.opened, screen.hasPrefix("sendto") else { return }
        choosingRecipient = true
        // The groups are known after a refresh, and who can see a story after a sync.
        for _ in 0..<50 where groups.isEmpty || session.storyObstacle != nil { try? await Task.sleep(for: .milliseconds(100)) }
        switch screen {
        case "sendtofriend": if let friend = friends.first { choose(friend) }
        case "sendtogroup": if let group = groups.first { choose(group) }
        case "sendtostory": chooseStory()
        default: break
        }
    }
    #endif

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
            if let video { videoOptions(video, story: reviewChoices.target == .story) }
            else if reviewChoices.showsViewingTime { timerMenu }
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
                if let video, video.soundLost {
                    Text("Recording stopped because the microphone was interrupted.").notice()
                }
                if let video, video.failed {
                    Text("Can’t preview this video. Check your audio output or record again.").notice()
                }
                if named {
                    recipientNotices
                    besideButtons(reviewChoices) { destination.coversPicture() }
                } else {
                    sendButtons(reviewChoices).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    /// At the bottom of Send To, once somebody is chosen there.
    @ViewBuilder private var sendBar: some View {
        if let title {
            VStack(alignment: .leading, spacing: 8) {
                recipientNotices
                besideButtons(choices) { Text("To: \(title)").font(.headline).fixedSize(horizontal: false, vertical: true) }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            // As in the system's own bars, so that the list keeps its room.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }

    /// Why it can't be sent to whom it is for, or not yet.
    @ViewBuilder private var recipientNotices: some View {
        if let group {
            if let change {
                Button {
                    // The comparison can't open over the list.
                    choosingRecipient = false
                    inspecting = session.photoReview
                } label: {
                    Label("\(change). Tap to review before sending.", systemImage: "exclamationmark.circle")
                }
                .noticeStyle().coversPicture()
            } else if !group.canSend {
                Text("Sending paused. Check group details.").notice()
            }
        }
        if story, let obstacle = session.storyObstacle { Text(obstacle).notice() }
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
        if timerChanged, let chatTimer {
            Button("Chat timer changed to \(chatTimer.duration.label)") { session.shotOptions.approvedTimer = chatTimer }
                .noticeStyle().coversPicture()
        }
    }

    /// Large text gets the whole width, and the buttons go below it.
    @ViewBuilder private func besideButtons(_ choices: SendChoices, @ViewBuilder _ content: () -> some View) -> some View {
        if typeSize.isAccessibilitySize {
            content()
            sendButtons(choices).frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            HStack(spacing: 12) {
                content()
                Spacer(minLength: 0)
                sendButtons(choices)
            }
        }
    }

    private func sendButtons(_ choices: SendChoices) -> some View {
        HStack(spacing: 12) {
            if choices.showsChat { sendButton(.saved).disabled(!choices.canSendChat) }
            if choices.opensSendTo {
                Button { choosingRecipient = true } label: { SendFace(retention: .replay) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Send To").accessibilityValue(title ?? "")
                    .coversPicture()
            } else {
                sendButton(.replay).disabled(!choices.canSendLimited)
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

    private func sendButton(_ retention: Retention) -> some View {
        let name = title ?? ""
        let label = story ? "Send to \(name)" : retention == .saved ? "Send into chat with \(name)" : "Send limited view to \(name)"
        let details = [story ? session.shelf.audienceLabel : group?.count,
                       retention == .saved ? chatTimer?.duration.label : nil,
                       story ? nil : video.map { $0.playback == .loop ? "Loop" : "Play once" },
                       video.map { $0.muted ? "Muted" : "Sound on" }]
            .compactMap { $0 }.joined(separator: ", ")
        return Button { send(retention) } label: { SendFace(retention: retention, sending: sending == retention) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityValue(details)
            .coversPicture()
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
                Text(options.seconds.map(String.init) ?? "∞")
                    .font(.system(size: options.seconds == nil ? 19 : 13, weight: .bold, design: .rounded))
            }
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Timer").accessibilityValue(options.seconds.map { "\($0) s" } ?? "∞")
        .popover(isPresented: $choosingTime) {
            List {
                ForEach(1...10, id: \.self) { value in
                    Button("\(value) s") { session.shotOptions.seconds = value; choosingTime = false }
                }
                Button("∞") { session.shotOptions.seconds = nil; choosingTime = false }
            }
            .listStyle(.plain)
            .frame(width: 152, height: min(530, choiceHeight * 11))
            .presentationCompactAdaptation(.popover)
        }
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

    @ViewBuilder private func videoOptions(_ video: VideoReview, story: Bool) -> some View {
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

    private func send(_ retention: Retention) {
        guard sending == nil, retention == .saved ? choices.canSendChat : choices.canSendLimited else { return }
        sending = retention
        if story {
            Task {
                defer { sending = nil }
                await session.postStory()
            }
            return
        }
        // What is sent into the chat has the chat's timer instead of a viewing time.
        let viewingSeconds = retention == .saved ? nil : options.seconds
        let expectedTimer = retention == .saved ? chatTimer : nil
        Task { [friend, group, video, thread] in
            defer { sending = nil }
            if let video, let thread, session.videoReview === video {
                await session.sendVideo(playback: video.playback, retention: retention, to: thread,
                                        audience: group?.roster, policy: expectedTimer)
                if video.capabilityError != nil { checked = nil }
            } else if case .photo(let draft) = draft, let group {
                await session.sendGroup(.photo(draft.photo, seconds: viewingSeconds, retention: retention),
                                        expected: group.roster)
            } else if video == nil, let friend {
                await session.sendPhoto(to: friend.id, seconds: viewingSeconds, retention: retention, expectedPolicy: expectedTimer)
            }
        }
    }
}

/// What a send button looks like. The large one sends a limited view, and the smaller one into the chat.
private struct SendFace: View {
    @Environment(\.isEnabled) private var enabled
    let retention: Retention
    var sending = false

    private var intoChat: Bool { retention == .saved }

    var body: some View {
        ZStack {
            Circle().fill(intoChat ? Color.lagoon : enabled || sending ? Color.glow : Color.white.opacity(0.55))
            if sending {
                ProgressView().tint(intoChat ? Color.glow : .ink)
            } else if intoChat {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(enabled ? Color.glow : .white.opacity(0.45))
            } else {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 24, weight: .bold))
                    .rotationEffect(.degrees(45)).offset(x: 1)
                    .foregroundStyle(Color.ink)
            }
        }
        .frame(width: intoChat ? 44 : 56, height: intoChat ? 44 : 56)
        .overlay { if intoChat { Circle().strokeBorder(.white.opacity(0.16)) } }
        .contentShape(Circle())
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
