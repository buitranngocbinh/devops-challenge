#!/usr/bin/env bash
set -euo pipefail
cd /opt/backend
npm ci --omit=dev
