# frozen_string_literal: true
# Hand-written (not generated).
#
# Finatic signs each delivery two ways (both mirrored as X-Finatic-*):
#   v1  Finatic-Signature: sha256=<hex>  = HMAC-SHA256(secret, raw_body)
#   v2  Finatic-Signature-Timestamp: <unix seconds of the SEND attempt>
#       Finatic-Signature-V2: v2=<hex>   = HMAC-SHA256(secret, "<ts>.<raw_body>")
# The secret is used as its UTF-8 bytes, as-is. During a secret rotation the
# headers may carry several comma-separated entries (one per active secret).
# The replay window is measured against the signed send time (v2) only, never
# against the event time in the body. Deliveries are at-least-once: deduplicate
# on eventId.

require 'bigdecimal'
require 'json'
require 'openssl'
require 'time'

module FinaticServer
  # A webhook delivery failed verification. reason is a stable code:
  # missing_signature, invalid_signature_format, signature_mismatch,
  # invalid_payload, timestamp_outside_tolerance (missing_timestamp is kept for
  # compatibility and no longer raised).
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
    attr_reader :raw

    def initialize(body_hash, raw)
      @body = body_hash
      @raw = raw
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
    TIMESTAMP_HEADERS = %w[finatic-signature-timestamp x-finatic-signature-timestamp].freeze
    SIGNATURE_V2_HEADERS = %w[finatic-signature-v2 x-finatic-signature-v2].freeze
    SIGNATURE_V2_PREFIX = 'v2='
    TIMESTAMP_FORMAT = /\A[0-9]{1,12}\z/
    REQUIRED_FIELDS = %w[companyAccountId createdAt environment eventId eventType resource].freeze
    HEX_SHA256 = /\A[0-9a-fA-F]{64}\z/

    module_function

    # Constant-time check of a "sha256=<hex>" header (comma-separated list
    # allowed) against HMAC-SHA256(secret, raw_body). secret may be a String or
    # an Array of Strings (rotation overlap). Does not check the replay window;
    # prefer verify.
    def valid_signature?(raw_body, signature_header, secret)
      entries = signature_entries(signature_header, SIGNATURE_PREFIX)
      return false if entries.nil?

      any_match?(secrets_list(secret), entries) { |s| hmac_hex(s, raw_body.to_s) }
    end

    # Verify a delivery and return a WebhookEvent.
    #
    # raw_body: the request body exactly as received (String). headers: any
    # Hash-like (case-insensitive; Rack env keys such as HTTP_FINATIC_SIGNATURE
    # work). secret: the endpoint signing secret, or an Array of secrets while a
    # rotation overlaps. tolerance: replay window in seconds, checked against the
    # signed send-time header (nil or 0 skips it; deduplicate on eventId either
    # way). Deliveries that carry only the legacy v1 signature have no trusted
    # send time, so no window is applied to them.
    #
    #   event = FinaticServer::Webhooks.verify(request.body.read, request.env, ENV.fetch('FINATIC_WEBHOOK_SECRET'))
    def verify(raw_body, headers, secret, tolerance: DEFAULT_TOLERANCE, now: nil)
      raise TypeError, 'verify needs the raw request body (String); a parsed object cannot reproduce the signed bytes' unless raw_body.is_a?(String)

      secrets = secrets_list(secret)
      raise ArgumentError, 'verify needs the endpoint signing secret' if secrets.empty?

      timestamp = header_value(headers, TIMESTAMP_HEADERS)
      v2_header = header_value(headers, SIGNATURE_V2_HEADERS)
      if timestamp.nil? && v2_header.nil?
        verify_v1(raw_body, headers, secrets)
      else
        verify_v2(raw_body, timestamp, v2_header, secrets, tolerance, now)
      end

      body = begin
        JSON.parse(raw_body.dup.force_encoding(Encoding::UTF_8), decimal_class: BigDecimal)
      rescue JSON::ParserError
        raise WebhookVerificationError.new('invalid_payload', 'webhook body is not valid JSON')
      end
      raise WebhookVerificationError.new('invalid_payload', 'webhook body must be a JSON object') unless body.is_a?(Hash)

      validate_payload(body)
      WebhookEvent.new(body, raw_body)
    end

    def verify_v1(raw_body, headers, secrets)
      signature = header_value(headers, SIGNATURE_HEADERS)
      raise WebhookVerificationError.new('missing_signature', 'Finatic-Signature header is missing') if signature.nil?

      entries = signature_entries(signature, SIGNATURE_PREFIX)
      raise WebhookVerificationError.new('invalid_signature_format', 'Finatic-Signature must be sha256=<hex>') if entries.nil?
      return if any_match?(secrets, entries) { |s| hmac_hex(s, raw_body) }

      raise WebhookVerificationError.new('signature_mismatch', 'webhook signature does not match')
    end

    def verify_v2(raw_body, timestamp, v2_header, secrets, tolerance, now)
      if timestamp.nil? || v2_header.nil? || !timestamp.match?(TIMESTAMP_FORMAT)
        raise WebhookVerificationError.new('invalid_signature_format',
                                           'Finatic-Signature-Timestamp and Finatic-Signature-V2 must both be present; timestamp is Unix seconds')
      end
      entries = signature_entries(v2_header, SIGNATURE_V2_PREFIX)
      raise WebhookVerificationError.new('invalid_signature_format', 'Finatic-Signature-V2 must be v2=<hex>') if entries.nil?

      signed_prefix = "#{timestamp}.".b
      unless any_match?(secrets, entries) { |s| hmac_hex(s, signed_prefix + raw_body.b) }
        raise WebhookVerificationError.new('signature_mismatch', 'webhook signature does not match')
      end

      check_window(timestamp.to_i, tolerance, now) if tolerance && tolerance.to_f.positive?
    end

    # Window check against the signed send time (Unix seconds).
    def check_window(sent_at, tolerance, now)
      current = now.nil? ? Time.now.to_f : (now.is_a?(Numeric) ? now.to_f : now.to_f)
      skew = (current - sent_at).abs
      return if skew <= tolerance.to_f

      raise WebhookVerificationError.new('timestamp_outside_tolerance',
                                         format('webhook send time is %<skew>.0fs from now (tolerance %<tol>ss)', skew: skew, tol: tolerance))
    end

    def secrets_list(secret)
      Array(secret).map(&:to_s).reject(&:empty?)
    end

    def hmac_hex(secret, message)
      OpenSSL::HMAC.hexdigest('SHA256', secret.b, message.b)
    end

    # Entries of a comma-separated "<prefix><64 hex>" header, or nil when any
    # entry is malformed or the header is empty.
    def signature_entries(header, prefix)
      parts = header.to_s.split(',').map(&:strip)
      return nil if parts.empty?

      hexes = parts.map do |part|
        return nil unless part.start_with?(prefix)

        hex = part.delete_prefix(prefix)
        return nil unless hex.match?(HEX_SHA256)

        hex.downcase
      end
      hexes
    end

    # Compares every secret against every entry (no early exit).
    def any_match?(secrets, entries)
      matched = false
      secrets.each do |s|
        expected = yield(s)
        entries.each do |hex|
          matched = true if OpenSSL.fixed_length_secure_compare(expected, hex)
        end
      end
      matched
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
  end
end
