import SwiftUI

struct ReviewView: View {
    @Environment(Session.self) private var session
    let draft: Session.CaptureDraft
    let replyTo: ConversationID?
    @State private var policy = Retention.once
    @State private var seconds: Int? = 10
    @State private var selection: ConversationID?
    @State private var inspecting = false
    @State private var sending = false
    @State private var hint: Retention?
    @State private var choosingRecipient = false
    @State private var choosingTime = false
    @State private var approvedTimer: ChatPolicy?
    @State private var checked: Target?
    @State private var retry = 0
    @State private var playbackHint: String?
    @ScaledMetric private var choiceHeight: CGFloat = 48

    private struct Target: Equatable {
        let thread: ConversationID
        let audience: GroupAudience?
        let card: Card?
        let retry: Int
    }

    private var video: VideoReview? {
        if case .video(let video) = draft { return video }
        return nil
    }
    private var discard: String { video == nil ? "Discard photo" : "Discard video" }
    private var target: Target? {
        guard video != nil, let thread, eligible else { return nil }
        return Target(thread: thread, audience: group?.roster, card: friend?.card, retry: retry)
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
    private var friend: Friend? {
        guard case .direct(let id) = thread else { return nil }
        return friends.first { $0.id == id }
    }
    private var group: GroupDestination? {
        guard case .group(let id) = thread else { return nil }
        return session.destination(for: id)
    }
    private var title: String? { group?.title ?? friend?.groupName }
    private var savedTimer: ChatPolicy? {
        guard policy == .saved else { return nil }
        if let group { return group.roster.unavailablePolicy == nil ? group.roster.policy : nil }
        return friend?.policy
    }
    private var change: String? {
        guard let group, let prior = session.photoReview else { return nil }
        return group.change(since: prior)
    }
    private var ready: Bool {
        eligible && (video == nil || (target != nil && target == checked && video?.capabilityError == nil && !timerChanged))
    }
    private var eligible: Bool {
        if let group { return group.canSend && session.photoReview != nil && change == nil }
        return friend != nil && video?.hasAccess != false
    }
    private var pickerLabel: String { title ?? (groups.isEmpty ? "Choose friend" : "Choose recipient") }
    private var empty: Bool { replyTo == nil && friends.isEmpty && groups.isEmpty }

    var body: some View {
        if session.canReviewPhoto {
            review
        } else {
            ContentUnavailableView {
                Label(video == nil ? "Photo review paused" : "Video review paused", systemImage: "lock")
            } description: {
                Text("Mirage needs to check your group before showing this snap.")
            } actions: {
                Button("Try again") { Task { await session.refresh() } }
                Button(discard, role: .destructive) { session.discardReview() }
            }
            .background(Color.ink.ignoresSafeArea())
            .onAppear { inspecting = false }
        }
    }

    private var review: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Button { session.discardReview() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 25, weight: .medium))
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Color.glow)
                .accessibilityLabel(discard)
                .accessibilityHint("Return to the camera")
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(Retention.allCases, id: \.self) { item in
                        option(item)
                    }
                    if let video { videoOptions(video) } else { timerMenu }
                }
            }
            .padding(.horizontal, 6)
            .buttonStyle(.plain)
            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
            Spacer(minLength: 8)
            ViewThatFits(in: .vertical) {
                footer.fixedSize(horizontal: false, vertical: true)
                ScrollView { footer }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .foregroundStyle(.white)
        .background {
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
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.3), location: 0),
                        .init(color: .clear, location: 0.22),
                        .init(color: .clear, location: 0.69),
                        .init(color: .black.opacity(0.48), location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                }
            }
            .ignoresSafeArea()
        }
        .disabled(sending)
        .sheet(isPresented: $inspecting) {
            if let prior = session.photoReview {
                GroupRecipients(reviewed: prior) { session.photoReview = $0 }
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

    @ViewBuilder private var footer: some View {
        if empty || (replyTo != nil && title == nil) {
            VStack(spacing: 6) {
                Text("Choose a connected friend or an active group in Chats to send a snap.")
                Button("Discard and open Chats") {
                    session.discardReview()
                    session.path = []
                    session.page = .chats
                }.frame(minHeight: 44)
            }
            .multilineTextAlignment(.center)
            .padding().background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let group {
                    if let change {
                        Label("\(change). Check recipients before sending.", systemImage: "exclamationmark.circle")
                            .notice()
                    } else if !group.canSend {
                        Text("Sending paused. Check group details.").notice()
                    }
                    RecipientCount(target: group) { inspecting = true }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .background(.black.opacity(0.58), in: Capsule())
                }
                if let video, video.failed {
                    Text("Can’t preview this video. Check your audio output or record again.").notice()
                }
                if let video, !video.hasAccess, friend != nil {
                    Text("Verification changed. Choose the recipient again.").notice()
                }
                if target != nil, checked != target || video?.capabilityError != nil {
                    if let capabilityError = video?.capabilityError {
                        VStack(alignment: .leading) {
                            Text(capabilityError)
                            Button("Try again") { retry += 1 }.frame(minHeight: 44)
                        }.notice()
                    } else {
                        ProgressView("Checking video support…").tint(.white)
                    }
                }
                if timerChanged {
                    Button("Chat timer changed. Confirm new timer") { approvedTimer = savedTimer }.notice()
                }
                if let savedTimer {
                    Label("Chat timer · \(savedTimer.duration.label)", systemImage: "timer")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 18))
                }
                HStack(spacing: 12) {
                    destination
                    Spacer(minLength: 0)
                    sendButton
                }
            }
        }
    }

    private var sendButton: some View {
        let label = title.map { "Send to \($0)" } ?? "Send"
        let details = [group?.count ?? title, policy.label, savedTimer?.duration.label,
                       video.map { $0.playback == .loop ? "Loop" : "Play once" },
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
            Button { choosingRecipient = true } label: { recipientLabel }
                .buttonStyle(.plain)
                .accessibilityLabel(pickerLabel)
                .popover(isPresented: $choosingRecipient) {
                    List {
                        if !groups.isEmpty {
                            Section("Groups") {
                                ForEach(groups) { target in
                                    Button {
                                        choosingRecipient = false
                                        selection = .group(target.id)
                                        session.photoReview = target
                                    } label: {
                                        Label {
                                            VStack(alignment: .leading) {
                                                Text(target.title)
                                                Text(target.count).font(.caption).foregroundStyle(.secondary)
                                            }
                                        } icon: { Image(systemName: "person.2.fill") }
                                    }
                                    .accessibilityLabel(target.title).accessibilityValue(target.count)
                                }
                            }
                        }
                        if !friends.isEmpty {
                            Section("Friends") {
                                ForEach(friends) { friend in
                                    Button(friend.groupName) {
                                        choosingRecipient = false
                                        selection = .direct(friend.id)
                                        approvedTimer = friend.policy
                                        session.photoReview = nil
                                        retry += 1
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .frame(width: 280, height: min(420, choiceHeight * CGFloat(friends.count + groups.count * 2 + 2)))
                    .presentationCompactAdaptation(.popover)
                }
        } else {
            recipientLabel
        }
    }

    private var recipientLabel: some View {
        HStack(spacing: 9) {
            Group {
                if group != nil {
                    Image(systemName: "person.2.fill")
                } else if let title {
                    Text(String(title.prefix(1)).uppercased())
                } else {
                    Image(systemName: "person.badge.plus")
                }
            }
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(Color.ink)
            .frame(width: 28, height: 28)
            .background(Color.glow, in: Circle())
            .accessibilityHidden(true)
            Text(pickerLabel)
                .font(.headline).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if replyTo == nil {
                Image(systemName: "chevron.down").font(.subheadline.bold())
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 10).padding(.trailing, 16).padding(.vertical, 8)
        .frame(minHeight: 46)
        .background(.black.opacity(0.56), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.16)))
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
                Button("∞") { seconds = nil; choosingTime = false }
                ForEach(1...10, id: \.self) { value in
                    Button("\(value) s") { seconds = value; choosingTime = false }
                }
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
            if hint == item {
                Text(item.label).font(.subheadline.bold())
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black.opacity(0.64), in: Capsule())
                    .fixedSize().offset(x: -50)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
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
            let supported = try await session.exchange.supportsVideo(to: request.thread, audience: request.audience)
            guard !Task.isCancelled, request == target else { return }
            if supported { checked = request }
            else { video.capabilityError = VideoReview.updatePrompt }
        } catch {
            guard !Task.isCancelled, request == target else { return }
            video.capabilityError = "Couldn’t check video support. Check verification and your connection."
            await session.refresh()
        }
    }

    @ViewBuilder private func videoOptions(_ video: VideoReview) -> some View {
        let looping = video.playback == .loop
        Button {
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
            if let playbackHint {
                Text(playbackHint).font(.subheadline.bold())
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black.opacity(0.64), in: Capsule())
                    .fixedSize().offset(x: -50).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        Button { video.toggleMute() } label: {
            Image(systemName: video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 23, weight: .medium))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }
        .disabled(!video.draft.hasAudio)
        .accessibilityLabel(!video.draft.hasAudio ? "No audio" : video.muted ? "Unmute video" : "Mute video")
        if !video.playing {
            Button { video.replay() } label: {
                Image(systemName: "arrow.counterclockwise.circle.fill").font(.system(size: 27))
                    .frame(width: 48, height: 48).contentShape(Rectangle())
            }
            .accessibilityLabel("Replay preview")
        }
    }

    private func send() {
        guard ready, !sending else { return }
        sending = true
        Task { [friend, group, policy, seconds, savedTimer, video, thread] in
            defer { sending = false }
            if let video, let thread, session.videoReview === video {
                await session.sendVideo(playback: video.playback, retention: policy, to: thread,
                                        audience: group?.roster, policy: savedTimer)
                if video.capabilityError != nil { checked = nil }
            } else if case .photo(let draft) = draft, let group {
                await session.sendGroup(.photo(draft.photo, seconds: seconds, retention: policy),
                                        expected: group.roster)
            } else if video == nil, let friend {
                await session.sendPhoto(to: friend.id, seconds: seconds, retention: policy, expectedPolicy: savedTimer)
            }
        }
    }
}

private extension View {
    func notice() -> some View {
        font(.subheadline.bold())
            .foregroundStyle(.orange)
            .padding(12)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
    }
}
