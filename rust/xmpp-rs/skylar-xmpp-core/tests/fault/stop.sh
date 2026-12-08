#!/usr/bin/env bash
# Stops and removes the throwaway fault-test ejabberd, its network and the
# generated account passwords. Touches nothing else.
set -euo pipefail
cd "$(dirname "$0")"
docker compose down --volumes --remove-orphans
rm -rf .state
