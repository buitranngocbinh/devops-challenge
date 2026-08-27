#!/usr/bin/env bash
set -euo pipefail
for i in $(seq 1 20); do
  if curl -fsS http://127.0.0.1:8080/health >/dev/null; then
    exit 0
  fi
  sleep 2
done
echo "health check failed" >&2
exit 1
