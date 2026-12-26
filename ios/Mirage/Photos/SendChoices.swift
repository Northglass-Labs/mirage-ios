/// Which send buttons a review shows, and which can be tapped.
struct SendChoices: Equatable {
    enum Target: Equatable { case none, friend, group, story }

    var target: Target
    var isVideo: Bool
    /// A changed group, video support that is still being checked, or a story that can't be posted.
    var holdsBoth: Bool
    /// The timer of a friend's chat changed while the shot was in review, and nobody has confirmed the new one. In a group
    /// that is a changed group.
    var timerChanged: Bool

    /// The large button asks who gets it instead of sending.
    var opensSendTo: Bool { target == .none }
    /// A story isn't in a chat.
    var showsChat: Bool { target == .friend || target == .group }
    var canSendLimited: Bool { !holdsBoth }
    /// Only what goes into the chat follows its timer.
    var canSendChat: Bool { showsChat && !holdsBoth && !timerChanged }
    /// A video has its own length, and a story its own time.
    var showsViewingTime: Bool { !isVideo && target != .story }
}
