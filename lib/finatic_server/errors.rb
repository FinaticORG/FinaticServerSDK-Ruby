# frozen_string_literal: true
# Hand-written (not generated).

require 'json'

module FinaticServer
  # An error envelope returned by the API ({"error": {...}}), or a non-2xx
  # response, surfaced by the hand-written helpers. Generated calls raise
  # FinaticServer::ApiError with the raw body.
  class FinaticAPIError < StandardError
    # status: HTTP status. field: the offending request field, when the API
    # names one. category: error.type (for example "validation_error").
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

    # Build from an envelope "error" hash (string or symbol keys).
    def self.from_envelope(error, trace_id: nil, status: nil, retry_after: nil)
      error = (error.respond_to?(:to_hash) ? error.to_hash : {}).transform_keys(&:to_s)
      status ||= error['status'].is_a?(Integer) ? error['status'] : nil
      new(error['message'], status: status, code: error['code'], trace_id: trace_id, details: error,
                            field: extract_field(error), category: error['type'], retry_after: retry_after)
    end

    # error.field, else error.details.field, else the first error.fields[].path,
    # else the first error.details.errors[].loc joined with ".", else the first
    # 422 detail[].loc joined with ".".
    def self.extract_field(error, detail = nil)
      return error['field'] if present?(error['field'])

      details = error['details']
      return details['field'] if details.is_a?(Hash) && present?(details['field'])

      fields = error['fields']
      if fields.is_a?(Array) && fields.first.is_a?(Hash) && present?(fields.first['path'])
        return fields.first['path']
      end

      errors = details.is_a?(Hash) ? details['errors'] : nil
      first_error = errors.is_a?(Array) ? errors.first : nil
      loc = first_error.is_a?(Hash) ? first_error['loc'] : nil
      return loc.join('.') if loc.is_a?(Array) && !loc.empty?

      detail ||= error['detail']
      first = detail.is_a?(Array) ? detail.first : nil
      loc = first.is_a?(Hash) ? first['loc'] : nil
      loc.is_a?(Array) && !loc.empty? ? loc.join('.') : nil
    end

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
      retry_after = RetryMiddleware.parse_retry_after(retry_after_header(err.response_headers))
      if parsed.is_a?(Hash) && parsed['error'].is_a?(Hash)
        return from_envelope(parsed['error'], trace_id: parsed['trace_id'], status: status, retry_after: retry_after)
      end

      if parsed.is_a?(Hash) && parsed['detail'].is_a?(Array)
        return new(parsed['detail'].first.is_a?(Hash) ? parsed['detail'].first['msg'] : err.message, status: status,
                   details: parsed, field: extract_field({}, parsed['detail']), retry_after: retry_after)
      end

      new(err.message, status: status, details: { 'body' => body }, retry_after: retry_after)
    end

    def self.retry_after_header(headers)
      (headers || {}).find { |k, _| k.to_s.casecmp?('Retry-After') }&.last
    end
    private_class_method :retry_after_header
  end
end
