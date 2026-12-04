#!/usr/bin/env bash
# Pull latest main and rebuild/restart the self-hosted stack. See docs/self-hosting.md.
set -euo pipefail

cd "$(dirname "$0")/.."
git pull --ff-only
docker compose --profile tunnel up -d --build
docker image prune -f
docker compose ps
