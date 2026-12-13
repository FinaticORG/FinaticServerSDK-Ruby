# frozen_string_literal: true
# Hand-written (not generated).

require 'json'

module FinaticServer
  # An error envelope returned by the API ({"error": {...}}), or a non-2xx
  # response, surfaced by the hand-written helpers. Generated calls raise
  # FinaticServer::ApiError with the raw body.
  class FinaticAPIError < StandardError
    attr_reader :status, :code, :trace_id, :details

    def initialize(message = nil, status: nil, code: nil, trace_id: nil, details: nil)
      @status = status
      @code = code
      @trace_id = trace_id
      @details = details || {}
      text = message.to_s.empty? ? 'request failed' : message.to_s
      text = "#{code}: #{text}" if code
      text = "#{text} (HTTP #{status})" if status
      super("finatic: #{text}")
    end

    # Build from an envelope "error" hash (string or symbol keys).
    def self.from_envelope(error, trace_id: nil, status: nil)
      error = (error || {}).transform_keys(&:to_s)
      new(error['message'], status: status, code: error['code'], trace_id: trace_id, details: error)
    end

    # Convert a generated ApiError; non-envelope bodies keep the raw text.
    def self.from_api_error(err)
      return err unless err.is_a?(ApiError)

      body = err.response_body
      parsed = begin
        body.is_a?(String) && !body.empty? ? JSON.parse(body) : nil
      rescue JSON::ParserError
        nil
      end
      if parsed.is_a?(Hash) && parsed['error'].is_a?(Hash)
        return from_envelope(parsed['error'], trace_id: parsed['trace_id'], status: err.code)
      end

      new(err.message, status: err.code.to_i.zero? ? nil : err.code, details: { 'body' => body })
    end
  end
end
