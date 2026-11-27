# Self-hosted server

M0 development relay: health, authenticated heartbeat, device snapshots, offline detection. In-memory and loopback-only; restart loses device records. Shared dev token is intentionally not production identity. No public bind, remote commands, TLS, database, WebSocket or E2EE yet. Do not expose via tunnel or deploy publicly. M1 replaces token with device/account credentials and durable storage; see architecture and ADR.
