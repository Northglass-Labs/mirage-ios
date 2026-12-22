<img src="ios/Mirage/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="88" alt="Mirage app icon">

# Mirage for iPhone

Mirage is a SwiftUI messenger for a small circle of friends. Open the camera, send a photo, or swipe right to catch up on chats. Text and photo messages use end-to-end encryption through [libsignal](https://github.com/signalapp/libsignal/tree/v0.110.0).

This repository contains the iOS client, tests and relay protocol. You can explore the app offline using the simulator. Live messaging requires an invitation and a compatible relay, which is operated separately.

## Try the app offline

1. Clone this repository and open [`ios/Mirage.xcodeproj`](ios/Mirage.xcodeproj) in Xcode. Allow Swift Package Manager to fetch the pinned dependencies.
2. Select the **Mirage** scheme and an iPhone simulator running iOS 18 or later.
3. Under **Product → Scheme → Edit Scheme → Run → Arguments**, add `-mirage-ui mixed` to **Arguments Passed On Launch**.
4. Run the Debug build. Tap **Chats** and open a conversation to see synthetic messages and photos. Switch the argument to `-mirage-ui groupMedia` to explore a group, or `-mirage-ui welcome` for onboarding.

The [simulator scenarios](ios/Mirage/SyntheticScenario.swift) use a test transport. Disable the launch argument before connecting to a relay. Use a physical iPhone for camera testing.

## Connect a test device

Select your own team and a unique bundle identifier in **Signing & Capabilities**. In the Mirage target’s **Build Settings**, add the user-defined setting `MIRAGE_RELAY_URL` with the HTTPS base URL of your test relay. Use a URL without credentials, query parameters or fragments. The value is embedded in the app. Keep signing settings local.

Enable a device passcode, install the app from Xcode and enroll with a single-use invitation from the operator. Exchange cards with another device and verify each other’s codes before sending. A group supports up to 16 people, including the creator. Members can verify each other for the group without becoming direct contacts.

Without a configured URL, the Debug simulator uses `http://127.0.0.1:8787`. Device and Release builds have no default service. The relay interface is documented in the [direct messaging contract](contract/v1.json) and [group contract](contract/groups.json). Examples use synthetic data.

## Build and test

The project targets iPhone, iOS 18 and Swift 6. The test script selects an iPhone 17 simulator running iOS 26.2.

```sh
./scripts/test-ios
./scripts/test-ios SignalTests
```

For another installed simulator, substitute its name and OS in the following command.

```sh
xcodebuild test -project ios/Mirage.xcodeproj -scheme Mirage \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -parallel-testing-enabled NO
```

The offline exchange integration test skips unless a separate local test harness provides `MIRAGE_EXCHANGE`. It requires an isolated loopback relay, disposable accounts and test-only storage inspection. Keep that inspection interface off any shared service.

## Privacy boundaries

- [SignalKit](ios/SignalKit) connects the client to the Signal protocol library. [PhotoCodec](ios/Mirage/Photos/PhotoCodec.swift) re-encodes photos and encrypts them with a fresh key before upload.
- The relay handles encrypted payloads and can observe routing information, group membership, sizes and timing. A recipient can capture or copy what they see, even when a message has a timer.
- This is development software. Use test data. The client has not undergone an independent security audit. Stories, video and push notifications are still unavailable.

## License

Mirage for iOS is released under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`). See [NOTICE.md](NOTICE.md) for source locations, license notices and changes in this source release. Mirage uses its own service and is independent of Signal.
