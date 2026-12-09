#!/usr/bin/env bash
set -euo pipefail

if [[ ! -f ../node/entrypoint.sh ]]; then
  echo "error: ../node/entrypoint.sh is missing; run this script from node-repo/" >&2
  exit 1
fi

cp ../node/entrypoint.sh ./entrypoint.sh
cp ../node/sync-wildcard-cert.sh ./sync-wildcard-cert.sh

sha256sum entrypoint.sh sync-wildcard-cert.sh
echo "Review Dockerfile and docker-compose.yml for drift."
