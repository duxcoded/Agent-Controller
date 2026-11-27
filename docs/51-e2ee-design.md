# 51 — End-to-end encryption and command signing (design v2)

Status 2026-11-26: v2 after an adversarial review of v1. Step 1 done (Rust `native/e2ee` and Dart `apps/mobile/lib/core/e2ee`, byte-identical on the RFC 9180 A.1, RFC 8032 and shared vectors). Step 2 done, with one-QR onboarding: the desktop's Add a phone QR (v2) carries a one-time relay code, so a new phone connects and pairs in one scan; removing a phone signs it out of the relay after a push. Step 3 done and verified on a real PC and Android phone through the deployed relay (2026-11-26 21:53–21:56): signed Away on/off, a signed Run and a signed Allow decision; the relay stored only ciphertext and dropped it once delivered. Step 4 done and verified on a real PC and two Android phones through the deployed relay (2026-11-27). Step 5 done in code (2026-11-27): tenancy, no PC name at the relay, purge on switch, checks on the PC, threat model (section 10). **The external review is still open**, so the wording rule below still applies.

**Wording** (owner, 2026-11-27): steps 1–5 shipped and passed an internal adversarial review, so Pygg Sync is presented as end-to-end encrypted. An external audit stays on the roadmap.

## 1. Why

Today the relay (self-hosted or our Cloud) is fully trusted. Whoever runs it, or breaks into it, can:
- **Read** everything that leaves the PC: project names, tool activity, Claude's last reply, approval summaries and questions, transcripts, diffs, prompts sent from the phone, workspace names, managed-session messages, git summaries and usage.
- **Forge** what the PC obeys:
  - an `allow` on a pending tool call;
  - Away on or off;
  - a `start`/`continue`/`enqueue` command. That runs Claude Code with any prompt in an allowed folder: remote code execution on the PC through the server.

Phone and PC never exchange keys directly: both get one-time codes from the relay admin (docs/28, docs/39).

**Goals:**
1. **The PC obeys only the user:** it acts only on commands, decisions and Away changes signed by a phone paired face to face with it.
2. **The phone shows only the PC:** everything the phone displays about a PC is signed by that PC. Otherwise a relay could show "npm test" under the id of a dangerous approval.
3. **Confidentiality:** content leaves the PC encrypted to its paired phones only.
4. **No silent downgrade:** once paired, neither side ever falls back to plaintext or unsigned on the relay's word.
5. **Agents unaffected:** the relay stays a bounded store-and-forward service, and fail-open for agents is unchanged (ADR 0002). No valid decision means the PC's own dialog.

**Non-goals:** hiding traffic timing and volume from the relay, and a compromised PC OS account. Prompt-injected agents *are* in scope (section 3): they run on the PC with the user's rights.

## 2. Plaintext skeleton vs encrypted box

The relay needs a small skeleton for routing, push and expiry. Everything else goes in the box.

| Message | Plaintext skeleton (relay may read) | Encrypted (box or sealed) |
|---|---|---|
| Heartbeat | deviceId, protocol, platform, providers detected, session keys with status/freshness/pendingCount/provider/host/canContinue, approval ids + session key + expiry, managed ids + state + session key, task ids + states, `notify` bit for push, `e2ee` envelope | PC name, project, activity, last reply, approval tool/summary/questions, workspace names, managed messages, task prompts, projects (names, branch, files), check results, usage, command results text |
| Command (phone → PC) | deviceId, commandId, type, createdAt, expires, viewer id, ciphertext, signature | prompt, workspaceId, managedId, sessionKey, taskId, projectId, file, position, approval decision, answers, Away value |
| Reply (PC → one phone) | commandId, viewer id, ciphertext, PC signature | transcript, diff |
| Pairing request | deviceId, ciphertext, MAC | phone name, phone keys (sealed to the PC) |

**Away:**
- Today the Away flag is a plaintext home-presence signal.
- Under v2 it is a signed command to the PC. The heartbeat carries only a `notify` bit: "push the phones now", computed by the PC.
- The relay stops storing Away.

**Relay checks that move to the PC:** answers vs questions (`store.mjs` decide), `diff` file allow-list, `continue` needs canContinue, and command type vs Remote control. The relay keeps only shape, size and rate checks.

**Relay-written activity rows:**
- drop `deviceName`, `tool`, `type` and `error`;
- keep kind, time and ids;
- `check_finished` loses its tool name.

**Projects:** `projectId` becomes HMAC-SHA256(per-PC vault key, path), so guessed paths cannot be confirmed (today it is an unsalted hash, `projects.rs`).

**Sizes:** ciphertexts are padded to 256-byte buckets (commands) and 4 KB buckets (heartbeat box, replies).

## 3. Keys, trust and where they live

**Keys per install, generated locally:**
- **PC:** an X25519 key (receive), an Ed25519 key (sign) and a 32-byte HMAC key for project ids, in the OS credential store via `native/vault`.
- **Phone:** an X25519 key and an Ed25519 key in `flutter_secure_storage`. iOS uses `first_unlock_this_device` (ThisDeviceOnly), so keys never move to another phone through backup; Android already has `allowBackup="false"`.
- **Fingerprint:** SHA-256 over the public keys, shown as 4 groups of 5 digits.

**Pairing, face to face through the desktop app.** The relay-issued viewer code stays the way a phone logs in to the relay.
1. **The desktop shows a QR:** `pygg-sync:pair:1:` + base64url of a fixed binary record: version, deviceId, pcX25519, pcEd25519, 32-byte secret, 16-byte nonce, expiry (5 min). The secret never goes to the relay.
2. **The phone scans it** and pins the PC's keys and mode for that deviceId (section 5).
3. **The phone posts `POST /v1/pair/{deviceId}`** with an HPKE seal to pcX25519 of {phone name, phone X25519, phone Ed25519}, plus:
   - **phone signature:** Ed25519 over the pairing transcript (all QR fields + phone keys), as proof of possession;
   - **MAC:** HMAC-SHA256 with `HKDF(secret, "pygg-sync pair v1")` over the same transcript.
4. **The PC checks** the MAC and the signature, then shows "Add phone 'Pixel 8', fingerprint …?". Nothing is trusted until the user clicks Add. The secret is used once.
5. **Both screens** show the other side's fingerprint.

**Where the PC keeps trust:** in the OS vault, not in a plain file:
- the trusted-phone list;
- the "signed commands required" flag (section 5);
- the Remote control enabled flag and the allowed-folder list (today `control.json`).

An agent session running on the PC can write files in the home folder, so a plain file would let a prompt-injected repo add an attacker's phone key. If something only fits in a file, it is MACed with a vault key, and the desktop app warns when it changed outside the app.

**Revoking and key change:**
- The desktop app lists trusted phones; removing one starts a new epoch at once (section 4).
- A phone can forget a PC.
- A PC reinstalled has new keys: every phone shows "This PC's key changed — scan its QR again" and stops trusting it. No silent re-keying.

**Stolen unlocked phone:**
- Signing `allow`, `start`, `continue`, `prompt`, `enqueue` and Away-off needs user presence (biometric or device passcode) on the phone, at most once per 5 minutes.
- Later step (option): a hardware-backed P-256 signing key (StrongBox / Secure Enclave, user-auth-required) instead of Ed25519 for these.
- Remote kill: a second trusted phone can sign a "revoke phone X" command; relay-side viewer revocation also works while the relay is honest.

## 4. Formats

**One suite everywhere,** HPKE (RFC 9180): DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-128-GCM (0x0020 / 0x0001 / 0x0001).
- AES-128-GCM: RFC 9180 publishes test vectors for exactly this suite (A.1), browsers support AES-GCM natively (a future web viewer), and it is TLS's default strength.
- The heartbeat box uses AES-128-GCM too, under the epoch content key.
- Ed25519 for all signatures.
- **Binary encodings, never JSON:** every signed, MACed or AAD byte string is `"pygg-sync <purpose> v1"` followed by length-prefixed fields (u32 big-endian length + bytes). That avoids canonical-JSON disagreements between Rust, Dart and JS.
- **Libraries:** Rust: HPKE built on RustCrypto/dalek primitives (`x25519-dalek`, `ed25519-dalek`, `aes-gcm`, `hkdf`, `hmac`, `sha2`) in `native/e2ee`, so the Dart version mirrors it line by line. Dart: the primitives from `cryptography`.
- **Test vectors:** RFC 9180 vectors plus our own, in `tests/fixtures/e2ee-vectors.json`, read by both test suites.

**PC → phones (heartbeat):**
- The PC keeps an **epoch**: a counter persisted in the vault, plus a random 16-byte content key.
- A new epoch starts on phone removal, every 24 h and at agent start, and the counter never goes back.
- Every heartbeat has a persisted, monotonic `seq` within the epoch.
- The heartbeat `e2ee` envelope carries:
  - `epoch`, `seq`;
  - `keys`: per trusted phone, HPKE seal of the content key with `info = "pygg-sync wrap v1" | deviceId | epoch | viewerId`;
  - `box`: AES-128-GCM of the encrypted fields. The nonce is derived from (epoch, seq); AAD = `"pygg-sync hb v1" | deviceId | epoch | seq`;
  - `sig`: the PC's Ed25519 signature over `"pygg-sync hb-sig v1" | deviceId | epoch | seq | SHA-256(keys) | SHA-256(box) | SHA-256(plaintext skeleton)`.
- **The phone verifies `sig` with the pinned PC key before using anything:** the box *and* the plaintext skeleton. It rejects (epoch, seq) at or below its stored high-water mark for that PC.
- A missing, unverifiable or stale envelope shows "Can't verify this PC", never plaintext.
- **Cap:** 2^20 heartbeats per epoch (a new epoch starts before that).

**PC → one phone (transcript, diff):** an HPKE seal to the requesting phone (AAD `"pygg-sync reply v1" | deviceId | commandId | viewerId`), signed by the PC like the heartbeat.

**Phone → PC (all commands, decisions and Away):**
- **Inner plaintext:** the command, including every target id, `approvalDigest` for decisions, and `createdAt`.
  - `approvalDigest` is SHA-256 over the tool, summary and questions exactly as the phone showed them.
- **Sealing:** inner sealed to pcX25519 with AAD `"pygg-sync cmd v1" | deviceId | commandId | viewerId`.
- **Signature:** Ed25519 by the phone over `"pygg-sync cmd-sig v1" | deviceId | commandId | type | createdAt | expires | viewerId | SHA-256(ciphertext)`, so the whole outer envelope is covered.
- **The relay** forwards `{deviceId, commandId, type, createdAt, expires, viewer, ct, sig}`.

**PC checks, in order** (any failure: ignored and logged locally; for approvals the agent falls back to the PC dialog):
1. `viewer` is a trusted phone and `sig` verifies.
2. `expires - createdAt ≤ COMMAND_TTL_MS + 30 s`. `createdAt` is no earlier than 2 minutes before agent start, and now < `expires`.
3. `commandId` was not seen; seen ids are **persisted** until they expire. This applies to every type, including transcript and diff, which today skip the runner.
4. Decryption works, and the inner commandId, type, createdAt and expires equal the outer ones.
5. Only inner values are used. For `decide`: the approval is pending, `approvalDigest` equals the digest of what the PC sent, and answers match the questions (moved from the relay).

**Unsigned paths retired:** once required, the PC ignores `decisions` and `away` in the heartbeat reply (`relay.rs` Reply, `main.rs` `relay_reply`/`resolve`). They arrive only as signed commands.

**Command polling:** the PC always polls when at least one phone is trusted, not only when Remote control or sharing is on. The relay allows `decide` and `away` regardless of `remoteControl`.

## 5. Modes and downgrade protection

- **Phone:** after a QR scan, mode `required` is pinned per deviceId. Only "Forget this PC" on the phone clears it. The phone never sends plaintext to, or shows unsigned data from, a pinned PC.
- **PC:** the first pairing sets the vault flag "signed commands required". It stays set when the last phone is removed: remote control and remote approvals are then simply off. It is cleared only by an explicit, warned toggle in the desktop app.
- **Relay:** ships first and accepts both shapes. When it sees a PC whose heartbeat has an `e2ee` envelope, it rejects plaintext commands for that PC with `e2ee_required`. Old apps then get a clear error rather than a silent 5-minute stall, which matters most for phone-started sessions, where no PC dialog exists.
- **Old relays:** reject heartbeats with `e2ee` (exact-shape parsers). The PC reports "relay too old" and never falls back to plaintext.
- **Switch-over:** when a PC switches to required, the relay purges that PC's plaintext activity, decisions and commands.

## 6. Shared relays (tenancy)

On a shared self-hosted relay, every viewer currently sees every PC (`store.list`, `store.activity`) and receives every PC's push. Encryption hides content but not that metadata.
- Pairing a phone with a PC (section 3) also creates a **viewer → device access entry** on the relay.
- Lists, activity, push and command/pairing mailboxes are filtered by it.
- Mailboxes are bounded per viewer, so one viewer cannot fill another's.

The relay enforces this honestly; it is protection between co-tenants, not against the operator.

## 7. Rollout

| Step | Ships | Exit check |
|---|---|---|
| 1 Crypto core | Rust crate `native/e2ee` + Dart library + shared vectors; binary encodings; HPKE, signatures, MAC, wraps | RFC 9180 vectors and cross-language round trips pass on Windows, Linux and Android |
| 2 Pairing and trust | Desktop QR, phone scan, MAC + proof of possession, confirm on PC, vault-held trust list and flags, fingerprints, relay pairing mailbox and access entries | A relay double that swaps keys, replays a QR or adds a phone without the click is rejected |
| 3 Signed commands, decisions and Away | Everything in section 4 "Phone → PC", persisted seen ids, unsigned paths retired, user presence on the phone | Forged, redirected, replayed (also after agent restart), expired and unsigned commands do nothing; a real approval and Run still work |
| 4 Signed and encrypted heartbeat and replies | Envelope, epochs, high-water marks, "Can't verify" UI, padding, HMAC project ids | Forged or replayed boxes and skeletons are rejected; a populated relay DB contains no names, prompts, summaries, replies or paths |
| 5 Clean-up | Relay checks moved, activity scrubbed, purge on switch, tenancy filters, threat model doc, external review | Review done before any "end-to-end encrypted" wording |

Step 3 goes first after pairing: it closes remote code execution. Steps 3 and 4 both need pairing (step 2).

### Step 4 as built (differences from section 4)
- **The box holds the whole heartbeat**, not only the encrypted fields. The phone displays only what is in a verified box. The skeleton is not signed: the relay ages and filters it (offline, decided approvals), so a signature over it could not verify. The phone takes from the relay only liveness, its own command list and which approval ids are still open; a relay can hide those anyway, and it cannot forge anything shown.
- **Skeleton** (`envelope::skeleton`): sessions without project, activity and last reply; approvals as id, session, times and provider, with tool `Private` and an empty summary; managed runs without activity or message; queue tasks without previews; no folders, projects or usage. The PC name stays in plaintext for the relay's own notices until step 5.
- **Project ids** stay unsalted hashes: once signed commands are required they appear only inside the box and inside sealed commands, never in plaintext.
- **Epoch counter** is kept in the MACed trust file (`e2ee.json`), not the vault; the content key exists only in the agent's memory.
- **Replies** are sealed to the phone that asked (the trusted phone that signed the command) and signed by the PC.

### Step 5 as built
- **Tenancy:** a PC that requires signatures sends `viewers`, the relay logins of its trusted phones (recorded when each phone paired through the relay). Only those phones get the PC in their device list, its activity and its push, and only they can queue commands for it. Pairing (`POST /v1/pair/{deviceId}`) stays open so a new phone can join. A phone paired before logins were recorded has no login on the PC; while any such phone is trusted, the PC sends no list and every phone on the relay sees it. Pairing that phone again turns the filter on.
- **No PC name at the relay:** the skeleton says `PC`, the real name is in the box, and the relay's activity rows for a signed PC carry no name.
- **Purge on switch:** the first signed heartbeat deletes the PC's activity, decisions, commands, chats and diffs the relay kept from before.
- **Checks on the PC:** for signed commands the relay sees only the type, so the PC does every content check itself:
  - decision digest and answers (`approvals::resolve_signed`);
  - a diff only for a file in the project's changed list (`projects::diff`);
  - continue only when allowed (`control::can_continue`);
  - Remote control on and the folder allowed (`control::Runner::execute`).
  The relay keeps shape, size and rate checks.

## 8. Open questions

1. **Several phones:** a trusted phone vouches for a new one by signing its key, with confirmation on the PC.
2. **Web dashboard:** a browser cannot scan the QR. Use a short code from the desktop app and a PAKE (e.g. SPAKE2) through the relay; non-extractable WebCrypto keys.
3. **Lost PC vault:** new keys and re-pairing. No key backup.
4. **Hardware-backed phone signing keys** (P-256) vs Ed25519 in secure storage plus user presence.

## 9. Review log

- **v1 → v2 (2026-11-26):** adversarial review. Fixed:
  - the relay could forge what the phone displays: PC signatures and `approvalDigest`;
  - plaintext downgrade: pinned modes;
  - unsigned fallback after the last phone is removed: sticky flag;
  - unsigned targets and replay after restart: full-envelope signatures, `createdAt`, persisted ids;
  - stolen unlocked phone: user presence, ThisDeviceOnly;
  - a writable trust file: vault;
  - the unsigned decision/Away path: retired, and polling made independent of Remote control;
  - relay logic needing encrypted fields: skeleton table, checks moved to the PC;
  - co-tenant visibility: access entries;
  - other leaks: Away and projectId, padding, a sealed phone name, purge;
  - a heartbeat sequence that did not exist: persisted (epoch, seq);
  - pairing hardening: consume once, confirm, binary MAC;
  - rollout traps: `e2ee_required`, no fallback on old relays;
  - sizes and nonce limits.

## 10. Threat model (step 5)

| Who | Can | Cannot |
|---|---|---|
| **Relay operator or anyone who controls the relay** | See which PCs and phones exist and when they are online; see the session ids, states, timestamps and agent types in the skeleton; see command types and sizes; delay, drop or replay what it forwards; withhold approvals; refuse service | Read project or folder names, the PC's name, replies, chats, diffs, prompts, approval details or usage (all in boxes only trusted phones open); make the PC act (commands, decisions and Away are signed by a trusted phone and checked, replays are refused by id and time); make a phone display something the PC did not send (the box is signed by the pinned PC key; old boxes are refused by epoch and seq); add a phone (adding needs the user's click on the PC after a face-to-face QR) |
| **Another user of a shared relay** | Pair with a PC only through that PC's QR, which needs the PC owner's click | See or command a signed PC that does not list them (tenancy, enforced by an honest relay) |
| **Network attacker** | Nothing beyond the relay operator's view; TLS protects the transport | Same as the relay |
| **Lost or stolen phone** | Act as the user while unlocked and trusted | Keep access once the phone is removed in the desktop app: its signature is refused, a new epoch starts and its relay login is revoked |
| **Prompt-injected agent on the PC** | Run tools the user allows; read files the user can read | Add a phone or an Always allow rule (the trust list and project rules are MACed with a vault key, and edits outside Pygg Sync are refused); approve its own prompts |
| **Malware with the user's OS account** | Everything the user can do | Out of scope |

**Residual risks:**
- Metadata stays visible: session timing, agent types, command types and counts.
- Phones paired before relay logins were recorded see no tenancy filter until they are paired again.
- Phone keys live in the OS keystore, not in hardware.
- There is no key backup: a reinstalled PC gets new keys and its phones must be paired again.

**Before saying "end-to-end encrypted":**
- an external review of `native/e2ee`, `envelope.rs`, `signed.rs`, `pairing.rs` and the phone's `lib/core/e2ee`;
- an independent re-run of the step 3–5 exit checks.
