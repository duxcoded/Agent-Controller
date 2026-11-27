# Security

Pygg Sync is **end-to-end encrypted** between your PC and the phones you pair with it. The relay in between, your own server or Pygg Cloud, only forwards sealed messages.

## Pairing
- Phones are added face to face. On the PC, **Add a phone** shows a QR code holding the PC's public keys and a one-time secret that never goes to the relay.
- Both screens show the same 20-digit number. Nothing is trusted until you click **Add** on the PC.
- Removing a phone on the PC signs it out of the relay and rotates the encryption keys.

## What is protected
- **PC → phone:** the PC's status (sessions, replies, prompts, projects, usage, the PC's name) is encrypted for your paired phones and signed by the PC. Chats and diffs are sealed for the phone that asked.
- **Phone → PC:** every command, approval and Away change is signed by the phone and encrypted for the PC. The PC refuses anything unsigned, replayed or expired.
- **What the relay sees:** ids, states, times and agent types, needed to route messages and send notifications. It cannot read content or make your PC act.
- Each PC is visible only to the phones it trusts.

## Cryptography
- HPKE (RFC 9180): X25519, HKDF-SHA256, AES-128-GCM.
- Ed25519 signatures.
- A new encryption epoch at agent start, on phone changes and every 24 hours.
- Keys live in the operating system's secure storage (Windows Credential Manager, Android Keystore). The trusted-phone list and the "Always allow" rules are protected against changes made outside the app.

## Reporting a vulnerability
See [SECURITY.md](../SECURITY.md).
