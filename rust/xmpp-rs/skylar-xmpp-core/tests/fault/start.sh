#!/usr/bin/env bash
# Starts the throwaway fault-test ejabberd and creates two accounts with
# random passwords. The passwords go only into .state/accounts (git-ignored,
# mode 600), which the fault tests read; they are never printed.
set -euo pipefail
cd "$(dirname "$0")"

CONTAINER=skylar-xmpp-fault-ejabberd
STATE_DIR=.state
STATE=$STATE_DIR/accounts

docker compose up -d --wait 2>/dev/null || docker compose up -d

echo "waiting for ejabberd..."
for _ in $(seq 1 60); do
    if docker exec "$CONTAINER" ejabberdctl status >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
docker exec "$CONTAINER" ejabberdctl status >/dev/null

mkdir -p "$STATE_DIR"
umask 077
: >"$STATE.tmp"
for user in fault-a fault-b; do
    password=$(openssl rand -hex 16)
    docker exec "$CONTAINER" ejabberdctl unregister "$user" localhost >/dev/null 2>&1 || true
    docker exec "$CONTAINER" ejabberdctl register "$user" localhost "$password" >/dev/null
    var=$(echo "$user" | tr 'a-z-' 'A-Z_')
    printf '%s_JID=%s@localhost\n%s_PASSWORD=%s\n' "$var" "$user" "$var" "$password" >>"$STATE.tmp"
done
printf 'HOST=127.0.0.1\nPORT=15222\nCONTAINER=%s\n' "$CONTAINER" >>"$STATE.tmp"
mv "$STATE.tmp" "$STATE"
echo "fault ejabberd ready on 127.0.0.1:15222 (accounts fault-a, fault-b; state in $(pwd)/$STATE)"
