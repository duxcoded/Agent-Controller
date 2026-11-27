# Mobile App

Flutter mobile UI v0.0.2. Feature-first layout: core (theme, router, state, models), shared components, features/overview, sessions, tasks, usage and settings. Material 3, Riverpod 2, go_router 14, flutter_animate 4.5.2; no remote font fetch or heavy chart dependency. Dark/light/system appearance, persistent navigation shell, responsive rail, reduced-motion handling and explicit empty/error/loading states.

Run flutter pub get, flutter analyze, flutter test from this directory. Native platforms remain ungenerated: flutter create --platforms=android,ios . (review changes and choose identifiers/signing). Use local development endpoint 10.0.2.2 on Android emulator or 127.0.0.1 on same-host simulator; debug-only cleartext exceptions may be required. Do not enable cleartext in release. Connection and theme settings are in-memory.

Live device data uses the existing development relay. No remote provider control, QR, sessions, quota, scheduling or cloud API yet. Optional Settings > Design preview shows clearly labeled illustrative sessions, tasks and usage; never mixes samples with device telemetry. No real task submission or approval buttons until integration is ready.

## Android (verified on a physical device, 2026-11-25)
The Android scaffold is generated and reviewed: application ID `vn.inviv.pyggsync`, minSdk 24, INTERNET/CAMERA/POST_NOTIFICATIONS, app backup and data extraction disabled, no cleartext in release (debug-only exception for 10.0.2.2/127.0.0.1/localhost), Firebase auto-init off and no `google-services.json` committed. See the on-device test notes for what was verified and what is still pending.

On Windows: `flutter pub get`, `flutter analyze`, `flutter test`, then `flutter run -d <device>` or `flutter build apk --debug` and `adb install -r build/app/outputs/flutter-apk/app-debug.apk`. To try the debug relay on a USB phone: `adb reverse tcp:8787 tcp:8787` and connect to `http://127.0.0.1:8787` with the dev token (debug builds only).
