#!/usr/bin/env bash
# Write the webhook event-type table and load the hand-written layer from the
# generated entry point (deterministic, so the drift check still holds).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
python3 scripts/gen_webhook_event_types.py
printf "\n# Hand-written client, retries, pagination, webhooks (not generated).\nrequire 'finatic_server/sdk'\n" >> lib/finatic_server.rb
