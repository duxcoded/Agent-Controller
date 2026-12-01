#!/bin/sh
set -eu
# Fresh host key per container unless one exists (rotate.sh deletes it).
[ -f /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
: "${SSH_TEST_PASSWORD:?set SSH_TEST_PASSWORD}"
echo "pygg:${SSH_TEST_PASSWORD}" | chpasswd
if [ -f /fixture/authorized_keys ]; then
  install -o pygg -g pygg -m 600 /fixture/authorized_keys /home/pygg/.ssh/authorized_keys
fi
exec /usr/sbin/sshd -D -e
