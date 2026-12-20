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
# Money is never a binary float (COV15-04): parse response JSON numbers as BigDecimal, and read a number in a
# String field (quantity, price, commission...) as its plain decimal text ("187.25", not "0.18725e3").
python3 - <<'PY'
import pathlib
def patch(path, old, new):
    p = pathlib.Path(path)
    text = p.read_text()
    if new in text:
        return
    if text.count(old) != 1:
        raise SystemExit(f"post_generate: pattern not found in {path}: {old!r}")
    p.write_text(text.replace(old, new))
patch("lib/finatic_server/api_client.rb",
      "data = JSON.parse(\"[#{body}]\", :symbolize_names => true)[0]",
      "data = JSON.parse(\"[#{body}]\", :symbolize_names => true, :decimal_class => BigDecimal)[0]")
patch("lib/finatic_server/api_client.rb", "require 'json'\n", "require 'bigdecimal'\nrequire 'json'\n")
patch("lib/finatic_server/api_model_base.rb",
      "      when :String\n        value.to_s\n",
      "      when :String\n        value.is_a?(BigDecimal) ? value.to_s('F') : value.to_s\n")
PY

# config.debugging logs no bodies (COV15-08): request and response bodies carry session ids, webhook secrets
# and realtime tickets. Only the size is logged. (Headers were never logged.)
python3 - <<'PY'
import pathlib
p = pathlib.Path("lib/finatic_server/api_client.rb")
text = p.read_text()
for old, new in [
    ('config.logger.debug "HTTP response body ~BEGIN~\\n#{response.body}\\n~END~\\n"',
     'config.logger.debug "HTTP response body: #{response.body.to_s.bytesize} bytes (not logged: may hold secrets)"'),
    ('config.logger.debug "HTTP request body param ~BEGIN~\\n#{req_body}\\n~END~\\n"',
     'config.logger.debug "HTTP request body: #{req_body.to_s.bytesize} bytes (not logged: may hold secrets)"'),
]:
    if text.count(old) != 1:
        raise SystemExit(f"post_generate: pattern not found in api_client.rb: {old!r}")
    text = text.replace(old, new)
p.write_text(text)
PY
