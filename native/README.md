# Rust native runtime

Workspace contains `pygg-sync-hook` (six experimental IDE hook observers), `pygg-sync-agent` (headless collector, discovery, SQLite state and relay heartbeat), and `pygg-sync-spool` (optional signed hook replay). No Node needed for these native binaries. Tauri setup now calls native Rust discovery, diagnostics, configuration generation and review directly. Node relay and mobile remain unchanged.

Build: cargo build --release --manifest-path native/Cargo.toml
Tests: cargo test --manifest-path native/Cargo.toml
Probe: cargo run --manifest-path native/Cargo.toml -p pygg-sync-agent -- --probe
Start the existing local relay separately. Set the same development token and a distinct collector token, then run cargo run --manifest-path native/Cargo.toml -p pygg-sync-agent -- --collector. Do not run the Node agent at the same time. Native shares the device ID and OS SQLite instance lock, but stores its own native-sessions.sqlite; previous Node history is not migrated. Stop one implementation before starting the other. Both hook executables use the existing loopback collector wire contract. Optional PYGG_SYNC_HOOK_SPOOL=1 on both sides uses the signed local spool format; mixed-runtime replay needs real validation.

No permission control, task queue dispatch, public networking or secure pairing. Native hook and agent remain experimental. No builds or tests run by the author; see docs/24-native-agent.md.

Native doctor: cargo run --manifest-path native/Cargo.toml -p pygg-sync-agent -- --doctor. Tauri uses the same library; configuration review does not output other user settings.

Root shortcuts: npm run native:build, npm run native:test, npm run native:probe, npm run native:doctor, npm run native:agent. The npm commands are developer convenience only; compiled binaries can be invoked directly without npm or Node. All still require local development configuration.
