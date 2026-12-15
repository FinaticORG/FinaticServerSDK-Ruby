#!/usr/bin/env bash
# Write the webhook event-type table and load the hand-written layer from the
# generated entry point (deterministic, so the drift check still holds).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
python3 scripts/gen_webhook_event_types.py
printf "\n# Hand-written client, retries, pagination, webhooks (not generated).\nrequire 'finatic_server/sdk'\n" >> lib/finatic_server.rb
# The ruby generator emits spec defaults as single-quoted strings without escaping; an apostrophe in a default
# (e.g. "broker's position") is a syntax error. Escape inner apostrophes on `self.<field> = '<default>'` lines.
python3 - <<'PY'
import pathlib, re
pat = re.compile(r"^(\s*self\.[A-Za-z0-9_]+ = ')(.*)('\s*)$")
for path in pathlib.Path("lib/finatic_server/models").glob("*.rb"):
    out, changed = [], False
    for line in path.read_text().split("\n"):
        m = pat.match(line)
        if m and re.search(r"(?<!\\)'", m.group(2)):
            line = m.group(1) + re.sub(r"(?<!\\)'", r"\\'", m.group(2)) + m.group(3)
            changed = True
        out.append(line)
    if changed:
        path.write_text("\n".join(out))
PY
