# Self-hosting the Pygg Sync relay

About 15 minutes. You run the relay, the small server that passes status, approvals and commands between your PC and your phone. The desktop app and the phone app are the same apps Cloud users have; you point them at your server.

## What you need
- A small Linux VPS (1 vCPU and 512 MB RAM are plenty) with Docker and the Docker Compose plugin.
- A DNS name pointing at it (an A or AAAA record), for example `sync.example.com`.
- Ports 80 and 443 open. Caddy uses them to get and renew the HTTPS certificate.

## 1. Start the relay
```sh
git clone https://github.com/nambean/Pygg-Sync.git
cd PyggSync/deploy/self-hosted
cp .env.example .env        # set PYGG_SYNC_DOMAIN=sync.example.com
docker compose up -d
curl https://sync.example.com/health    # {"status":"ok","protocol":1,"mode":"self-hosted"}
```
`docker compose up -d` pulls the published image (`ghcr.io/nambean/pygg-sync-relay`). To build from source instead, run `docker compose build` first. In production, pin a release with `PYGG_SYNC_VERSION`.

The relay listens on `127.0.0.1:8789` only. It accepts nothing that does not come through Caddy on the same host.

## 2. Connect your PC
On the server, create a one-time PC connection code (valid 5 minutes):
```sh
docker compose exec relay node apps/server/src/remote/pairing-admin.mjs device https://sync.example.com
```
On the PC, install Pygg Sync and open **Phone**. Paste the code under **Paste it here** and click **Connect**. The page then shows **Connected**.

## 3. Add your phone
In the desktop app, open **Phone › Trusted phones › Add a phone**. On the phone, install Pygg Sync and scan the QR. That one scan logs the phone in to your server and pairs it with the PC. Check that both screens show the same fingerprint, then click **It matches, add**.

Add more phones or a tablet the same way. Removing a phone in the desktop app signs it out.

## 4. Back up
Everything lives in the `relay-data` volume (`relay.sqlite`, `enrollment.json`). Back it up nightly. The relay is stopped for a few seconds so the copy is consistent; PCs and phones reconnect on their own.
```sh
docker compose stop relay
docker compose cp relay:/data ./backup-$(date +%F)
docker compose start relay
```
To restore: `docker compose stop relay`, then `docker compose cp ./backup-YYYY-MM-DD/. relay:/data`, then `docker compose start relay`. Test a restore once before you rely on it.

The relay keeps little: 7 days of activity, approvals for 5 minutes, chats and diffs for 10 minutes. With end-to-end encryption on (a phone added with **Add a phone**), it stores the PC's status as ciphertext.

## 5. Upgrade or roll back
```sh
docker compose pull && docker compose up -d     # newer image; the database migrates on start
```
To roll back, set `PYGG_SYNC_VERSION` to the previous release and run `docker compose up -d`. A database already migrated by a newer version does not open in an older one (the relay stops with "unsupported schema"), so take a backup before each upgrade and restore it when you roll back.

## Remote desktop
To see and control your PC from the phone, also run the TURN server from the same folder (`docker compose --profile desk up -d`). See [remote desktop](remote-desktop.md#4-turn-server-with-the-docker-relay).

## Notifications
Push notifications are part of the hosted Pygg Sync Cloud. On a self-hosted relay, the phone app refreshes while it is open, and approvals wait until you open it (up to 5 minutes; after that the agent asks on the PC).

## Without Docker
See `deploy/self-hosted/README.md`: Node 22.13+, a systemd unit (`pygg-sync.service.example`) and nginx or Caddy as the TLS proxy (`nginx.conf.example`, `Caddyfile.example`). Allow request bodies of at least 256 KB, because encrypted heartbeats are larger.

## Limits
- **One owner per server.** Every paired phone can see every PC on the server. Separate access per user comes with end-to-end encryption step 5 (`docs/security.md`).
- Up to 100 PCs and 32 phones.
- **Security:** end-to-end encrypted between your PC and your phones; see `docs/security.md`.

## Troubleshooting
- **No certificate:** check that the DNS name resolves to this server and that ports 80 and 443 are reachable. Run `docker compose logs caddy`.
- **PC shows offline:** run `docker compose logs relay`, check the PC's clock, and make sure your proxy allows bodies of 256 KB.
- **Phone says "Can't verify this PC":** the phone is no longer trusted by that PC, or the PC was reinstalled. Add the phone again from the desktop app.
