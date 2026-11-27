# Native PC programs (Rust)

| Crate | What it is |
|---|---|
| `agent` | The background agent: session list, usage, projects, runs from the phone, end-to-end encryption |
| `hook` | Called by each AI agent's hooks; reports to the agent and never blocks |
| `cli` | `pygg-sync` command: install hooks, connect, status |
| `e2ee` | HPKE, Ed25519 and framing shared with the phone app |
| `vault` | OS key storage (Windows Credential Manager; macOS Keychain and Linux Secret Service) |
| `spool` | Small on-disk buffer for hook events |

```sh
npm run native:build   # release binaries in native/target/release
npm run native:test
```
