# Mascot animation library

The approved brand logo remains unchanged. Nine generated mascot poses are shipped as transparent 256×256 GIFs, with a PNG first-frame fallback. Each animation is 4 or 6 frames and runs twice, not forever. GIFs are intentionally palette-quantized; full-resolution generated art is not shipped in the app.

- Web: `apps/landing/public/brand/mascots/`
- Flutter: `apps/mobile/assets/mascots/`, `SyncMascot(MascotPose.*)`
- Preview all 12 UI scenarios at `/mascots` on the landing dev server.
- The actual landing uses welcome, coding, mobile, running and success artwork.
- The web server returns an illustrated 404 with HTTP 404 and an illustrated 503 with HTTP 503 when a file cannot be read. Static hosting must configure these pages separately.
- Flutter overview, onboarding and session loading/empty/error surfaces use the same asset set. Session status labels remain authoritative. Never infer completion from idle. Other app screens can opt in via the reusable component.
- Empty and no-results states reuse waiting artwork; 404 reuses error; maintenance reuses offline. The Cloud dashboard is planned, not implemented here.
- Respect reduced motion: use PNG with a picture media source on web and MediaQuery in Flutter; inactive Flutter routes also use static artwork. All text and controls remain independent from illustrations.

Review with `npm run dev:landing`, navigate to /mascots and a missing path, toggle reduced motion, and check mobile with `flutter analyze` and device testing.
