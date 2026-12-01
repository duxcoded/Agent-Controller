# Disposable OpenSSH host for SSH spike/integration tests. Never expose it
# beyond loopback (or a LAN you control) and never reuse its keys.
FROM alpine:3.22
RUN apk add --no-cache openssh-server tmux vim htop bash ncurses-terminfo-base \
 && adduser -D -s /bin/bash pygg \
 && mkdir -p /home/pygg/.ssh && chmod 700 /home/pygg/.ssh && chown pygg:pygg /home/pygg/.ssh
COPY sshd_config /etc/ssh/sshd_config
COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh
EXPOSE 22
ENTRYPOINT ["/entrypoint.sh"]
