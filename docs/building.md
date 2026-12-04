# Building Pygg Sync yourself

Windows and Android have ready-made downloads on [GitHub Releases](https://github.com/nambean/Pygg-Sync/releases/latest). **macOS and iOS are ready too**; Pygg Sync is a non-commercial open-source project without an Apple developer account for public distribution, so you build them from this repository with your own Mac. It takes about 15 minutes the first time.

Everything below starts from a clone:
```sh
git clone https://github.com/nambean/Pygg-Sync.git
cd Pygg-Sync
npm ci
```

## macOS: the desktop app and the agent
**You need:** macOS 12+, Xcode Command Line Tools (`xcode-select --install`), [Rust](https://rustup.rs) stable, Node 22.13+.

```sh
npm run package:macos
```
This builds the agent, hook and CLI (`native/target/release`), then the desktop app with those three inside it. The result is in `apps/desktop-ui/src-tauri/target/release/bundle/`:
- `macos/Pygg Sync.app`: drag it to **Applications**;
- `dmg/Pygg Sync_<version>_<arch>.dmg`: the same app as a disk image, to copy to another Mac.

Open it, then set up your agents under **AI agents** and connect to your relay under **Phone**, as on Windows ([self-hosting guide](self-hosting.md)). Your keys are kept in the macOS Keychain.

An app you built yourself opens normally. A copy you move to another Mac is unsigned: the first time, right-click it › **Open**, or run `xattr -dr com.apple.quarantine "/Applications/Pygg Sync.app"`.

Remote Desktop's PC side is Windows only (see [remote desktop](remote-desktop.md)); everything else works on macOS.

## iOS and iPadOS: the phone app
**You need:** a Mac with Xcode, [Flutter](https://docs.flutter.dev/get-started/install/macos) 3.47.8, CocoaPods (`sudo gem install cocoapods`), and an Apple ID. A free Apple ID is enough to install on your own iPhone or iPad.

1. Get the packages:
   ```sh
   cd apps/mobile
   flutter pub get
   ```
2. Open `ios/Runner.xcworkspace` in Xcode. Select **Runner › Signing & Capabilities**, choose your team (your Apple ID), and change the **Bundle Identifier** to something of your own, for example `com.yourname.pyggsync`.
3. Connect your iPhone or iPad with a cable, trust the Mac, and turn on **Developer Mode** on the device (Settings › Privacy & Security).
4. Build and install:
   ```sh
   flutter run --release
   ```
   or press **Run** in Xcode with the device selected.
5. On the device, trust your developer profile once: Settings › General › VPN & Device Management.

Then pair it like an Android phone: on the PC open **Phone › Add a phone** and scan the QR.

With a free Apple ID, Apple lets the app run for 7 days; run step 4 again to renew it. A paid Apple Developer account removes that limit and lets you use TestFlight for your other devices.

The home-screen widget needs a one-time setup in Xcode: see `apps/mobile/ios/PyggWidget/README.md`. Remote Desktop's phone side is Android only for now; the rest of the app is the same on iOS.

## Windows and Android from source
- Windows installer: `npm run package:windows` (see [remote desktop](remote-desktop.md#5-build-from-source) for the pinned remote desktop programs).
- Android APK: `cd apps/mobile && flutter build apk --release`; add `--dart-define=PYGG_DESK=1` and the receiver library for Remote Desktop (same guide).
