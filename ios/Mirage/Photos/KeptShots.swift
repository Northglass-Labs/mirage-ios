import PencilKit

/// A kept shot that is out of the store again, until its review opens.
struct ReturnedShot: Sendable {
    enum Media: Sendable {
        case photo(Draft)
        case video(VideoDraft, KeptShot.Clip)
    }
    /// Whom it is for. Its review opens even if this phone can't write to them now, since it can still be saved.
    enum Binding: Sendable {
        /// Nobody yet, or My Story.
        case nobody
        /// Without access, this phone can't send to that friend now.
        case direct(ViewingAccess?)
        /// As it was reviewed, and as it is now. Where they differ, the review asks.
        case group(reviewed: GroupDestination, current: GroupDestination)
    }
    let shot: KeptShot
    let media: Media
}

extension LocalState {
    /// One at most. The files of the one before go with this commit.
    mutating func keep(_ shot: KeptShot) {
        dropKeptShot()
        keptShot = shot
        // The vault adds a video by itself.
        if case .photo = shot.media { attachmentIDs.insert(shot.assetID) }
    }

    mutating func dropKeptShot() {
        guard let shot = keptShot else { return }
        switch shot.media {
        case .photo: attachmentIDs.remove(shot.assetID)
        case .video: videoAssets[shot.assetID] = nil
        }
        keptShot = nil
    }

    /// Takes it out of the store, so that it comes back only once. Nil if there is none, or if it is too old or can't be
    /// opened: then nobody sees it again.
    mutating func takeKeptShot(from vault: isolated Vault, at now: Date) -> ReturnedShot? {
        guard let shot = keptShot else { return nil }
        // Below zero if the clock was set back. Then nobody knows how old it is.
        let age = now.timeIntervalSince1970 - Double(shot.storedAt) / 1000
        guard (0..<Session.keptShotLife).contains(age) else {
            dropKeptShot()
            return nil
        }
        do {
            let media = try media(of: shot, in: vault)
            dropKeptShot()
            return ReturnedShot(shot: shot, media: media)
        } catch {
            // There can be space for a clip at the next return. Anything else stays wrong, and while a photo's file is
            // missing, the store refuses every commit.
            if !CameraRoll.isOutOfSpace(error) { dropKeptShot() }
            return nil
        }
    }

    private func media(of shot: KeptShot, in vault: isolated Vault) throws -> ReturnedShot.Media {
        switch shot.media {
        case .photo(let digest):
            let photo = SealedPhoto(ciphertext: try vault.read(shot.assetID), digest: digest, key: shot.key)
            return .photo(Draft(photo: photo, image: try PhotoCodec.render(photo)))
        case .video(let clip):
            guard let manifest = videoAssets[shot.assetID] else { throw VideoParts.Failure.invalidPart }
            let video = SealedVideo(manifest: manifest, key: shot.key, assetID: shot.assetID)
            return .video(try VideoDraft(video, clip, in: vault.videoFiles), clip)
        }
    }

    /// Nil if the friend or the group is gone, or if the review would have ended by now without the trip as well. A group can
    /// have other members by now, as long as this phone has been one of them all the time.
    func binding(of shot: KeptShot, in vault: isolated Vault, now: Date) -> ReturnedShot.Binding? {
        switch shot.replyTo ?? shot.options.recipient {
        case nil: return .nobody
        case .direct(let peer):
            guard contacts[peer]?.isFriend == true else { return nil }
            if canTransferVideo(to: peer) { return .direct(vault.viewingAccess(for: peer)) }
            // A clip over a chat ends with the access to that friend. Every other review stays.
            if shot.replyTo != nil, case .video = shot.media { return nil }
            return .direct(nil)
        case .group(let id):
            guard let roster = shot.audience, let me = account?.card.id,
                  let current = GroupDestination(id, state: self, vault: vault, now: now), current.details.active,
                  current.roster.member(me) == roster.member(me) else { return nil }
            var before = self
            before.groups[id]?.roster = roster
            before.groups[id]?.pendingPolicy = roster.unavailablePolicy
            return GroupDestination(id, state: before, vault: vault, now: now).map { .group(reviewed: $0, current: current) }
        }
    }
}

extension KeptShot {
    var drawingDraft: DrawingDraft {
        DrawingDraft(drawing.map(SnapDrawing.init(kept:)), ink: ink.flatMap { try? PKDrawing(data: $0) } ?? PKDrawing())
    }
}

extension Session {
    /// Stores what is in review, all of it in one commit. Only "Open Settings" does this. Every other way out of Mirage
    /// discards it. False if nothing is kept: it couldn't be stored, or the app has lost the focus or the review meanwhile.
    func keepShot() async -> Bool {
        guard canReviewPhoto, let shown = review else { return false }
        // The app isn't suspended before this is over, as for a send.
        submissions += 1
        defer { submissions -= 1 }
        let vault = pairing.vault
        do {
            switch shown {
            case .photo(let draft):
                let shot = shot(UUID(), key: draft.photo.key, .photo(digest: draft.photo.digest))
                try await vault.transaction(staging: draft.photo.ciphertext, id: shot.assetID) { $0.keep(shot) }
            case .video(let video):
                let files = try vault.videoFiles, draft = video.draft
                try draft.requireSpaceToSeal(muted: false)
                // With its sound. One that is muted can have it back.
                let sealed = try await Self.seal(draft, muted: false, in: files).0
                guard isInReview(shown) else {
                    try? FileManager.default.removeItem(at: files.staging.appending(path: sealed.assetID.uuidString))
                    return false
                }
                let shot = shot(sealed.assetID, key: sealed.key, .video(.init(
                    quality: draft.quality, durationMS: draft.durationMS, hasAudio: draft.hasAudio, picture: draft.picture,
                    playback: video.playback, muted: video.muted, soundLost: video.soundLost)))
                try await vault.transaction(publishingVideo: sealed) { $0.keep(shot) }
            }
        } catch { return false }
        guard isInReview(shown) else {
            await dropKeptShot()
            return false
        }
        return true
    }

    func dropKeptShot() async { try? await pairing.vault.transaction { $0.dropKeptShot() } }

    private func shot(_ id: UUID, key: Data, _ media: KeptShot.Media) -> KeptShot {
        let replyTo: ConversationID? = if case .capture(let thread) = path.last { thread } else { nil }
        return KeptShot(assetID: id, key: key, media: media, storedAt: friendTime, caption: captionDraft.caption,
                        drawing: drawingDraft.drawing?.data,
                        ink: drawingDraft.drawing == nil ? nil : drawingDraft.ink.dataRepresentation(),
                        options: shotOptions, replyTo: replyTo, postsStory: postsStory, audience: photoReview?.roster)
    }

    private func isInReview(_ shown: CaptureDraft) -> Bool {
        guard active else { return false }
        return switch shown {
        case .photo(let draft): self.draft?.photo == draft.photo
        case .video(let video): videoReview === video
        }
    }
}
