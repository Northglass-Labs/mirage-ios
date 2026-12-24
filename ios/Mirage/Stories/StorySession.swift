import Foundation
import SwiftUI

/// Where a story opens from, and closes to.
struct StoryOrigin: Equatable {
    enum Page { case chats, stories }
    let page: Page
    let author: UUID
}

extension Session {
    func openStory(of author: UUID, from page: StoryOrigin.Page) {
        guard active, path.isEmpty, review == nil, !stories.isOpen, !showsSnaps, !viewer.isOpening, !saves.covers,
              let reel = shelf.reel(of: author) else { return }
        storyOrigin = StoryOrigin(page: page, author: author)
        stories.open(reel)
    }

    /// The camera, with My Story as the recipient.
    func addToStory() {
        guard active, path.isEmpty, review == nil else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .snappy) { page = .camera }
        postsStory = true
    }

    /// Why what is in review can't go to My Story.
    var storyObstacle: String? {
        if shelf.audience == 0 { return "No friends can see it yet" }
        if shelf.audience > Story.friendLimit { return "Choose up to \(Story.friendLimit) friends" }
        if let video = videoReview, video.draft.bytes > VideoLimit.ultraBytes {
            return "Only videos up to \(VideoLimit.ultraBytes / 1_000_000) MB"
        }
        return nil
    }

    /// Queues what is in review for My Story. Needs no connection.
    func postStory() async {
        guard active, path.isEmpty, canReviewPhoto, !saves.covers, !saves.busy, storyObstacle == nil else { return }
        submissions += 1
        defer { submissions -= 1 }
        switch review {
        case .photo(let draft): await post(draft.photo)
        case .video(let video): await post(video)
        case nil: break
        }
    }

    private func post(_ photo: SealedPhoto) async {
        do {
            let marked = try await withMarks(photo), files = try pairing.vault.videoFiles
            let (sealed, content) = try await Task.detached {
                let preview = try PhotoCodec.preview(of: PhotoCodec.render(marked))
                return (try VideoParts.seal(PhotoCodec.copy(marked), in: files.staging, id: UUID()),
                        StoryContent(media: .photo, preview: preview))
            }.value
            _ = try await exchange.postStory(sealed, content: content, now: wall())
            // Even if the app is inactive now, so that a review it keeps can't be posted twice.
            if draft?.photo.digest == photo.digest { leaveReviewForStories() }
            await refresh()
            sync()
        } catch {
            await refresh()
            report(Self.storyFailure, photo: photo, after: error)
        }
    }

    private func post(_ video: VideoReview) async {
        guard let reviewed = videoMetadata, video.submission == nil else { return }
        let marks = reviewMarks
        func approved() -> Bool { active && videoReview === video && !Task.isCancelled }
        let task = Task {
            defer {
                video.submission = nil
                // The app became inactive first. If it is already back, the preview waited for this.
                if Task.isCancelled, videoReview === video, canReviewPhoto { video.start() }
            }
            guard approved() else { return }
            do {
                try video.draft.requireSpaceToSeal(muted: video.muted)
                video.stop()
                let files = try pairing.vault.videoFiles, preview = try await video.draft.preview(marks: marks)
                let (sealed, metadata) = try await Self.seal(video.draft, muted: video.muted, in: files)
                guard approved() else {
                    try? FileManager.default.removeItem(at: files.staging.appending(path: sealed.assetID.uuidString))
                    return
                }
                let media = StoryMedia.video(quality: metadata.quality, durationMS: metadata.durationMS, hasAudio: metadata.hasAudio)
                _ = try await exchange.postStory(sealed, content: StoryContent(
                    media: media, preview: preview, caption: reviewed.caption, drawing: reviewed.drawing), now: wall())
                if videoReview === video {
                    video.submission = nil
                    leaveReviewForStories()
                }
                await refresh()
                sync()
            } catch {
                guard approved() else { return }
                video.submission = nil
                video.start()
                switch error {
                case VideoCaptureError.insufficientSpaceToMute: alert = VideoCaptureError.insufficientSpaceToMute.localizedDescription
                case VideoCaptureError.insufficientSpace, CocoaError.fileWriteOutOfSpace:
                    alert = VideoCaptureError.insufficientSpace.localizedDescription
                default: alert = Self.storyFailure
                }
                await refresh()
            }
        }
        video.submission = task
        await task.value
    }

    private static let storyFailure = "Couldn’t add this to My Story. Check storage and try again."

    private func leaveReviewForStories() {
        discardReview()
        page = .stories
    }

    func heartStory(_ hearted: Bool, _ story: ItemReference) async {
        let now = friendTime
        try? await pairing.vault.transaction { _ = $0.setStoryHeart(hearted, on: story, now: now) }
        await refresh()
        syncSoon()
    }

    /// An ordinary message in the chat with its author. Returns whether the vault has it.
    func answerStory(_ story: ItemReference, _ text: String) async -> Bool {
        // The timer can have changed a moment ago. Nobody chose one here, so the new one is right.
        for _ in 0..<2 {
            guard active, ChatPacket.isValidText(text), let friend = friend(story.author), friend.canSend else { return false }
            do {
                _ = try await exchange.sendText(text, to: friend.id, reply: story, story: true, expectedPolicy: friend.policy)
                await refresh()
                sync()
                return true
            } catch is Exchange.Failure { await refresh() } catch { return false }
        }
        return false
    }

    func deleteStory(_ story: ItemReference) async {
        let now = friendTime
        stories.close()
        do { try await pairing.vault.transaction { $0.deleteStory(story, now: now) } }
        catch { alert = "Couldn’t delete this story. Check storage and try again." }
        await refresh()
        sync()
    }

    func changeStorySettings(_ change: @Sendable (inout StorySettings) -> Void) async {
        do { try await pairing.vault.transaction { $0.changeStorySettings(change) } }
        catch { alert = "Couldn’t save this setting. Check storage and try again." }
        await refresh()
    }

    /// The story that a message answers, while it lasts.
    func story(_ reference: ItemReference) -> StoryShelf.Item? {
        shelf.reel(of: reference.author)?.items.first { $0.id == reference }
    }

    func storyName(of author: UUID) -> String {
        author == inbox.card?.id ? "Your story" : "\(friend(author)?.name ?? "Friend")’s story"
    }
}
