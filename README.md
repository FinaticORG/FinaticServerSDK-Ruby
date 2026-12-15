# Finatic Server SDK (Ruby)

Ruby SDK for embedding Finatic in **your backend**. Keep the company API key on
the server. Mint a 90-second one-time token for a Client SDK (browser or
mobile), or start a session and redirect to Connect.

## Install

```ruby
# Gemfile
gem 'finatic_server'
```

Requires Ruby 3.1 or newer. Runtime dependencies: `faraday` 2.x,
`faraday-multipart`, `marcel`.

## Quick start

```ruby
require 'finatic_server'

client = FinaticServer::Client.new(api_key: ENV.fetch('FINATIC_API_KEY'), environment: 'sandbox')

# Client SDK (browser/mobile): 90-second token. Never send the API key to a device.
token = client.get_token

# Redirect flow: start a session first (portal_url requires it).
client.start_session
portal_url = client.portal_url(mode: 'dark')

# After account.grant.created, start a session for that portal user, then read.
session = client.start_session(user_id: 'user-from-connect-onSuccess')
raise "session is #{session.status}" unless session.authenticated?

accounts = client.accounts_api.list_accounts.success.data
client.each_position(account_id) { |position| puts position.security_id }
```

Runnable versions: [`examples/quickstart.rb`](examples/quickstart.rb) and
[`examples/webhook.ru`](examples/webhook.ru).

The environment is inferred from the key: `fntc_sandbox_` keys use Finatic
synthetic data (`sandbox`), everything else is `live`. The `environment:` option
or `FINATIC_API_ENVIRONMENT` overrides this. Broker paper/sim accounts stay `live`.

## Auth model

| Credential | Where it lives | Used for |
|------------|----------------|----------|
| Company API key (`x-api-key`) | Your backend only | `get_token`, `start_session`, company session routes |
| One-time token | Handed to a Client SDK, 90-second TTL | `POST /api/v1/session/start` |
| Session id (`x-session-id`) | Held by the client after `start_session` | Account-scoped reads and orders |

`start_session` returns a `FinaticServer::Session` that reports
`authenticated?` separately from success: account reads need an `active`
session that carries the server-authoritative user id. It also exposes
`status`, `provided_user_id_rejected` and
`portal_connection_management_pending`.

Every generated operation is available on the `*_api` readers
(`accounts_api`, `account_grants_api`, `session_api`, `sessions_api`,
`webhooks_api`, `user_lifecycle_api`, `integrations_api`). They share the
client's configuration, so they authenticate with the current session and
carry the SDK header, environment and retry policy.

## Trading

Fetch the broker schema, then send an idempotent command. The order is a plain
Hash: provider-specific fields are sent unchanged inside `{"order": ...}`.

```ruby
schema = client.accounts_api.get_order_schemas(account_id, 'place')
result = client.place_order(account_id,
                            { symbol: 'AAPL', quantity: 1, side: 'BUY', type: 'MARKET' },
                            idempotency_key: 'partner-order-123')
client.modify_order(account_id, order_id, { limitPrice: '190.10' }, idempotency_key: 'partner-mod-1')
client.cancel_order(account_id, order_id, idempotency_key: 'partner-cancel-1')
```

`idempotency_key:` is required, which also makes order commands safe to retry.
`broker:` is an optional broker id hint. With the generated API, pass
`FinaticServer::AccountOrderCommandRequest.new(order: { ... })`.

## Embed Connect

Connect is the hosted flow at `finatic.dev/connect`. `portal_url` returns the
URL for the current session. Options: `theme:` (preset name, or a Hash for a
custom theme), `brokers:`, `kind:` (`broker`/`exchange`), `asset_classes:`,
`capabilities:`, `stage:`, `email:`, `mode:`. Treat the full URL as secret.
Wait for the `account.grant.created` webhook (or poll accounts on an active
session) before account-scoped reads.

## Verify webhook deliveries

Every delivery carries `Finatic-Signature: sha256=<hex>` (also sent as
`X-Finatic-Signature`): HMAC-SHA256 of the exact raw request body, keyed with
your endpoint's signing secret as given (its UTF-8 bytes; do not hex-decode
it). `FinaticServer::Webhooks.verify` checks it in constant time, checks the
signed `createdAt` against a replay window (default 300 seconds), and returns
a `FinaticServer::WebhookEvent`:

```ruby
begin
  event = FinaticServer::Webhooks.verify(request.body.read, request.env, ENV.fetch('FINATIC_WEBHOOK_SECRET'))
rescue FinaticServer::WebhookVerificationError => e
  return [400, {}, [e.reason]] # e.g. signature_mismatch
end
return [200, {}, ['duplicate']] if already_processed?(event.event_id)
puts event.event_type, event.event_id
```

- Pass the raw body string, never a parsed Hash: re-serializing cannot
  reproduce the signed bytes. Headers may be any Hash (case-insensitive) or a
  Rack env (`HTTP_FINATIC_SIGNATURE`).
- **Deduplicate on `eventId`.** Delivery is at-least-once: retries and
  redeliveries send the same `eventId` and `createdAt`.
- **Replay window.** The `Finatic-Timestamp` header is not signed, so the
  window is measured from the signed body's `createdAt`. Pass
  `tolerance: nil` (or `0`) for a manual redelivery of an old event and rely
  on `eventId` deduplication.
- Failure reasons are stable: `missing_signature`, `invalid_signature_format`,
  `signature_mismatch`, `invalid_payload`, `missing_timestamp`,
  `timestamp_outside_tolerance`.
- An `eventType` newer than this SDK is accepted (`event.known_event_type?`
  is then false); unknown fields stay in `event.to_h`. Grouped-sync events
  (`account.orders.updated`, `account.transactions.updated`) carry the decoded
  `FinaticServer::FDXSyncSummaryData` in `event.sync_summary`;
  `Webhooks.decode_grouped_sync` decodes an already-parsed payload.

The tests verify deliveries signed by the Finatic webhook sender
(`tests/fixtures/webhook-signature-fixtures.json`, shared with the Python and
Node SDKs).

## Errors and retries

The helper methods raise `FinaticServer::FinaticAPIError` (`status`, `code`,
`message`, `trace_id`, `details`) for API error envelopes and non-2xx
responses; generated calls raise `FinaticServer::ApiError` with the raw body.

Requests are retried on 429/502/503/504 and connection errors: GET/HEAD/OPTIONS
always, writes only when they carry an `Idempotency-Key`. Writes without one
are never retried. Backoff is exponential with full jitter (0.5 s base, 8 s
cap) and `Retry-After` is honored up to 60 seconds; a longer `Retry-After`
returns the response. Configure with `max_retries:` or `FINATIC_MAX_RETRIES`
(default 3; `0` disables). The policy is a Faraday middleware
(`FinaticServer::RetryMiddleware`); pass a block to `Client.new` to customize
the `FinaticServer::Configuration` (adapter, logging, timeouts).

## Pagination

```ruby
client.each_order('acct_123') { |order| puts order.order_id }
fills = client.each_order_fill('acct_123', 'ord_456').to_a # Enumerator without a block
```

`each_order`, `each_position`, `each_balance`, `each_transaction` and
`each_account_resource` follow `meta.next_page_token`; `each_order_fill`
follows `meta.next_offset`. Iteration stops on a repeated token or a
non-advancing offset.

## SDK identification

Each request sends `X-Finatic-SDK: finatic_server/<version>` so Finatic can
tell which SDK versions are in use. It carries no user data.

## Package layout

| Path | Role |
|------|------|
| `lib/finatic_server/{client,retry_middleware,portal,webhooks,errors,sdk,sdk_info}.rb` | Hand-written client, retries, iterators, webhook verification |
| `lib/finatic_server/{api,models}/`, `api_client.rb`, `configuration.rb` | Generated from the FinaticAPI OpenAPI contract (openapi-generator 7.18.0) |
| `spec/` | Pinned FinaticAPI artifact (+ sha256 provenance) and the curated server spec |
| `tests/` | RSpec suite and the shared webhook fixtures |
| `scripts/` | `generate.sh`, `check_drift.sh`, `pull_spec.sh`, release helpers |

## Common commands

| Task | Command |
|------|---------|
| Test | `bundle exec rspec` |
| Regenerate | `scripts/generate.sh` (needs Docker) |
| Drift check | `scripts/check_drift.sh` |
| Smoke vs mock | `mock/run.sh server && bundle exec ruby examples/smoke.rb` |

## Documentation

- Quick start: https://finatic.dev/docs/quick-start/quick-start
- Embed Connect: https://finatic.dev/docs/quick-start/account-grants
- API reference: https://finatic.dev/docs/api-reference
- OpenAPI: https://finatic.dev/openapi.json
- Python SDK: https://github.com/FinaticORG/FinaticServerSDK-Python
- Node SDK: https://github.com/FinaticORG/FinaticServerSDK-Node

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE).
The license covers this SDK only; use of the Finatic API and service is subject
to Finatic's terms of service.
