#!/usr/bin/env bash
# Disposable OpenSSH host for the SSH spike.
#   fixture.sh up        build, make throwaway keys, start on $PORT (default 2222)
#   fixture.sh rotate    replace the host key (simulates MITM / reinstall)
#   fixture.sh logs      sshd log
#   fixture.sh down      stop and delete container + throwaway keys
# Writes test settings to $STATE/env for the integration test. Keys and the
# password are generated per run and never committed.
set -euo pipefail
cd "$(dirname "$0")"
NAME=pygg-ssh-fixture
PORT="${PORT:-2222}"
BIND="${BIND:-127.0.0.1}"
STATE="${STATE:-$PWD/.state}"

case "${1:-}" in
up)
  docker build -q -t "$NAME" . >/dev/null
  rm -rf "$STATE"; mkdir -p "$STATE"
  ssh-keygen -q -t ed25519 -N '' -C pygg-fixture -f "$STATE/id_ed25519"
  ssh-keygen -q -t ed25519 -N 'fixture-pass' -C pygg-fixture-enc -f "$STATE/id_ed25519_enc"
  cat "$STATE/id_ed25519.pub" "$STATE/id_ed25519_enc.pub" > "$STATE/authorized_keys"
  PASS="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  # MSYS_NO_PATHCONV: keep Git Bash on Windows from rewriting /fixture.
  MSYS_NO_PATHCONV=1 docker run -d --name "$NAME" -p "$BIND:$PORT:22" \
    -e SSH_TEST_PASSWORD="$PASS" -v "$(cd "$STATE" && pwd -W 2>/dev/null || pwd):/fixture:ro" "$NAME" >/dev/null
  {
    echo "PYGG_SSH_HOST=127.0.0.1"
    echo "PYGG_SSH_PORT=$PORT"
    echo "PYGG_SSH_USER=pygg"
    echo "PYGG_SSH_PASSWORD=$PASS"
    echo "PYGG_SSH_KEY=$STATE/id_ed25519"
    echo "PYGG_SSH_KEY_ENC=$STATE/id_ed25519_enc"
    echo "PYGG_SSH_KEY_ENC_PASS=fixture-pass"
  } > "$STATE/env"
  for _ in $(seq 1 30); do docker logs "$NAME" 2>&1 | grep -q 'Server listening' && break; sleep 0.3; done
  echo "fixture up on $BIND:$PORT; settings in $STATE/env"
  ;;
rotate)
  docker exec "$NAME" sh -c 'rm -f /etc/ssh/ssh_host_ed25519_key* && ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/ssh_host_ed25519_key && kill -HUP 1'
  echo "host key replaced; sshd reloaded (it caches host keys since OpenSSH 9.8)"
  ;;
logs) docker logs "$NAME" 2>&1 ;;
down)
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$STATE"
  ;;
*) echo "usage: $0 up|rotate|logs|down" >&2; exit 2 ;;
esac
