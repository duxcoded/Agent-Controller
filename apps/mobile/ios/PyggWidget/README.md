# Pygg Sync iOS widgets

Two WidgetKit widgets, **Pygg tasks** and **Pygg usage** (small and medium).
iOS widgets cannot page or scroll themselves, so the "swipe between tasks and
usage" of the Android widget is done the iOS way: drop one widget onto the
other to make a Smart Stack, then swipe the stack.

The widgets show the snapshot the app saves in the App Group
`group.vn.inviv.pyggsync` (`lib/core/home_widget_sync.dart`). They follow the
same rules as Android (`android/app/src/main/kotlin/vn/inviv/pyggsync/widget/WidgetModel.kt`):
the snapshot's age is always shown, after 15 minutes the Tasks card says
"Status unknown", and an old usage reading shows as "Usage unknown", never as a
number. Taps open the app on Sessions, Usage or Settings.

## One-time setup in Xcode (needs a Mac)

The sources are here, but the extension target has to be added to
`Runner.xcodeproj` in Xcode:

1. Open `ios/Runner.xcworkspace`.
2. File > New > Target > **Widget Extension**. Product name `PyggWidget`,
   untick "Include Live Activity" and "Include Configuration App Intent".
   Bundle id `vn.inviv.pyggsync.PyggWidget`. Activate the scheme if asked.
3. Xcode creates its own files in `ios/PyggWidget/`: delete the generated
   Swift files and the generated `Assets.xcassets` / `Info.plist` from the target,
   then add the existing `PyggWidget.swift`, `Assets.xcassets`, `Info.plist` and
   `PyggWidget.entitlements` from this folder to the **PyggWidget** target.
4. PyggWidget target > Build Settings: `INFOPLIST_FILE = PyggWidget/Info.plist`,
   `CODE_SIGN_ENTITLEMENTS = PyggWidget/PyggWidget.entitlements`,
   iOS Deployment Target **16.0**.
5. Signing & Capabilities: add **App Groups** with `group.vn.inviv.pyggsync`
   to both **Runner** (already listed in `Runner/Runner.entitlements`) and
   **PyggWidget**, with your team selected for both.
6. Runner target > Build Phases: make sure **Embed Foundation Extensions**
   contains `PyggWidget.appex`, and move that phase above "Thin Binary"
   (otherwise Flutter builds fail with a dependency cycle).
7. `flutter build ios` (or run from Xcode), then add the widgets from the
   home screen's widget gallery.

Background refresh (the Android Refresh button) is not available on iOS: the
widget updates whenever the app is open and when its timeline re-ages labels.
