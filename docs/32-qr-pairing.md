# QR viewer pairing

On trusted relay host, npm install (new qrcode dependency), then run npm run pairing:admin -- qr https://sync.example.com. Origin must be the actual HTTPS relay. CLI generates a one-use five-minute viewer grant and displays a terminal QR; no secret in arguments or URL. Terminal output is sensitive: avoid shared terminal, screenshots, recordings and logs. QR is JSON {version,kind,origin,code}, not a deep link. No device-write grant.

Mobile Settings > Scan pairing QR launches the camera. It accepts only the bounded versioned payload and HTTPS origin; then returns to Settings with origin and code filled. User must review the relay address and tap Pair phone; scanning never contacts a server or automatically connects. Manual code remains available. Standard TLS validation. QR camera dependency mobile_scanner 6.0.11 is selected for the existing Flutter SDK; native platform permissions/permission denial and camera lifecycle must be validated. Android native camera setup, iOS NSCameraUsageDescription, secure-storage entitlements and app backup policy are release gates; scaffold is not generated here. Build and CI deferred.

Windows desktop credential store implemented separately in docs/31-desktop-vault.md. PC enrollment can use a separate one-time device connection code (docs/39-device-pairing.md) or manual UUID and token binding. No background push or remote commands.

Update 2026-11-25: Android CAMERA permission declared; on a physical Android 10 phone the scanner requests permission, shows the camera preview, and on denial shows a "Camera access is off" state with retry and manual code entry. Scanning a real relay QR end to end and iOS remain pending. See the on-device test notes.
