<img src="ios/Mirage/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="88" alt="Mirage app icon">

# Mirage for iPhone

Mirage is a SwiftUI messenger for a small circle of friends. Tap the shutter for a photo, hold it to record video, swipe right to catch up on chats or left for stories. Text and media messages use end-to-end encryption through [libsignal](https://github.com/signalapp/libsignal/tree/v0.110.0).

This repository contains the iOS client, tests and relay protocol. You can explore the app offline using the simulator. Live messaging requires a compatible relay, which is operated separately.

**New in Build 15**

- **Messages arrive while Mirage is closed.** With notifications on, texts and photos from friends, and texts in groups, are there when you open it. The sender sees **Delivered** before that.
- **The app icon** shows how much is new, the same number as on **Chats**.
- **Reactions notify** the person whose message or snap it is.
- **Two buttons send a photo or video.** The large one sends a limited view, which can be opened once and replayed once. The speech bubble sends it into the chat. In **Send To**, a tap marks who gets it, and the buttons below send.
- **Drag down** to close an open photo, video or story.
- **The logo** shows instead of a blank screen in the app switcher, under Control Center and at launch.
- **Chats.** What you typed is still in its chat when you come back. A group’s row has a camera. The timer is on your friend’s page and in **Group Details**, no longer at the top of a chat.
- **Stories.** Who gets your story is under **Visibility**.
- **No passcode needed.** Mirage works on an iPhone without one.

After opening Build 15, don’t go back to Build 14 on that phone. The first launch moves everything Mirage keeps into an encrypted database that Build 14 doesn’t read. Build 15 needs a relay that knows its [additions](contract/v1.json). With an older one a reaction doesn’t reach the person whose message it is on, and a photo waits until Mirage is opened.

**New in Build 14**

- **Photos and videos in a chat** open from their thumbnail and go back into it.
- **One Settings.** The gear on **Chats** and on **Stories** opens the same screen. What was in **Story Settings** is under **Stories** there.
- **Camera.** Double tap the picture to switch between the front and back camera.
- **Chats** is right as soon as you’re back in it, and says “Opened” for a text they’ve read. A snap to a group says “Opened”, with a count until everyone has.
- **Notifications.** A chat opened from one shows what arrived sooner.
- **After a month apart.** A friend who didn’t answer for 30 days can be written to again.
- **Fixes.** Deleting Mirage and installing it again starts fresh. A slow connection no longer ends an upload. A busy phone no longer ends a recording.

A phone with Build 14 keeps a last-resort key bundle on a relay that knows [them](contract/v1.json), so that someone can still write to it first when its other bundles are used up. Without one, everything else works.

**New in Build 13**

- **Stories.** Share a photo or video with your friends for 24 hours. **Who Can See My Story** leaves people out.
- **Watch and answer.** Tap a tile in **Stories**, or a ringed picture in **Chats**. Give a heart or write back.
- **My Story** counts views and hearts. Tap the numbers to see who. **Story Settings** can hide that you view stories.
- **One button above Chats.** The **+** adds a friend or makes a group.

Stories need Build 13 on both phones, and a relay that knows [them](contract/story.json). Without one, everything else works.

**New in Build 12**

- **Camera.** The picture is back after visiting **Chats** or **Stories**. In Build 11 it stayed blank.

**New in Build 11**

- **Light and dark.** Mirage follows the iPhone’s appearance. Choose one for Mirage alone in **Settings → Appearance**. The camera and opened snaps are always dark.
- **System look.** Title bars, lists, sheets, menus, buttons and alerts are the system’s own.
- **Paste.** A copied friend link or card opens in one tap.
- **Chat timer.** Change it from a friend’s **Details** or **Group Details** too.

**New in Build 10**

- **Groups work right away.** Everyone can write as soon as their phone has the group. Each phone trusts the member list from the person who made it, until two people compare safety numbers.
- **Usernames.** Choose one of up to 45 characters. Friends and people in your groups see it, and the relay never learns it. Give anyone a nickname that only you see.
- **Profiles.** Tap a name to see the person’s username, the groups you share, the chat timer and **Verify Safety Number**.
- **Add friends from a group.** Tap a member, then **Add Friend**.
- **Write at once.** After you approve a request, you can send right away, and they are notified.
- **Drawing.** Draw on a photo or video before sending it.
- **Double-tap to react.** Choose the emoji in **Settings**.
- **Paste a photo.** Hold the message field and paste a copied photo.
- **Pinch to zoom** before a photo. Tap the number to go back.

Ask everyone in a group to update together. Build 9 can’t send in a group until everyone there has compared codes, and it shows a video without its drawing.

**New in Build 9**

- **Receipts for texts.** The time, timer and checks are inside each message. Only the sender sees who read it.
- **Details.** Drag your own message left to see when it was read, by whom, and who reacted.
- **Replies.** Drag any message right to answer it.
- **Snaps in groups.** Hold one to see who opened it.
- **Groups.** Give a group an emoji as its icon. Its timer is at the top now, as in a direct chat.
- **Safety numbers.** The check ends with a clear **Verified** on both phones.
- **Tab bar.** It is the system’s own.

Receipts for texts, replies and group icons need Build 9 on both phones.

**New in Build 8**

- **Notifications.** Get one for messages, photos, videos and friend requests. It names the friend or group, never the content.
- **Faster updates.** While Mirage is open, messages and group changes appear almost at once.
- **Lenses.** Tap a zoom level such as 0.5×, 1× or 4×. The choices depend on the iPhone.
- **Remove a friend.** Open **Details** in a chat. Groups you share go on.
- **Saved videos.** A video you sent as **Save in chat** shows its first frame in the chat.

Build 8 needs a relay that knows its [notification and connection routes](contract/v1.json). An older relay may refuse its messages.

**New in Build 7**

- **Longer videos.** There is no quality setting or fixed length. A clip can be up to 500 MB, about 8 minutes. Clips of up to 60 seconds and 100 MB stay in 4K when the camera supports it. Others become 1080p.
- **Hands-free recording.** While holding the shutter, slide left onto the padlock and let go. Tap to stop.
- **Text.** Tap a photo or video in review to write on it.
- **Library photos.** Send up to 10 photos from a conversation. Location and other metadata are removed.
- **Reactions.** Long-press a text, photo or video to react with any supported emoji.
- **Save to your camera roll.** Save your own shots in review, or anything sent as **Save in chat**. Saving a friend’s item tells them.
- **Tap through snaps.** When you open snaps from **Chats**, a tap shows the next one.

Reactions, saving a friend’s item, 1080p clips and videos with text need Build 7 on every recipient’s phone. After opening Build 7, don’t go back to an earlier build on that phone. Build 6 may be unable to read the stored data.

**Receipts**

The marks inside a text, saved photo or saved video show when it was sent, how much of its timer is left and how far it got:

| Mark | Meaning |
| --- | --- |
| Dashed circle | Waiting to send |
| One check | Sent |
| Two outlined checks | Delivered: Mirage on their phone has it |
| Two filled checks | Read or opened, in a group by at least one person |

With notifications on, **Delivered** usually comes before they open Mirage. A photo in a group, a video and anything sent to a phone without notifications wait until they open it. Receipts are encrypted, always on and never notify. Only the sender learns who read a text or an item sent into the chat. For a limited view in a group, everyone can see who opened it: hold the snap. Text receipts and delivery marks need Build 9 on both phones. Open receipts for photos and videos need Build 6.

**Details and replies**

- **Details.** Drag your own message, photo or video to the left. You see when it was sent, when it disappears, who has read it and when, who only has it, and who reacted.
- **Reply.** Drag any message, photo, video or opened snap to the right. Your text then shows what it answers. Tap the quote to go there. A quote holds no copy, so it disappears with the original. Friends on earlier builds see the text without the quote.

With VoiceOver, use the actions **Reply** and **Message details**.

**Chats.** A filled arrow means sent, and a hollow arrow means read or opened. Groups show the number of recipients who opened it. The time beside the status is the age of the message. Older receipts update the original item without moving it above newer messages.

## Try the app offline

1. Clone this repository and open [`ios/Mirage.xcodeproj`](ios/Mirage.xcodeproj) in Xcode. Allow Swift Package Manager to fetch the pinned dependencies.
2. Select the **Mirage** scheme and an iPhone simulator running iOS 18 or later.
3. Under **Product → Scheme → Edit Scheme → Run → Arguments**, add `-mirage-ui mixed` to **Arguments Passed On Launch**.
4. Run the Debug build. Tap **Chats** and open a conversation to see synthetic messages and photos. Switch the argument to `-mirage-ui groupMedia` to explore a group, or `-mirage-ui welcome` for onboarding.

Try `-mirage-ui capture` to record and review a synthetic clip or `-mirage-ui friendRequests` to review requests in **Chats**. The [simulator scenarios](ios/Mirage/SyntheticScenario.swift) use a test transport. Disable the launch argument before connecting to a relay. Use a physical iPhone for camera testing.

Hold the shutter and slide up to zoom in, slide down to zoom out, and release to review. On supported cameras, the lightning bolt toggles photo flash and video light. Videos default to **Loop**. Tap the repeat icon to switch to **Play once**. A photo sent into the chat shows inline and follows the conversation’s deletion timer.

## Connect a test device

Select your own team for Mirage and MirageNotify in **Signing & Capabilities**, and set the project’s `MIRAGE_APP_ID` build setting to a unique bundle identifier. The notification extension derives its own from it. In the Mirage target’s **Build Settings**, add the user-defined setting `MIRAGE_RELAY_URL` with the HTTPS base URL of your test relay. Every relay URL must omit credentials, queries and fragments. For friend links, also omit the port and path. Use a bare HTTPS origin such as `https://relay.example`. The value is embedded in the app. Keep signing settings local.

Install the app from Xcode, choose a username and tap **Get Started**. Mirage runs without a passcode, but only a passcode keeps what it stores closed until the phone’s first unlock after a restart. Mirage creates a new device account without a code. If setup is interrupted, tap **Retry Setup** on the same phone. Updating an existing account preserves its identity. To connect in person, tap **+** in **Chats**, **Add Friend**, then **Add in Person**, exchange cards and compare safety numbers. A group supports up to 16 people, including the creator. Comparing is optional there and counts everywhere.

To connect remotely, tap **+**, **Add Friend**, add a note for yourself if you like, then tap **Share Link** and send the single-use link privately. Anyone who has the link can read your username. The other person copies it and taps **Paste** to review the link and send a request. You can approve or decline it in **Chats**. Both the request and your approval must happen within 24 hours of link creation. Anyone with the link can request a connection, and names are self-reported. After connecting you can compare safety numbers separately to verify identity.

**Paste** works without Universal Links. To open links directly in the app, enable Associated Domains for your app ID, copy the [entitlements template](ios/Configuration/Mirage.entitlements.example) to a local `.entitlements` file and point `CODE_SIGN_ENTITLEMENTS` at that copy. Set `MIRAGE_FRIEND_LINK_HOST` to the matching hostname alone (for example, `relay.example`). The host must serve an `apple-app-site-association` file for your app and the `/add` path. After moving a relay to a new address, keep the old one working, set it as `MIRAGE_FORMER_RELAY_URL` and list both hosts in the entitlements.

For notifications, add Push Notifications and App Groups to both app IDs and use local copies of the app template and the [extension template](ios/Configuration/MirageNotify.entitlements.example). The relay also needs an Apple push key. Leave out the entitlements you don’t use. Without them Mirage works, but doesn’t notify.

Without a configured URL, the Debug simulator uses `http://127.0.0.1:8787`. Device and Release builds have no default service. The relay interface is documented in the [direct messaging](contract/v1.json), [group](contract/groups.json), [video](contract/video.json) and [story](contract/story.json) contracts. Video requires support from the relay and all recipients. Examples use synthetic data.

## Build and test

The project targets iPhone, iOS 18 and Swift 6. The test script selects an iPhone 17 simulator running iOS 27.3. Name the unit test classes to run. Without a class it also runs the UI tests, which are out of date: they look for the timer button that Build 15 took from the top of a chat.

```sh
./scripts/test-ios SignalTests
./scripts/test-ios ExchangeTests SavesTests
```

For another installed simulator, substitute its name and OS in the following command. It runs every unit test.

```sh
xcodebuild test -project ios/Mirage.xcodeproj -scheme Mirage \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.3' \
  -parallel-testing-enabled NO -only-testing:MirageTests
```

To build Mirage 0.1.1 (15) for a device without signing, run this command.

```sh
xcodebuild build -project ios/Mirage.xcodeproj -scheme Mirage \
  -configuration Release -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO
```

[scripts/build-emoji](scripts/build-emoji) makes the emoji list from Unicode Emoji 17.0 and CLDR 48.

The offline exchange integration test skips unless a separate local test harness provides `MIRAGE_EXCHANGE`. It requires an isolated loopback relay, disposable accounts and test-only storage inspection. Keep that inspection interface off any shared service.

## Privacy boundaries

- [SignalKit](ios/SignalKit) connects the client to the Signal protocol library. [PhotoCodec](ios/Shared/Photos/PhotoCodec.swift) re-encodes photos and encrypts them with a fresh key before upload. [VideoParts](ios/Shared/Video/VideoParts.swift) encrypts each clip in parts. You can record without sound if microphone access is off.
- What Mirage keeps on the phone is in an encrypted database. Its key is in the Keychain and never leaves the phone, and backups leave the database out. As in Signal, it can be read after the phone’s first unlock since it restarted, also while the phone is locked again. Before that, and to anyone without the phone’s key, it can’t. Losing or erasing the phone makes local history unrecoverable.
- The relay handles encrypted payloads and can observe routing information, group membership, sizes and timing. A recipient can capture or copy what they see, even when a message has a timer.
- A story is encrypted on your phone, and each friend gets its key in a Signal message of their own. Friends can’t see who else gets it. The relay sees which accounts do. It keeps the encrypted story for up to 24 hours.
- For notifications the relay keeps each phone’s Apple push token, app identifier and a random key. Apple sees when a phone is notified and gets a generic text with a sealed note of fixed length. The note says who sent the delivery, in which group, and whether it has a photo or a video or is a reaction to a snap or to something in the chat. So for a reaction to something you sent, the relay sees that much too, but not the emoji or the item. The phone opens the note and adds names from a small local file that is readable after the first unlock. The relay learns whom you removed as a friend and which groups you still share, so that it notifies you only about those groups. From Build 14 it also learns whom this phone muted as a stranger, for a day.
- The relay keeps the public key bundles that a phone publishes in advance, and hands out each one once. From Build 14 it can also keep one last-resort bundle per phone, which it hands out again and again when the others are gone. The first messages to that bundle, up to the first reply, can be read by someone who recorded them and later gets the phone’s keys, for about 34 days, or longer if the phone rarely syncs. For 24 hours the relay keeps which account was given a bundle of which other account.
- This is development software. Use test data. The client has not undergone an independent security audit.

## License

Mirage for iOS is released under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`). See [NOTICE.md](NOTICE.md) for source locations, license notices and changes in this source release. Mirage uses its own service and is independent of Signal.
