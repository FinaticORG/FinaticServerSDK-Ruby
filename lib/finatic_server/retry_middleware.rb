# frozen_string_literal: true
# Hand-written (not generated).

require 'faraday'
require 'securerandom'
require 'time'

module FinaticServer
  # Faraday middleware: adds X-Finatic-SDK to every request and retries
  # idempotent requests on 429/502/503/504 and connection errors. Writes without
  # an Idempotency-Key are never retried.
  class RetryMiddleware < Faraday::Middleware
    DEFAULT_MAX_RETRIES = 3
    BASE_DELAY = 0.5
    MAX_BACKOFF = 8.0
    # A longer Retry-After ends retrying; the response is returned as is.
    RETRY_AFTER_MAX = 60.0
    RETRYABLE_STATUSES = [429, 502, 503, 504].freeze
    IDEMPOTENT_METHODS = %i[get head options].freeze
    KEYED_METHODS = %i[post put patch delete].freeze
    CONNECTION_ERRORS = [Faraday::ConnectionFailed, Faraday::TimeoutError, Errno::ECONNREFUSED,
                         Errno::ECONNRESET, Errno::ETIMEDOUT, EOFError, SocketError].freeze

    # GET/HEAD/OPTIONS always; POST/PUT/PATCH/DELETE only with a non-empty
    # Idempotency-Key header.
    def self.retryable_request?(method, headers)
      verb = method.to_s.downcase.to_sym
      return true if IDEMPOTENT_METHODS.include?(verb)
      return false unless KEYED_METHODS.include?(verb)

      key = (headers || {}).find { |k, _| k.to_s.casecmp?('Idempotency-Key') }&.last
      !key.to_s.strip.empty?
    end

    # Seconds a Retry-After value asks for (delta-seconds or HTTP-date), or nil.
    def self.parse_retry_after(value, now = Time.now)
      text = value.to_s.strip
      return nil if text.empty?
      return [Float(text), 0.0].max if text.match?(/\A\d+(\.\d+)?\z/)

      [Time.httpdate(text) - now, 0.0].max
    rescue ArgumentError
      nil
    end

    # Full-jitter exponential backoff for retry number attempt (0-based).
    def self.backoff_delay(attempt, random = Random.method(:rand))
      random.call * [MAX_BACKOFF, BASE_DELAY * (2**attempt)].min
    end

    # Options: max_retries (default 3), and sleeper/random/clock for tests.
    # Accepts a positional Hash too, because Configuration#use stores
    # middleware arguments positionally.
    def initialize(app, options = nil, **kwargs)
      super(app)
      opts = (options || {}).merge(kwargs)
      @max_retries = [opts.fetch(:max_retries, DEFAULT_MAX_RETRIES).to_i, 0].max
      @sleeper = opts[:sleeper] || ->(seconds) { sleep(seconds) }
      @random = opts[:random] || Random.method(:rand)
      @clock = opts[:clock] || -> { Time.now }
    end

    def call(env)
      env.request_headers[SDK_HEADER_NAME] = SDK_HEADER_VALUE
      # One id per call, kept across retries (same as the Node SDK).
      env.request_headers['X-Request-Id'] ||= SecureRandom.uuid
      retryable = @max_retries.positive? && self.class.retryable_request?(env.method, env.request_headers)
      request_body = env.body
      attempt = 0
      loop do
        env.body = request_body
        begin
          response = @app.call(env)
        rescue *CONNECTION_ERRORS
          raise unless retryable && attempt < @max_retries

          @sleeper.call(self.class.backoff_delay(attempt, @random))
          attempt += 1
          next
        end
        delay = retry_delay(response, attempt) if retryable && attempt < @max_retries
        return response if delay.nil?

        @sleeper.call(delay)
        attempt += 1
      end
    end

    private

    def retry_delay(response, attempt)
      return nil unless RETRYABLE_STATUSES.include?(response.status)

      wait = self.class.parse_retry_after(response.headers['Retry-After'], @clock.call)
      return self.class.backoff_delay(attempt, @random) if wait.nil?

      wait <= RETRY_AFTER_MAX ? wait : nil
    end
  end
end
