# Self-hosted relay

**Quick start:** Docker Compose with automatic HTTPS. See [docs/self-hosting.md](../../docs/self-hosting.md). This folder holds what it uses: `docker-compose.yml`, `Caddyfile`, `.env.example` and the `Dockerfile`.

## Without Docker
1. **Install:** Node 22.13+ on the server. Create a dedicated user and a private data directory, for example `/var/lib/pygg-sync` with mode 0700.
2. **Configure:**
   - set `PYGG_SYNC_ENROLLMENT_FILE` (absolute path) and `PYGG_SYNC_REMOTE_DB` (absolute path);
   - create the enrollment file with `{"version":1,"devices":[],"viewers":[]}`.
3. **Run:** `npm ci`, then `npm run serve:self-hosted`. A systemd example is in `pygg-sync.service.example`. The relay listens on `127.0.0.1:8789` only.
4. **Put a TLS proxy in front:** see `Caddyfile.example` or `nginx.conf.example`. Allow request bodies of at least 256 KB.
5. **Connect a PC:** `npm run pairing:admin -- device https://your-host` prints a one-time code for the desktop app.
6. **Add phones:** from the desktop app (**Add a phone**).

**Admin commands** (`npm run pairing:admin -- …`):
- `device https://your-host`: a one-time PC connection code;
- `device-list` and `device-revoke DEVICE_ID`: manage PCs;
- `list` and `revoke VIEWER_ID`: manage phones.

**Back up** the data directory (`relay.sqlite`, `enrollment.json`) while the relay is stopped, or copy it with SQLite's backup tools.
