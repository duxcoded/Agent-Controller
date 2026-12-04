# Remote Desktop

See and control your Windows PC from your Android phone, and unlock it from the phone when it is locked. Video, input and the unlock request are end-to-end encrypted between the PC and phones you paired; the relay and the TURN server only pass encrypted packets.

Setup is done from the command line on the PC (section 2).

![A Windows PC controlled from the phone, with the key bar](screenshots/remote-desktop.webp)

## What you need
- **PC:** Windows 10 or 11 with an **NVIDIA GPU** (the video is encoded with NVENC; other GPUs are not supported yet). Pygg Sync installed and connected to your relay.
- **Phone:** Android 10+ (arm64 or x86_64), already added under **Phone › Trusted phones** on the PC.
- **Relay:** your self-hosted relay. A **TURN server** is strongly recommended (section 4): without it, remote desktop only connects where the phone and PC can reach each other directly, which often fails on mobile data.

## 1. Install

Pygg Sync is a non-commercial open-source project, so its programs are **not code-signed** (a signing certificate costs money every year). Windows and Android warn about that; here is how to install anyway, and how to check that what you install is what was built.

### PC
1. Download `pygg-sync-<version>-x64-setup.exe` from the [releases](https://github.com/nambean/Pygg-Sync/releases/latest).
2. Check it (optional, recommended): in PowerShell run `Get-FileHash .\pygg-sync-<version>-x64-setup.exe` and compare the hash with `SHA256SUMS.txt` in the same release.
3. Run it. **SmartScreen** says "Windows protected your PC": click **More info › Run anyway**. If your browser blocks the download, choose **Keep**.

The installer puts two extra programs next to the agent: `pygg-sync-desk.exe` (one per remote desktop session) and `pygg-sync-desk-svc.exe` (the unlock service, only installed when you turn unlocking on). The agent is built with their SHA-256 and refuses to start or install any other file.

### Phone
1. Download `pygg-sync-<version>.apk` from the same release (the remote desktop build).
2. Android asks to allow installs from your browser or file manager: allow it for this one install, then you can turn it off again.
3. **Play Protect** may say the app is from an unknown developer: tap **More details › Install anyway**.

An APK signed with a different key cannot update an installed one: if Android says the package conflicts, uninstall the old app first (you then add the phone again on the PC).

## 2. Turn it on (on the PC)
Open a terminal on the PC. `<phone>` is the phone's name as shown under **Trusted phones** (the start of it is enough).
```powershell
pygg-sync desk on
pygg-sync desk allow <phone> control     # or: view (screen only, no input)
pygg-sync desk status
```
On the phone, open the PC and tap **View screen** under **Remote Desktop**. `pygg-sync desk revoke <phone>` takes the permission away; `pygg-sync desk off` turns remote desktop off for every phone.

The installer does not add `pygg-sync` to `PATH`; run it from the install folder:
```powershell
& "$env:LOCALAPPDATA\Pygg Sync\runtime\pygg-sync.exe" desk status
```

## 3. Unlock the locked PC from the phone (optional)
A locked PC shows the lock screen, which normal programs cannot see or type into. A small Windows service (`PyggSyncDeskUnlock`, running as SYSTEM) does that part, only for phones you allow, and only while the PC is locked:
```powershell
pygg-sync desk unlock on <phone>     # Windows asks for administrator rights (UAC)
pygg-sync desk unlock off <phone>    # that phone only
pygg-sync desk unlock off            # removes the service
```
The phone must already have **control**. On the phone, when the PC is locked, tap **Unlock from this phone**, confirm with your fingerprint or screen lock, then type your Windows PIN or password on the phone's keyboard.

How it is protected:
- The phone signs a fresh one-time challenge with its own key; the service checks it against a list only administrators can change (`C:\Program Files\Pygg Sync\Desk\unlock.json`).
- The phone's keys go only to the Windows sign-in screen. Once the PC unlocks, the service stops (after at most 5 minutes in any case), and nothing more is typed.
- Only the console session (the PC's own screen) is supported, not Remote Desktop (RDP) sessions.

After updating Pygg Sync, run `pygg-sync desk unlock on <phone>` again to update the service.

## 4. TURN server (with the Docker relay)
TURN relays the encrypted video when the phone and PC cannot connect directly. It runs next to your relay from the same `deploy/self-hosted` folder.

1. Open the ports on the server's firewall: **UDP and TCP 3478**, **UDP 49160–49260**.
2. Add to `.env`:
   ```sh
   PYGG_TURN_SECRET=<output of: openssl rand -hex 32>
   PYGG_TURN_URLS=turn:sync.example.com:3478?transport=udp,turn:sync.example.com:3478?transport=tcp
   # Only on clouds that put the server behind 1:1 NAT (AWS, GCP, Azure...):
   # PYGG_TURN_EXTERNAL_IP=<public ip>/<private ip>
   ```
3. Start it, and restart the relay so it picks up the secret:
   ```sh
   docker compose --profile desk up -d
   docker compose logs turn | tail     # "Relay ports initialization done"
   ```
The relay hands each PC and phone short-lived TURN credentials (1 hour) derived from the secret; no accounts are stored. coturn is limited to 4 allocations per device, 40 in total and 20 Mbit/s per session, and refuses to relay to private, loopback and link-local addresses.

**Without Docker:** install coturn and use the same settings as `deploy/self-hosted/turn.sh` (`use-auth-secret`, the same `static-auth-secret` as `PYGG_TURN_SECRET` in the relay's environment, and the `denied-peer-ip` list).

TURN over TLS (port 443/5349, for networks that block everything else) is not supported yet.

## 5. Build from source
Unsigned release builds are reproducible from this repository; CI builds them on every push (`desk` and `desk-android` jobs, downloadable as artifacts).

**PC** (Windows, Rust stable MSVC, Node 22):
```powershell
node scripts/build-native.mjs              # agent, CLI, hook + pygg-sync-desk and pygg-sync-desk-svc, pinned
npm ci; npm run package:windows            # the installer, in apps/desktop-ui/src-tauri/target/release/bundle/nsis
```
`build-native.mjs` builds the two remote desktop programs first and compiles their SHA-256 into the agent and CLI (`PYGG_DESK_HELPER_SHA256`, `PYGG_DESK_SVC_SHA256`). A release agent without these refuses to install the unlock service; do not copy a rebuilt `pygg-sync-desk*.exe` over an installed one, rebuild all of them together.

**Phone** (Android SDK + NDK, Rust with `rustup target add aarch64-linux-android`, Flutter 3.47.8):
```sh
# Point Cargo at the NDK's clang (see native/desk/android-rx/cargo-config.example.toml), then:
cargo build --release --target aarch64-linux-android --manifest-path native/desk/android-rx/Cargo.toml
mkdir -p apps/mobile/android/app/src/main/jniLibs/arm64-v8a
cp native/desk/android-rx/target/aarch64-linux-android/release/libdesk_rx.so apps/mobile/android/app/src/main/jniLibs/arm64-v8a/
cd apps/mobile && flutter build apk --release --dart-define=PYGG_DESK=1 --target-platform android-arm64
```
Without `--dart-define=PYGG_DESK=1` the app is built without remote desktop. To sign with your own key, add `android/key.properties` (see `apps/mobile/android/app/build.gradle.kts`); otherwise the APK uses the debug key.

## Limits
- Windows PC with an NVIDIA GPU; Android phone (arm64 or x86_64). On iOS the rest of the app works; Remote Desktop is Android only for now.
- One phone at a time per PC (another phone gets "busy"). Unlocking shows the main display only.
- Setup is command-line only for now.

## Troubleshooting
- **"Remote Desktop is off on this PC" / "not allowed":** run `pygg-sync desk status` on the PC and check the phone is listed with `control` (or `view`).
- **Stuck at connecting:** set up TURN (section 4), check the firewall ports, and `docker compose logs turn` while connecting.
- **Black screen or the session ends at once:** check that the NVIDIA driver is installed and up to date.
- **"Unlocking from the phone is not set up on this PC":** run `pygg-sync desk unlock on <phone>` (as above) and accept the UAC prompt.
- The unlock service writes a short log next to it, in `C:\Program Files\Pygg Sync\Desk`.
