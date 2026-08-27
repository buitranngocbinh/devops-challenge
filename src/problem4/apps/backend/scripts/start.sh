#!/usr/bin/env bash
set -euo pipefail
systemctl daemon-reload
systemctl enable backend
systemctl start backend
