# Pygg Sync self-hosted relay. Easiest: docker compose (see docker-compose.yml and
# docs/self-hosting.md). Build from the repository root:
#   docker build -f deploy/self-hosted/Dockerfile -t pygg-sync-relay .
# Run with host networking so the relay binds the host loopback only
# (it rejects anything that does not arrive from 127.0.0.1, i.e. the TLS proxy):
#   docker run -d --name pygg-sync-relay --network host --restart unless-stopped \
#     -v /opt/pygg-sync/data:/data pygg-sync-relay
FROM node:24-alpine
WORKDIR /app
COPY packages/protocol ./packages/protocol
COPY apps/server/package.json ./apps/server/
RUN cd apps/server && npm install --omit=dev --no-audit --no-fund && npm cache clean --force
COPY apps/server/src ./apps/server/src
COPY deploy/self-hosted/start.sh /app/start.sh
# /data holds the database and the enrollment file; owned by the unprivileged user.
RUN mkdir -p /data && chown node:node /data && chmod 0700 /data && chmod 0755 /app/start.sh
ENV PYGG_SYNC_ENROLLMENT_FILE=/data/enrollment.json \
    PYGG_SYNC_REMOTE_DB=/data/relay.sqlite \
    PYGG_SYNC_REMOTE_PORT=8789 \
    NODE_ENV=production
USER node
VOLUME ["/data"]
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s CMD wget -q -O- "http://127.0.0.1:${PYGG_SYNC_REMOTE_PORT}/health" >/dev/null || exit 1
CMD ["/app/start.sh"]
