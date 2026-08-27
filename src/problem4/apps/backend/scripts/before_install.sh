#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/backend
# Keep previous revision for a manual rollback if CodeDeploy auto-rollback is not enough.
if [ -d /opt/backend ] && [ "$(ls -A /opt/backend 2>/dev/null || true)" ]; then
  rm -rf /opt/backend.previous
  cp -a /opt/backend /opt/backend.previous || true
fi
