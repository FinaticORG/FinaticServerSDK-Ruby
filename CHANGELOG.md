# Changelog

## Unreleased

- **Fix (orders):** `place_order`/`modify_order` write money fields as exact JSON number literals: a `BigDecimal` becomes its plain digits (not `"0.1e1"`) and a `Float` its shortest decimal text (`187.25`); integers pass untouched. Pass `BigDecimal` or a decimal string, never float arithmetic. The shared `decimal.json` conformance vectors now run through REST models, webhooks, realtime events and the order body; REST, webhook and realtime reads were already exact (`BigDecimal`/decimal-string, #51/#53) (COV15-04).
- **Feature (decimals, COV15-04):** order amounts are written as exact JSON number literals (`"price":0.1`), not quoted strings, as the order schema types them. A decimal `String` or `BigDecimal` under a decimal field name keeps its digits, and every `Float` in an order (nested legs included) is sent as its shortest round-trip digits in plain notation (`0.1` -> `0.1`, `1e-7` -> `0.0000001`, `5.0` -> `5`); `NaN`/`Infinity` raise `ArgumentError`. The decimal field names are generated from the shared `decimal.json` (`lib/finatic_server/decimal_fields.rb`, `scripts/gen_decimal_fields.py`). Not breaking.
- **Fix (realtime):** event numbers with a fraction are parsed as `BigDecimal` (like webhooks) instead of `Float`, so a quantity or balance with many digits is not rounded.
- **Security:** `inspect`/`to_s`/`pp` of `Client`, `Configuration` and `Session` never print the API key or session id. `config.debugging` no longer logs request or response bodies (they carry session ids, webhook secrets and realtime tickets); it logs their size. An invalid portal URL error no longer quotes the URL. `FinaticAPIError` messages no longer include response headers or the whole body; a non-JSON body is cut to 500 characters (the full body stays in `details['body']`).
- **Fix (orders):** README, doc comments and specs use the wire fields `orderQty`, `action`, `price` and `stopPrice` (the modify example used `limitPrice`). A known `assetType`, including the uppercase read-model names (`EQUITY`, `OPTION`), is sent as the lowercase wire value.
- **BREAKING (pagination):** when `has_more` is true but the cursor is missing, repeats any earlier page (including A-B-A loops) or the offset does not advance, pagination raises `FinaticServer::PaginationError` (a `FinaticAPIError` with `code` `PAGINATION_STALLED`) instead of stopping silently with a truncated list. A single-object `data` is one row, not split into pairs.
- **Fix (realtime):** events without an `eventId` are no longer dropped as duplicates. The event handler runs outside the client lock, so a slow handler no longer stalls pings, subscribe or close. The TLS handshake is bounded by the connect timeout.
- **Feature:** every request sends an `X-Request-Id` (one per call, kept across retries), like the Node SDK.
- **Feature (webhooks):** signature v2. `Finatic-Signature-Timestamp` + `Finatic-Signature-V2` sign `<send time>.<body>`; the replay window is measured on the signed send time (not the body `createdAt`), so late deliveries verify. v1-only deliveries still verify (no freshness check). Verification accepts several secrets for rotation.
- **BREAKING (webhooks):** the summary events `account.orders.updated` and `account.transactions.updated` are no longer in the event catalog; use the per-item `order.*` / `account.transaction.created` events. `account.risk.updated` is now in the catalog.
- **Fix (models):** money and open-enum fields of orders, fills and positions (`quantity`, `price`, `commission`, ...) are plain strings instead of `Float`/`String` unions, so an integer quantity no longer reads as nil. JSON numbers are parsed as `BigDecimal` and written as their exact decimal text, never through binary float. Webhook bodies are parsed the same way.
- **BREAKING (models):** number fields are `String` instead of `Float`; the gem now depends on `bigdecimal`.
- **Fix (webhooks):** `verify` no longer rejects a validly signed delivery whose data shape is unknown. **BREAKING:** grouped-sync summaries are gone from the API: `decode_grouped_sync`, `GROUPED_SYNC_EVENT_RESOURCES` and `event.sync_summary` are removed. Signature verification is unchanged.
- **Spec:** regenerated from FinaticAPI develop: adds `create_connect_link`, `rotate_webhook_secret`, `resume_webhook_subscription`, `list_webhook_redeliveries`, `create_webhook_redelivery`, `get_webhook_redelivery`. **BREAKING:** removes `CompanyApi` (mt-ingest-host) and `each_account_resource`, both removed from the API. List `meta` is the typed `PageMeta`.

## 0.4.1

### Fixes

- **sdk:** field from details.errors[].loc, correct order sample, realtime socket detects drops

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
