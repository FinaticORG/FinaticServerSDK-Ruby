# frozen_string_literal: true
# Hand-written (not generated).

require 'json'

module FinaticServer
  # An error envelope returned by the API ({"error": {...}}), or a non-2xx
  # response, surfaced by the hand-written helpers. Generated calls raise
  # FinaticServer::ApiError with the raw body.
  class FinaticAPIError < StandardError
    CATEGORIES = %w[AUTHENTICATION AUTHORIZATION VALIDATION RATE_LIMITED REAUTH_REQUIRED PROVIDER_ERROR CONFLICT
                    NOT_FOUND INTERNAL].freeze
    LEGACY_CODES = { 'AUTH_ERROR' => 'AUTHENTICATION', 'ACCESS_DENIED' => 'AUTHORIZATION',
                     'VALIDATION_ERROR' => 'VALIDATION', 'SESSION_NOT_FOUND' => 'NOT_FOUND',
                     'ACCOUNT_NOT_FOUND' => 'NOT_FOUND' }.freeze
    STATUS_CATEGORIES = { 401 => 'AUTHENTICATION', 403 => 'AUTHORIZATION', 404 => 'NOT_FOUND', 409 => 'CONFLICT',
                          422 => 'VALIDATION', 429 => 'RATE_LIMITED' }.freeze

    # status: HTTP status. field: the offending request field, when the API
    # names one. category: one of CATEGORIES (normalized; see
    # normalize_category). code: the API code, or the category when none.
    # retry_after: seconds from a Retry-After header, when present.
    attr_reader :status, :code, :trace_id, :details, :field, :category, :retry_after

    def initialize(message = nil, status: nil, code: nil, trace_id: nil, details: nil, field: nil, category: nil,
                   retry_after: nil)
      @status = status
      @code = code
      @trace_id = trace_id
      @details = details || {}
      @field = field.to_s.empty? ? nil : field.to_s
      @category = category
      @retry_after = retry_after
      text = message.to_s.empty? ? 'request failed' : message.to_s
      text = "#{code}: #{text}" if code
      text = "#{text} (HTTP #{status})" if status
      super("finatic: #{text}")
    end

    # True for the statuses the transport retries (429, 502, 503, 504):
    # trying again later may succeed.
    def retryable
      RetryMiddleware::RETRYABLE_STATUSES.include?(status)
    end
    alias retryable? retryable

    # The stable category: the one the API sent when valid, else the code when
    # it is a category, else legacy codes, else the message, else the status.
    def self.normalize_category(category, code, message, status)
      given = category.to_s.upcase
      return given if CATEGORIES.include?(given)

      known = code.to_s.upcase
      return known if CATEGORIES.include?(known)
      return LEGACY_CODES[known] if LEGACY_CODES.key?(known)

      text = message.to_s.downcase
      return 'REAUTH_REQUIRED' if text.include?('reauth') || text.include?('re-authoriz')
      return 'PROVIDER_ERROR' if text.include?('provider') || text.include?('broker')

      STATUS_CATEGORIES.fetch(status, 'INTERNAL')
    end

    # Build from an envelope "error" hash (string or symbol keys).
    def self.from_envelope(error, trace_id: nil, status: nil, retry_after: nil)
      error = (error.respond_to?(:to_hash) ? error.to_hash : {}).transform_keys(&:to_s)
      status ||= error['status'].is_a?(Integer) ? error['status'] : nil
      category = normalize_category(error['category'] || error['type'], error['code'], error['message'], status)
      code = present?(error['code']) ? error['code'].to_s : category
      trace_id = error['trace_id'] unless present?(trace_id)
      new(error['message'], status: status, code: code, trace_id: trace_id, details: error,
                            field: extract_field(error), category: category, retry_after: retry_after)
    end

    # error.field, else error.details.field, else the first error.fields[].path,
    # else the first error.details.errors[].loc joined with ".", else the first
    # 422 detail[].loc joined with ".".
    def self.extract_field(error, detail = nil)
      return error['field'] if present?(error['field'])

      details = error['details']
      return details['field'] if details.is_a?(Hash) && present?(details['field'])

      fields = error['fields']
      if fields.is_a?(Array)
        path = fields.filter_map { |f| f['path'] if f.is_a?(Hash) && present?(f['path']) }.first
        return path if path
      end

      errors = details.is_a?(Hash) ? details['errors'] : nil
      loc = first_loc(errors)
      return loc if loc

      first_loc(detail || error['detail'])
    end

    def self.first_loc(list)
      return nil unless list.is_a?(Array)

      list.each do |item|
        loc = item.is_a?(Hash) ? item['loc'] : nil
        return loc.join('.') if loc.is_a?(Array) && !loc.empty?
      end
      nil
    end
    private_class_method :first_loc

    def self.present?(value)
      !value.nil? && !value.to_s.empty?
    end
    private_class_method :present?

    # Convert a generated ApiError; non-envelope bodies keep the raw text.
    def self.from_api_error(err)
      return err unless err.is_a?(ApiError)

      body = err.response_body
      parsed = begin
        body.is_a?(String) && !body.empty? ? JSON.parse(body) : nil
      rescue JSON::ParserError
        nil
      end
      status = err.code.to_i.zero? ? nil : err.code.to_i
      headers = err.response_headers
      retry_after = RetryMiddleware.parse_retry_after(header(headers, 'Retry-After'))
      trace_id = header(headers, 'X-Trace-Id') || header(headers, 'X-Request-Id')
      envelope_trace = parsed.is_a?(Hash) && present?(parsed['trace_id']) ? parsed['trace_id'].to_s : nil
      if parsed.is_a?(Hash) && parsed['error'].is_a?(Hash)
        return from_envelope(parsed['error'], trace_id: envelope_trace || trace_id, status: status,
                                              retry_after: retry_after)
      end

      detail = parsed.is_a?(Hash) && parsed['detail'].is_a?(Array) ? parsed['detail'] : nil
      message = if detail
                  detail.first.is_a?(Hash) ? detail.first['msg'] : nil
                elsif parsed.is_a?(Hash) && present?(parsed['message'])
                  parsed['message']
                end
      # Never err.message: the generated text holds every response header and
      # the whole body. A non-JSON body is quoted, cut to MESSAGE_BODY_LIMIT.
      message ||= truncate(body) if parsed.nil? && !body.to_s.strip.empty?
      message ||= err.instance_variable_get(:@message).to_s
      category = normalize_category(nil, nil, message, status)
      new(message, status: status, code: category, category: category, trace_id: envelope_trace || trace_id,
                   details: detail ? parsed : { 'body' => body }, field: detail ? extract_field({}, detail) : nil,
                   retry_after: retry_after)
    end

    MESSAGE_BODY_LIMIT = 500

    def self.truncate(text)
      text = text.to_s.strip
      text.length > MESSAGE_BODY_LIMIT ? "#{text[0, MESSAGE_BODY_LIMIT]}..." : text
    end
    private_class_method :truncate

    def self.header(headers, name)
      value = (headers || {}).find { |k, _| k.to_s.casecmp?(name) }&.last
      value.to_s.empty? ? nil : value
    end
    private_class_method :header
  end
end
