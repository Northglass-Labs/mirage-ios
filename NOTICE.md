# Mirage for iOS

Copyright © 2026 Mirage contributors

SPDX-License-Identifier: AGPL-3.0-only

You may redistribute and modify Mirage for iOS under version 3 of the GNU Affero General Public License. This program is distributed without warranty, including any implied warranty of merchantability or fitness for a particular purpose. See [LICENSE](LICENSE) for the complete terms. Third-party components retain their respective copyright and license notices.

## Source and build information

The [Mirage iOS repository](https://github.com/Northglass-Labs/mirage-ios) contains the app, SignalKit adapter, tests, Xcode project, build settings, protocol definitions and [build instructions](README.md). Use the source revision matching your build.

**22 December 2026 · Initial public source based on 0.1.0 (1).** This edition removes operator-specific relay and team settings, substitutes example bundle identifiers and a generic camera queue label, adds a client source notice in Settings, and adjusts local testing instructions for the standalone client. The app does not ship a relay implementation.

**22 December 2026 · 0.1.0 (3).** Adds open account setup, single-use friend links with approval, encrypted video for direct and group chats, microphone and disk-space disclosures, updated protocol examples and tests. Updates camera startup, full-screen review and the group creation button. The [Associated Domains template](ios/Configuration/Mirage.entitlements.example) supports opening friend links directly. Signing and relay settings remain local.

**22 December 2026 · 0.1.1 (4).** Adds compact chat media markers, a custom recipient sheet, camera lighting and slide-to-zoom while recording. Moves quality selection to camera settings, defaults videos to looping, makes new saved photos inline and updates recording finalization and video compatibility feedback.

**22 December 2026 · 0.1.1 (6).** Aligns full-screen camera framing with photo review, adds a compact activity line to Chats, and adds encrypted photo and video open receipts for direct and group conversations.

**23 December 2026 · 0.1.1 (7).** Adds reactions, hands-free recording, longer videos with automatic quality, text on photos and videos, photos from the library, and saving to the camera roll with an encrypted notice to the author. Adds emoji data from Unicode.

**23 December 2026 · 0.1.1 (8).** Adds notifications with an extension that names the friend or group on the phone, a live connection to the relay, a choice of camera lenses, removing a friend, first frames for saved videos and upload percentages. Signing, push and relay settings remain local.

**23 December 2026 · 0.1.1 (9).** Adds encrypted receipts for texts, delivery marks, message details, replies, who opened a snap in a group, a confirmation after comparing safety numbers, an emoji as a group’s icon, a friend’s name in friend links, the system tab bar, and support for a former relay address in friend links.

**24 December 2026 · 0.1.1 (11).** Includes the changes of 0.1.1 (10), which was not released on its own: groups without required checks, usernames and nicknames, profiles, adding friends from a group, sending right after an approval, drawing on photos and videos, a default reaction, pasted photos and pinch to zoom. Adds light and dark appearance with a setting, system bars, lists, sheets and buttons, and changing the chat timer from Details.

**24 December 2026 · 0.1.1 (12).** Fixes the camera, which stayed blank after visiting another page.

**24 December 2026 · 0.1.1 (13).** Adds stories: photos and videos for chosen friends for 24 hours, with views, hearts and answers. Puts adding a friend and making a group behind one button, centers the titles of Chats and Stories, and declares that the app uses only exempt encryption.

**25 December 2026 · 0.1.1 (14).** Opens photos and videos in a chat from their thumbnail, joins the two settings screens into one, switches cameras with a double tap, shows read texts as opened in Chats, and keeps a last-resort key bundle on the relay.

**26 December 2026 · 0.1.1 (15).** Moves local state into an encrypted database that the notification extension shares, so that messages arrive while the app is closed. Adds a count on the app icon and notifications for reactions. Replaces the retention choices with two send buttons, one for a limited view with one replay and one for sending into the chat. Adds dragging down to close a photo, video or story, the logo as a cover in the app switcher, and a camera on a group’s row. Removes the passcode requirement. Adds GRDB.swift and SQLCipher as dependencies.

## Emoji data

The [emoji list](ios/Mirage/Chat/Emoji.json) is made from Unicode Emoji 17.0 and CLDR 48 data, copyright © 1991–2026 Unicode, Inc., under the [Unicode License v3](ios/Mirage/Settings.bundle/Unicode.plist). The license is also in iOS Settings under **Apps → Mirage → Unicode license**.

## libsignal and dependencies

libsignal is copyright © 2020–2026 Signal Messenger, LLC. Mirage uses the unmodified Swift package and native iOS XCFramework at version 0.110.0 under [AGPL-3.0-only](https://github.com/signalapp/libsignal/blob/v0.110.0/LICENSE).

- [Exact upstream source](https://github.com/signalapp/libsignal/tree/8e12b1526f34313ca1d5a59dcea355e47caecde8) and [SwiftPM revision](ios/Mirage.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)
- [Native artifact URL and checksum](ios/SignalKit/Package.swift), [Rust dependency lockfile](https://github.com/signalapp/libsignal/blob/v0.110.0/Cargo.lock) and [Swift integration guide](https://github.com/signalapp/libsignal/blob/v0.110.0/swift/README.md)
- [Native library build script](https://github.com/signalapp/libsignal/blob/v0.110.0/swift/build_ffi.sh) and [XCFramework packaging script](https://github.com/signalapp/libsignal/blob/v0.110.0/swift/build_xcframework.py)
- [Bundled license and dependency acknowledgments](ios/Mirage/Settings.bundle/Libsignal.plist), also available in iOS Settings under **Apps → Mirage → libsignal licenses**

Signal does not support third-party use of libsignal. See the [upstream project](https://github.com/signalapp/libsignal/tree/v0.110.0).

## GRDB.swift and SQLCipher

From 0.1.1 (15) Mirage keeps its local database with Signal’s forks of GRDB.swift and SQLCipher, as unmodified Swift packages. The [SwiftPM revisions](ios/Mirage.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) are pinned.

- [GRDB.swift 5.26.0-signal.3](https://github.com/signalapp/GRDB.swift/tree/ed8ed92e4b73a8287a4545c457fcb668407baf2c), copyright © 2015–2020 Gwendal Roué, under the MIT License. [Bundled license](ios/Mirage/Settings.bundle/GRDB.plist), also available in iOS Settings under **Apps → Mirage → GRDB.swift license**
- [SQLCipher 4.22.0-signal.1](https://github.com/signalapp/sqlcipher/tree/491c446013a277ded38dc456c559c035d862f632), copyright © 2025 ZETETIC LLC, under a BSD-style license. [Bundled license](ios/Mirage/Settings.bundle/SQLCipher.plist), also available in iOS Settings under **Apps → Mirage → SQLCipher license**
