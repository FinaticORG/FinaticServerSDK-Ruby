# frozen_string_literal: true

# Webhook receiver (Rack): verify signature + replay window, dedupe on eventId.
#
#   FINATIC_WEBHOOK_SECRET=... rackup -Ilib examples/webhook.ru
require 'finatic_server'
require 'set'

SEEN = Set.new # use a durable store in production

run lambda { |env|
  request = Rack::Request.new(env)
  next [404, {}, ['not found']] unless request.post? && request.path == '/webhooks/finatic'

  begin
    event = FinaticServer::Webhooks.verify(request.body.read, env, ENV.fetch('FINATIC_WEBHOOK_SECRET'))
  rescue FinaticServer::WebhookVerificationError => e
    next [400, {}, [e.reason]]
  end
  next [200, {}, ['duplicate']] unless SEEN.add?(event.event_id)

  warn "#{event.event_type} #{event.event_id}"
  warn "  batch #{event.sync_summary.batch_id} -> #{event.sync_summary.result.resource_url}" if event.sync_summary
  [200, {}, ['ok']]
}
