# Pygg Sync privacy policy

Last updated: 2026-11-27

Pygg Sync connects the AI coding agents on your computer (the "PC app") with your phone (the "phone app") through a server (the "relay"). The relay is either Pygg Sync Cloud or a server you run yourself. This policy covers the PC app, the phone app and Pygg Sync Cloud. If you host your own relay, you control that server and its data.

## What stays on your PC
Folder paths, session ids, full transcripts, files and your agents' credentials stay on your PC. The PC app reads your agents' official hooks and status. It sends only what a feature needs, and it removes things that look like secrets before anything leaves the PC.

## What reaches the relay
- **From a PC paired with a phone:** a small routing record (session ids, states, times and agent types) plus an encrypted, signed package. Only the phones you paired can open the package. It holds project names, the PC's name, replies, permission prompts, folder names, usage and project status. The relay cannot read it.
- **Chats and diffs** are sent only when you open them on your phone. They are encrypted for that phone, and the relay keeps them for at most 10 minutes.
- **Commands from your phone** (approvals, runs, Away) are encrypted for your PC and signed by your phone.
- **Logins:** each PC and phone gets a random login token from the relay. No name, email or phone number is needed.
- **Pygg Sync Cloud account:** you sign in with GitHub. We keep your GitHub user id, user name, avatar address, your public GitHub email if you made one public, and when you joined and last signed in. We ask GitHub for no permissions beyond your public profile, and we do not keep GitHub's access token. A sign-in cookie keeps you signed in to the dashboard for up to 30 days. Names you give your PCs in the dashboard are stored with your account.
- **Notifications** (Pygg Sync Cloud): your phone's push token, so we can send notifications like "An agent is waiting for your approval". Notification texts never contain project names, commands or replies.
- **Activity history** (kind of event, time, ids) is kept for 7 days.

## What we do not do
- No advertising, no tracking and no selling or sharing of data.
- No analytics or crash-reporting services in the apps.
- No access to your contacts, location, photos or files on the phone. The camera is used only to scan the pairing QR, and no image is stored or sent.

## Deletion
- Removing a phone in the PC app signs it out and deletes its login and push registration on the relay.
- Disconnecting a PC deletes its login.
- Uninstalling the apps deletes their local data and keys.
- On Pygg Sync Cloud, data tied to a removed login is deleted within 7 days.
- **Delete account** in the Cloud dashboard signs out every PC and phone of your account and deletes the account at once. You can also revoke Pygg Sync Cloud's access in your GitHub settings (Applications).

## Security
- Pairing happens face to face, by scanning a QR on your PC.
- Content is encrypted with HPKE (X25519, AES-GCM) and signed with Ed25519. Keys are kept in your operating system's secure storage.
- The design and threat model are public: `docs/security.md` in the source repository.

## Children
Pygg Sync is a developer tool and is not directed at children under 13.

## Contact
Open an issue at https://github.com/nambean/Pygg-Sync, or use the contact address on the store listing.
