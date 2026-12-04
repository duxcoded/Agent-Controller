#!/bin/sh
# coturn for Pygg Sync remote desktop (docker compose --profile desk up -d). Guide: docs/remote-desktop.md.
# Accounts are never stored: the relay mints short-lived credentials from PYGG_TURN_SECRET
# (coturn "use-auth-secret"), one quota identity per device.
set -eu
if [ "${#PYGG_TURN_SECRET}" -lt 16 ]; then
  echo "turn: set PYGG_TURN_SECRET in .env (openssl rand -hex 32)" >&2
  exit 1
fi
# The secret goes in a private config file, not on the command line (visible to every user in ps).
umask 077
conf="$(mktemp)"
printf 'static-auth-secret=%s\n' "$PYGG_TURN_SECRET" > "$conf"
unset PYGG_TURN_SECRET
set -- -c "$conf" \
  --log-file=stdout --simple-log \
  --listening-port=3478 --min-port=49160 --max-port=49260 \
  --realm="${PYGG_SYNC_DOMAIN:-pygg-sync}" \
  --fingerprint --use-auth-secret --stale-nonce=600 \
  --no-tls --no-dtls --no-cli --no-rfc5780 --no-stun-backward-compatibility \
  --user-quota=4 --total-quota=40 --max-bps=2500000 \
  --no-multicast-peers \
  --denied-peer-ip=0.0.0.0-0.255.255.255 \
  --denied-peer-ip=10.0.0.0-10.255.255.255 \
  --denied-peer-ip=100.64.0.0-100.127.255.255 \
  --denied-peer-ip=127.0.0.0-127.255.255.255 \
  --denied-peer-ip=169.254.0.0-169.254.255.255 \
  --denied-peer-ip=172.16.0.0-172.31.255.255 \
  --denied-peer-ip=192.0.0.0-192.0.2.255 \
  --denied-peer-ip=192.88.99.0-192.88.99.255 \
  --denied-peer-ip=192.168.0.0-192.168.255.255 \
  --denied-peer-ip=198.18.0.0-198.19.255.255 \
  --denied-peer-ip=198.51.100.0-198.51.100.255 \
  --denied-peer-ip=203.0.113.0-203.0.113.255 \
  --denied-peer-ip=224.0.0.0-255.255.255.255 \
  --denied-peer-ip=::1 \
  --denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff \
  --denied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff
if [ -n "${PYGG_TURN_EXTERNAL_IP:-}" ]; then
  # Never relay to this server itself either.
  set -- "$@" --external-ip="$PYGG_TURN_EXTERNAL_IP" --denied-peer-ip="${PYGG_TURN_EXTERNAL_IP%%/*}"
fi
exec turnserver "$@"
