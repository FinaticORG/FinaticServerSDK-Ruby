# Changelog

## Unreleased

### Fixes

- **errors:** `field` is also read from `error.details.errors[0].loc`
- **docs:** order samples use the API's camelCase order body
- **realtime:** default socket detects abnormal drops and dead connections

## 0.4.0

### Features

- **sdk:** helper-layer parity (typed error field, generic paginate, realtime beta, idempotency key)

## 0.3.0

### Features

- **spec:** regenerate from FinaticAPI 3c69819a995e

### Fixes

- **generate:** escape apostrophes in generated Ruby string defaults

## 0.2.0

### Features

- **spec:** regenerate from FinaticAPI 6e52f604; infer environment from key prefix

### Fixes

- **ci:** remove unconditional dependency auto-enable (#9)
- **ci:** stage release and spec-sync changes with plain git add -A

## 0.1.0

First release of the Ruby server SDK, at parity with the Python and Node server
SDKs. Licensed under the Apache License, Version 2.0.

### Features

- Generated client for the curated FinaticAPI server surface (38 operations:
  sessions, accounts, orders, fills, positions, balances, transactions, account
  grants, integrations, user lifecycle, webhook subscriptions) from
  FinaticORG/FinaticAPI@fd1d64a with openapi-generator 7.18.0 (faraday).
- `FinaticServer::Client` with `get_token`, `start_session` (reports
  `authenticated?`, `status`, `provided_user_id_rejected`,
  `portal_connection_management_pending`), `portal_url` with Connect options,
  and `*_api` readers for every generated operation.
- `FinaticServer::Webhooks.verify`: HMAC-SHA256 over the raw body
  (`Finatic-Signature` / `X-Finatic-Signature: sha256=<hex>`, Rack env keys
  accepted), constant-time compare, replay window on the signed `createdAt`
  (300 s default), stable failure reasons, grouped-sync summaries decoded into
  `sync_summary`, newer event types accepted. Verified against the
  sender-signed fixtures shared with the Python and Node SDKs.
- `FinaticServer::RetryMiddleware`: retries idempotent requests (GET/HEAD/
  OPTIONS, writes with an `Idempotency-Key`) on 429/502/503/504 and connection
  errors, full-jitter backoff, `Retry-After` honored up to 60 s.
  `max_retries:` / `FINATIC_MAX_RETRIES`.
- `place_order`, `modify_order`, `cancel_order` with a required
  `idempotency_key:`. Order bodies are plain Hashes, so provider-specific
  fields reach the API unchanged.
- Enumerator pagination: `each_order`, `each_position`, `each_balance`,
  `each_transaction`, `each_account_resource` (page tokens) and
  `each_order_fill` (offsets).
- `X-Finatic-SDK: finatic_server/<version>` on every request.
