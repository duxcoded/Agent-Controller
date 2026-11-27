# 09 — UI foundation

User priority: postpone real provider integration; develop landing and mobile experience first. Keep adapters unchanged.

Mobile libraries (compatible-version candidates, CI must resolve): Material 3 native widgets, Riverpod 2.6 for reactive state, go_router 14 for stateful tab routing, flutter_animate 4.5 for restrained animation. Official package pages: https://pub.dev/packages/flutter_riverpod, https://pub.dev/packages/go_router, https://pub.dev/packages/flutter_animate. Use native system font; add charts only when real series exist. Prioritize startup, 60fps scrolling, semantics, reduced motion, stable navigation, and dark/light. Do not add overlapping state/router/animation frameworks.

Design: green accent, neutral backgrounds, readable hierarchy, concise status labels, 5 tabs Home/Sessions/Tasks/Usage/Settings; wide screens use navigation rail. Separate real device state from optional preview fixtures. Empty states explain unavailable features; no misleading actions. Future session detail, markdown, approval sheet, QR and notifications use this shell.

Landing: static public preview, English, high-performance CSS, no runtime framework required for current marketing pages. Accessible semantic sections; release links and paid CTA withheld until working. Actual responsive visual/browser validation remains pending. No public deployment.

Acceptance: flutter analyze/test and emulator check, 360/390/768px layouts, contrast, text scale 1.3/2, offline retry, preview toggle, no fake telemetry, landing keyboard navigation and mobile/desktop screenshot review. CI status and visual validation must be reported separately.
