# frozen_string_literal: true
# Hand-written (not generated).
#
# Finatic signs each delivery with HMAC-SHA256 over the exact raw request body,
# keyed with the endpoint signing secret (its UTF-8 bytes, used as-is), and
# sends "Finatic-Signature: sha256=<hex>" (mirrored as X-Finatic-Signature).
# The Finatic-Timestamp header is not signed, so the replay window is measured
# from the signed body's createdAt. Deliveries are at-least-once: deduplicate
# on eventId.

require 'json'
require 'openssl'
require 'time'

module FinaticServer
  # A webhook delivery failed verification. reason is a stable code:
  # missing_signature, invalid_signature_format, signature_mismatch,
  # invalid_payload, missing_timestamp, timestamp_outside_tolerance.
  class WebhookVerificationError < StandardError
    attr_reader :reason

    def initialize(reason, message = nil)
      @reason = reason
      super("finatic webhook: #{reason}: #{message || reason}")
    end
  end

  # A verified delivery. Field readers mirror FDXWebhookPayload; to_h is the
  # parsed body (string keys, unknown fields kept).
  class WebhookEvent
    attr_reader :raw, :sync_summary

    def initialize(body_hash, raw, sync_summary = nil)
      @body = body_hash
      @raw = raw
      @sync_summary = sync_summary
    end

    def event_id = @body['eventId']
    def event_type = @body['eventType']
    def created_at = @body['createdAt']
    def company_account_id = @body['companyAccountId']
    def environment = @body['environment']
    def account_id = @body['accountId']
    def grant_id = @body['grantId']
    def resource = @body['resource']
    def data = @body['data']
    def schema_version = @body['schemaVersion']
    def [](key) = @body[key.to_s]
    def to_h = @body

    # Whether event_type is in this SDK's generated contract.
    def known_event_type?
      Webhooks::KNOWN_EVENT_TYPES.include?(event_type)
    end
  end

  module Webhooks
    DEFAULT_TOLERANCE = 300
    SIGNATURE_HEADERS = %w[finatic-signature x-finatic-signature].freeze
    SIGNATURE_PREFIX = 'sha256='
    GROUPED_SYNC_EVENT_RESOURCES = {
      'account.orders.updated' => 'orders',
      'account.transactions.updated' => 'transactions'
    }.freeze
    REQUIRED_FIELDS = %w[companyAccountId createdAt environment eventId eventType resource].freeze
    HEX_SHA256 = /\A[0-9a-fA-F]{64}\z/

    module_function

    # Constant-time check of a "sha256=<hex>" header against
    # HMAC-SHA256(secret, raw_body). Does not check the replay window; prefer
    # verify.
    def valid_signature?(raw_body, signature_header, secret)
      sig = signature_header.to_s.strip
      return false if secret.to_s.empty? || !sig.start_with?(SIGNATURE_PREFIX)

      hex = sig.delete_prefix(SIGNATURE_PREFIX)
      return false unless hex.match?(HEX_SHA256)

      expected = OpenSSL::HMAC.hexdigest('SHA256', secret.to_s.b, raw_body.to_s.b)
      OpenSSL.fixed_length_secure_compare(expected, hex.downcase)
    end

    # Verify a delivery and return a WebhookEvent.
    #
    # raw_body: the request body exactly as received (String). headers: any
    # Hash-like (case-insensitive; Rack env keys such as HTTP_FINATIC_SIGNATURE
    # work). tolerance: replay window in seconds (nil or 0 skips it, for a
    # manual redelivery; deduplicate on eventId either way).
    #
    #   event = FinaticServer::Webhooks.verify(request.body.read, request.env, ENV.fetch('FINATIC_WEBHOOK_SECRET'))
    def verify(raw_body, headers, secret, tolerance: DEFAULT_TOLERANCE, now: nil)
      raise TypeError, 'verify needs the raw request body (String); a parsed object cannot reproduce the signed bytes' unless raw_body.is_a?(String)
      raise ArgumentError, 'verify needs the endpoint signing secret' if secret.to_s.empty?

      signature = header_value(headers, SIGNATURE_HEADERS)
      raise WebhookVerificationError.new('missing_signature', 'Finatic-Signature header is missing') if signature.nil?

      hex = signature.delete_prefix(SIGNATURE_PREFIX)
      unless signature.start_with?(SIGNATURE_PREFIX) && hex.match?(HEX_SHA256)
        raise WebhookVerificationError.new('invalid_signature_format', 'Finatic-Signature must be sha256=<hex>')
      end
      raise WebhookVerificationError.new('signature_mismatch', 'webhook signature does not match') unless valid_signature?(raw_body, signature, secret)

      body = begin
        JSON.parse(raw_body.dup.force_encoding(Encoding::UTF_8))
      rescue JSON::ParserError
        raise WebhookVerificationError.new('invalid_payload', 'webhook body is not valid JSON')
      end
      raise WebhookVerificationError.new('invalid_payload', 'webhook body must be a JSON object') unless body.is_a?(Hash)

      check_window(body, tolerance, now) if tolerance && tolerance.to_f.positive?
      validate_payload(body)
      summary = nil
      if GROUPED_SYNC_EVENT_RESOURCES.key?(body['eventType'])
        begin
          summary = decode_grouped_sync(body)
        rescue ArgumentError => e
          raise WebhookVerificationError.new('invalid_payload', "invalid grouped-sync event: #{e.message}")
        end
      end
      WebhookEvent.new(body, raw_body, summary)
    end

    # Typed sync summary (FinaticServer::FDXSyncSummaryData) of a grouped-sync
    # event (WebhookEvent or parsed Hash). Checks event type, resource scope and
    # count variant; does not authenticate the delivery. Raises ArgumentError.
    def decode_grouped_sync(event)
      body = event.is_a?(WebhookEvent) ? event.to_h : event.to_h.transform_keys(&:to_s)
      expected = GROUPED_SYNC_EVENT_RESOURCES[body['eventType']]
      raise ArgumentError, "#{body['eventType'].inspect} is not a grouped-sync event" unless expected

      resource = body['resource'].is_a?(Hash) ? body['resource'] : {}
      raise ArgumentError, 'grouped event resourceType does not match eventType' unless resource['resourceType'] == expected
      raise ArgumentError, 'grouped event resource requires accountId and grantId' if blank?(resource['accountId']) || blank?(resource['grantId'])

      data = body['data']
      raise ArgumentError, 'grouped-sync event has no data object' unless data.is_a?(Hash)

      counts = data['changeCounts'].is_a?(Hash) ? data['changeCounts'] : {}
      has_fills = counts.key?('fillsCreated')
      raise ArgumentError, 'account.orders.updated requires changeCounts.fillsCreated' if body['eventType'] == 'account.orders.updated' && !has_fills
      raise ArgumentError, 'account.transactions.updated must not include changeCounts.fillsCreated' if body['eventType'] == 'account.transactions.updated' && has_fills

      %w[batchId changeCounts completedAt origin result].each do |field|
        raise ArgumentError, "sync summary is missing #{field}" unless data.key?(field)
      end
      # Generated models expect symbol keys (as the generated client deserializes).
      FDXSyncSummaryData.build_from_hash(JSON.parse(JSON.generate(data), symbolize_names: true))
    rescue ArgumentError
      raise
    rescue StandardError => e
      raise ArgumentError, "invalid grouped-sync data: #{e.message}"
    end

    def check_window(body, tolerance, now)
      created_at = parse_instant(body['createdAt'])
      raise WebhookVerificationError.new('missing_timestamp', 'webhook body has no valid createdAt') if created_at.nil?

      current = now.nil? ? Time.now : (now.is_a?(Numeric) ? Time.at(now) : now)
      skew = (current - created_at).abs
      return if skew <= tolerance.to_f

      raise WebhookVerificationError.new('timestamp_outside_tolerance',
                                         format('webhook createdAt is %<skew>.0fs from now (tolerance %<tol>ss)', skew: skew, tol: tolerance))
    end

    def validate_payload(body)
      missing = REQUIRED_FIELDS.reject { |f| body.key?(f) }
      resource = body['resource']
      missing << 'resource.resourceId/resourceType' if resource.is_a?(Hash) && !(resource.key?('resourceId') && resource.key?('resourceType'))
      missing << 'resource (object)' if body.key?('resource') && !resource.is_a?(Hash)
      return if missing.empty?

      raise WebhookVerificationError.new('invalid_payload',
                                         "signature is valid but the body does not match FDXWebhookPayload (missing #{missing.join(', ')})")
    end

    def parse_instant(value)
      return nil unless value.is_a?(String) && !value.empty?

      text = value.strip
      text += 'Z' unless text.match?(/(Z|z|[+-]\d{2}:?\d{2})\z/)
      Time.iso8601(text)
    rescue ArgumentError
      nil
    end

    def header_value(headers, names)
      return nil if headers.nil?

      normalized = {}
      headers.each do |key, value|
        name = key.to_s.downcase.tr('_', '-').delete_prefix('http-')
        value = value.first if value.is_a?(Array)
        normalized[name] ||= value
      end
      names.each do |name|
        value = normalized[name]
        return value.to_s.strip unless value.nil? || value.to_s.strip.empty?
      end
      nil
    end

    def blank?(value)
      value.nil? || value.to_s.empty?
    end
  end
end
