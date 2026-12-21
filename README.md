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
`faraday-multipart`, `marcel`. Realtime additionally needs the optional
`websocket-client-simple` gem.

## Create a client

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

## Sandbox vs live

The environment is inferred from the key: `fntc_sandbox_` keys use Finatic
synthetic data (`sandbox`), everything else is `live`. The `environment:` option
or `FINATIC_API_ENVIRONMENT` overrides this. Broker paper/sim accounts stay `live`.

```ruby
client = FinaticServer::Client.new(api_key: key)            # fntc_sandbox_... => sandbox, else live
client.environment                                          # => "sandbox" or "live"
FinaticServer::Client.new(api_key: key, environment: 'live') # explicit option wins
```

Precedence: `environment:` option, then `FINATIC_API_ENVIRONMENT`, then the key
prefix, then `live`. Every request carries `X-Finatic-Environment`.
Other options: `base_url:`, `max_retries:`, `timeout:` (seconds), and a block
that receives the `FinaticServer::Configuration` (Faraday adapter, logging).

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

## Place an order (idempotency key)

Fetch the broker schema, then send an idempotent command. The order is a plain
Hash with the wire field names (`symbol`, `assetType`, `orderType`, `action`,
`orderQty`, `price`, `stopPrice`, `timeInForce`); provider-specific fields are
sent unchanged inside `{"order": ...}`. Send prices and quantities as decimal
strings (`'190.50'`) or `BigDecimal('190.50')` so they stay exact; build sums with `BigDecimal`, not float arithmetic; a `Float` is still accepted and sent as its shortest round-trip digits; amounts are written as exact JSON numbers, never quoted text
(`0.1 + 0.2`). Responses give money back as strings or `BigDecimal`, never `Float`. A known `assetType`, including the uppercase
read-model names (`EQUITY`, `OPTION`), is sent as the lowercase wire value.

```ruby
schema = client.accounts_api.get_order_schemas(account_id, 'place')
key = FinaticServer.new_idempotency_key # keep it with your order record so a retry reuses it
result = client.place_order(account_id,
                            { symbol: 'AAPL', assetType: 'equity', orderType: 'limit', action: 'buy', orderQty: '1',
                              price: '190.50', timeInForce: 'day' },
                            idempotency_key: key)
# Modify sends only the changed fields, with their wire names: orderQty, price, stopPrice, timeInForce.
client.modify_order(account_id, order_id, { price: '190.10', orderQty: '2' }, idempotency_key: FinaticServer.new_idempotency_key)
client.cancel_order(account_id, order_id, idempotency_key: FinaticServer.new_idempotency_key)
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

## Verify a webhook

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
- **Signing (v2) and replay window.** Each delivery carries a signed send-time
  timestamp: `Finatic-Signature-Timestamp` (Unix seconds of this attempt) and
  `Finatic-Signature-V2: v2=<hex>`, an HMAC-SHA256 of `"<timestamp>.<raw body>"`.
  The window (default 300 s, `tolerance:`) is checked against that signed send
  time, never against the event time, so a late or backlog delivery that is
  retried is still accepted. Pass `tolerance: nil` (or `0`) to skip it. The
  legacy `Finatic-Signature: sha256=<hex>` header is still sent and is verified
  when a delivery has no v2 headers (no window applies then). A delivery with
  only one of the two v2 headers is rejected.
- **Secret rotation.** `secret` may be an Array: `Webhooks.verify(body, headers, [new_secret, old_secret])`.
  A delivery is accepted if any listed secret matches any signature entry
  (during a rotation Finatic sends one entry per active secret).
- Failure reasons are stable: `missing_signature`, `invalid_signature_format`,
  `signature_mismatch`, `invalid_payload`, `timestamp_outside_tolerance`.
- An `eventType` newer than this SDK is accepted (`event.known_event_type?`
  is then false); unknown fields stay in `event.to_h`, and `event.data` is the
  body data whatever its shape.
  Summary events (`account.orders.updated`, `account.transactions.updated`) no longer exist: use the per-item `order.*` and `account.transaction.created` events, and `account.sync.succeeded` for the first sync.

The tests verify deliveries signed by the Finatic webhook sender
(`tests/fixtures/webhook-signature-fixtures.json`, shared byte-for-byte with all
server SDKs).

## Errors and retries

The helper methods raise `FinaticServer::FinaticAPIError` (`status`, `code`,
`message`, `field`, `trace_id`, `details`, `category`, `retry_after`) for API
error envelopes and non-2xx responses, including network failures and
non-JSON bodies (then `code` is nil); `field` names the offending request
field when the API reports one. Generated calls raise
`FinaticServer::ApiError` with the raw body; convert one with
`FinaticServer::FinaticAPIError.from_api_error(e)`.

Requests are retried on 429/502/503/504 and connection errors: GET/HEAD/OPTIONS
always, writes only when they carry an `Idempotency-Key`. Writes without one
are never retried. Backoff is exponential with full jitter (0.5 s base, 8 s
cap) and `Retry-After` is honored up to 60 seconds; a longer `Retry-After`
returns the response. Configure with `max_retries:` or `FINATIC_MAX_RETRIES`
(default 3; `0` disables). The policy is a Faraday middleware
(`FinaticServer::RetryMiddleware`); pass a block to `Client.new` to customize
the `FinaticServer::Configuration` (adapter, logging, timeouts).

## Paginate

```ruby
client.each_order('acct_123') { |order| puts order.order_id }
fills = client.each_order_fill('acct_123', 'ord_456').to_a # Enumerator without a block

# Any generated list call, present or future: fetch ONE page per block call.
client.paginate(limit: 100) { |opts| client.accounts_api.list_orders('acct_123', opts) }
      .lazy.select { |o| o.status == 'filled' }.first(10)
```

`client.paginate(mode: :token | :offset, limit:) { |opts| ... }` returns a lazy
`Enumerator`: pages are fetched as you consume it. The block passes `opts`
(`:limit` and `:page_token`, or `:offset`) to the generated call and returns
its envelope. Token mode follows `meta.next_page_token`, offset mode follows
`meta.next_offset`; iteration stops when `has_more` is false, on a repeated
token or a non-advancing offset, and an error page raises `FinaticAPIError`.
`each_order`, `each_position`, `each_balance`, `each_transaction` and
`each_order_fill` are built on it.

## Realtime (beta)

Realtime is rolling out and may not be enabled on every environment yet. Use
it for live screens; keep webhooks for your backend and REST for the first load
and for recovery after a resume gap. It needs a started session (the ticket
route is session-scoped) and the optional gem `websocket-client-simple`
(`gem 'websocket-client-simple'` in your Gemfile); without it, the error
reports `no_websocket`.

```ruby
client.start_session(user_id: user_id)
rt = client.realtime
rt.on_status_change { |status, error| puts "realtime #{status} #{error&.message}" }
rt.on_error { |error| warn "#{error.code}: #{error.message}" }
rt.on_resume_gap { |gap| reload_state_through_rest }
sub = rt.subscribe(events: ['order.created'], accounts: [account_id]) do |message|
  puts "#{message.sequence} #{message.event['eventType']}"
end
sub.unsubscribe # the socket closes with the last subscription; rt.close also works
```

A ticket is fetched on every connect; the client pings every 30 seconds (or the
server's `heartbeatSeconds`), reconnects after two missed pongs with full-jitter
backoff (0.5 s to 30 s), resumes from the last sequence, and drops duplicate
events per subscription. A close of 4400/4403 or a ticket answer of
400/401/403/404/422 ends in the `:error` status. `status` is one of `:idle`,
`:connecting`, `:open`, `:reconnecting`, `:closed`, `:error`. Pass
`socket_factory:` to supply another websocket library.

The default socket uses the `websocket` protocol gem that comes with
`websocket-client-simple`; it reports a dropped connection (close code 1006) and
peer close codes, so reconnects work as described above.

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
| `scripts/` | `generate.sh`, `tooling.sh` (shared sdk-tooling: curate, drift, pull, version, changelog) |

## Hand-written vs generated files

| Kind | Files |
|------|-------|
| Hand-written (edit these) | `lib/finatic_server/`: `client`, `sdk`, `sdk_info`, `retry_middleware`, `pagination`, `portal`, `realtime`, `webhooks`, `webhook_event_types`, `errors`, `redaction`, `decimal_fields`; plus `lib/finatic_server.rb` and `version.rb` (hand-maintained entry points) |
| Generated from the FinaticAPI OpenAPI contract (do not edit; regenerate with `scripts/generate.sh`) | `lib/finatic_server/{api,models}/**`, `api_client.rb`, `api_error.rb`, `api_model_base.rb`, `configuration.rb` |
| Pinned spec | `spec/` (artifact, provenance, curated server spec) |

`.gitattributes` marks the generated paths `linguist-generated`, so GitHub collapses them in diffs and leaves them out of language statistics. Keep it in step with this table when generated paths change.

## Common commands

| Task | Command |
|------|---------|
| Test | `bundle exec rspec` (SimpleCov gate on hand-written code: 96% line, 80% branch; report in `coverage/`) |
| Regenerate | `scripts/generate.sh` (needs Docker) |
| Drift check | `scripts/tooling.sh check_drift` |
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
