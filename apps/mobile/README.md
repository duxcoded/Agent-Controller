# Pygg Sync phone app (Flutter)

Sessions, approvals, questions, runs, projects and usage for the PCs you paired. Android 10+, iOS and iPadOS (build it yourself: docs/building.md).

```sh
flutter pub get
flutter test
flutter build apk --release
```

Release signing reads `android/key.properties` (not in the repository); without it the build is signed with the debug key.
