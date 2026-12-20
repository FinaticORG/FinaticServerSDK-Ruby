# frozen_string_literal: true
# Hand-written (not generated).

require 'bigdecimal'
require 'finatic_server/decimal_fields'
require 'uri'

module FinaticServer
  # Result of Client#start_session. authenticated is true for an active
  # session carrying the server-authoritative user id; account reads need it.
  # user_id is set only when authenticated.
  Session = Struct.new(:session_id, :company_id, :user_id, :status, :authenticated,
                       :provided_user_id_rejected, :portal_connection_management_pending,
                       :expires_at, :raw, keyword_init: true) do
    alias_method :authenticated?, :authenticated

    # The session id and raw response are credentials: never printed.
    def inspect
      "#<struct FinaticServer::Session session_id=#{session_id ? '[REDACTED]' : 'nil'} company_id=#{company_id.inspect} " \
        "user_id=#{user_id.inspect} status=#{status.inspect} authenticated=#{authenticated.inspect} " \
        "provided_user_id_rejected=#{provided_user_id_rejected.inspect} " \
        "portal_connection_management_pending=#{portal_connection_management_pending.inspect} " \
        "expires_at=#{expires_at.inspect}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(q) = q.text(inspect)
  end

  # Hand-written entry point. Keep it on your backend: it holds the company
  # API key.
  #
  # Generated operations are on the *_api readers (for example
  # client.accounts_api.list_positions(account_id)); they share the client's
  # configuration, so they authenticate with the current session and carry the
  # SDK header, environment and retry policy.
  class Client
    DEFAULT_BASE_URL = 'https://api.finatic.dev'
    ENVIRONMENTS = %w[live sandbox].freeze

    attr_reader :api_client, :environment

    # api_key: company API key. environment: "live" or "sandbox" (Finatic
    # synthetic data; broker paper accounts stay live). When omitted it is taken
    # from FINATIC_API_ENVIRONMENT, else inferred from the key (fntc_sandbox_
    # keys are sandbox), else live. An explicit value always wins.
    # max_retries: retries after the first attempt (default 3, or
    # FINATIC_MAX_RETRIES; 0 disables). timeout: request timeout in seconds.
    # configure: optional block receiving
    # the FinaticServer::Configuration (adapters, logging, timeouts).
    def self.resolve_environment(api_key, explicit = nil)
      return explicit.to_s if explicit && !explicit.to_s.empty?

      from_env = ENV['FINATIC_API_ENVIRONMENT']
      return from_env if ENVIRONMENTS.include?(from_env)

      api_key.to_s.start_with?('fntc_sandbox_') ? 'sandbox' : 'live'
    end

    def initialize(api_key:, base_url: DEFAULT_BASE_URL, environment: nil, max_retries: nil, timeout: nil, &configure)
      if environment && !ENVIRONMENTS.include?(environment.to_s)
        raise ArgumentError, "environment must be one of #{ENVIRONMENTS.join(', ')}"
      end

      @environment = self.class.resolve_environment(api_key, environment)
      config = Configuration.new
      uri = URI.parse(base_url)
      config.scheme = uri.scheme
      config.host = uri.port && uri.port != uri.default_port ? "#{uri.host}:#{uri.port}" : uri.host
      config.base_path = uri.path.to_s
      config.server_index = nil
      config.api_key['x-api-key'] = api_key
      config.use(RetryMiddleware, max_retries: resolve_retries(max_retries))
      config.timeout = timeout if timeout
      configure&.call(config)
      @api_client = ApiClient.new(config)
      @api_client.user_agent = SDK_HEADER_VALUE
      @api_client.default_headers['X-Finatic-Environment'] = @environment
    end

    %w[AccountGrantsApi AccountsApi IntegrationsApi RealtimeApi SessionApi SessionsApi UserLifecycleApi WebhooksApi].each do |name|
      reader = name.sub(/Api\z/, '').gsub(/([a-z])([A-Z])/, '\1_\2').downcase + '_api'
      define_method(reader) do
        @apis ||= {}
        @apis[name] ||= FinaticServer.const_get(name).new(@api_client)
      end
    end

    def config = @api_client.config

    # Never prints the API key or session id (p, pp, consoles, error reporters).
    def inspect
      "#<#{self.class.name} environment=#{@environment.inspect} api_key=[REDACTED] " \
        "session=#{session_id.to_s.empty? ? 'none' : '[REDACTED]'}>"
    end
    alias to_s inspect

    def pretty_print(q) = q.text(inspect)

    # Current session id (nil before start_session).
    def session_id = config.api_key['x-session-id']

    # Reuse a session started elsewhere.
    def session_id=(value)
      if value.nil?
        config.api_key.delete('x-session-id')
      else
        config.api_key['x-session-id'] = value
      end
    end

    # Mint a one-time token (90-second TTL) with the company API key. Hand it to
    # a Client SDK (browser or mobile); never send the API key to a device.
    def get_token
      envelope = call { session_api.init_session }
      data = success_data(envelope)
      token = data&.one_time_token
      raise FinaticAPIError, 'init session returned no one_time_token' if token.to_s.empty?

      token
    end
    alias token get_token

    # Mint a token and start a session with it. Pass the portal user id (from
    # Connect onSuccess or account.grant.created) for an authenticated session;
    # omit it for a portal-only session (then call portal_url).
    def start_session(user_id: nil)
      token = get_token
      opts = user_id ? { session_start_request: SessionStartRequest.new(user_id: user_id) } : {}
      data = success_data(call { session_api.start_session(token, opts) })
      raise FinaticAPIError, 'start session returned no session_id' if data.nil? || data.session_id.to_s.empty?

      status = data.status.to_s
      authenticated = status == 'active' && !data.user_id.to_s.empty?
      self.session_id = data.session_id
      Session.new(session_id: data.session_id, company_id: data.company_id,
                  user_id: authenticated ? data.user_id : nil, status: status,
                  authenticated: authenticated,
                  provided_user_id_rejected: data.provided_user_id_rejected == true,
                  portal_connection_management_pending: data.portal_connection_management_pending == true,
                  expires_at: data.expires_at, raw: data)
    end

    # Hosted Connect URL for the current session. Redirect the user to it and
    # treat the full URL as secret. Options: see Portal.build_url.
    def portal_url(**options)
      raise FinaticAPIError, 'session not started; call start_session first' if session_id.to_s.empty?

      data = success_data(call { session_api.get_portal_url(session_id) })
      Portal.build_url(data&.portal_url, **options)
    end

    # Place an order. order is a Hash of broker fields (fetch the shape with
    # accounts_api.get_order_schemas); provider-specific keys are sent
    # unchanged inside {"order": ...}. idempotency_key is required, which also
    # makes the call safe to retry. Returns the command result data.
    #
    # Send prices and quantities as decimal strings. A known assetType (also the
    # uppercase read-model names EQUITY, OPTION, ...) is sent as the wire value.
    #
    #   client.place_order('acct_1', { symbol: 'AAPL', assetType: 'equity', orderType: 'limit', action: 'buy',
    #                                  orderQty: '1', price: '190.50', timeInForce: 'day' },
    #                      idempotency_key: 'partner-order-123')
    def place_order(account_id, order, idempotency_key:, broker: nil)
      body = order_command(order, broker)
      success_data(call { accounts_api.place_order(account_id, require_key(idempotency_key), body) })
    end

    # Modify an order (same body rules as place_order). Send only the fields
    # that change, with their wire names: orderQty, price, stopPrice, timeInForce.
    #
    #   client.modify_order('acct_1', 'ord_1', { price: '190.10', orderQty: '2' }, idempotency_key: key)
    def modify_order(account_id, order_id, order, idempotency_key:, broker: nil)
      body = order_command(order, broker)
      success_data(call { accounts_api.modify_order(account_id, order_id, require_key(idempotency_key), body) })
    end

    # Cancel an order.
    def cancel_order(account_id, order_id, idempotency_key:, broker: nil)
      opts = broker ? { broker: broker } : {}
      success_data(call { accounts_api.cancel_order(account_id, order_id, require_key(idempotency_key), opts) })
    end

    # Realtime event stream (beta). Needs a started session: the ticket route is
    # session-scoped. Options: see Realtime::Client.
    #
    #   rt = client.realtime
    #   sub = rt.subscribe(events: ['account.orders.updated']) { |message| puts message['event']['eventId'] }
    def realtime(**options)
      raise FinaticAPIError, 'session not started; call start_session first' if session_id.to_s.empty?

      Realtime::Client.new(ticket_provider: method(:realtime_ticket), **options)
    end

    # Every order of an account (keyset pagination). Returns an Enumerator
    # without a block. limit: page size (API default when nil).
    def each_order(account_id, limit: nil, &block)
      token_pages(limit, block) { |opts| accounts_api.list_orders(account_id, opts) }
    end

    def each_position(account_id, limit: nil, &block)
      token_pages(limit, block) { |opts| accounts_api.list_positions(account_id, opts) }
    end

    def each_balance(account_id, limit: nil, &block)
      token_pages(limit, block) { |opts| accounts_api.list_balances(account_id, opts) }
    end

    def each_transaction(account_id, limit: nil, &block)
      token_pages(limit, block) { |opts| accounts_api.list_transactions(account_id, opts) }
    end

    # Every fill of an order (offset pagination, limit <= 1000).
    def each_order_fill(account_id, order_id, limit: nil, &block)
      enum = paginate(mode: :offset, limit: limit) { |opts| accounts_api.list_order_fills(account_id, order_id, opts) }
      block ? enum.each(&block) : enum
    end

    # Generic lazy pagination over ANY generated list call (see
    # Pagination.paginate). The block fetches one page with the given opts and
    # returns the envelope; API errors raise FinaticAPIError. Returns a lazy
    # Enumerator.
    #
    #   client.paginate(limit: 100) { |opts| client.accounts_api.list_orders('acct_1', opts) }.first(10)
    def paginate(mode: :token, limit: nil, &fetch)
      raise ArgumentError, 'paginate needs a block that fetches one page' unless fetch

      Pagination.paginate(mode: mode, limit: limit) { |opts| call { fetch.call(opts) } }
    end

    # A fresh random Idempotency-Key for place/modify/cancel.
    def new_idempotency_key = FinaticServer.new_idempotency_key

    private

    def realtime_ticket
      data = success_data(call { realtime_api.create_realtime_ticket })
      raise FinaticAPIError, 'realtime ticket response was empty' if data.nil?

      { ticket: data.ticket, url: data.url, expires_at: data.expires_at }
    end

    def order_command(order, broker)
      raise ArgumentError, 'order must be a Hash of broker order fields' unless order.is_a?(Hash)

      attrs = { order: exact_decimal_fields(normalize_asset_type(order.transform_keys(&:to_s))) }
      attrs[:broker] = broker if broker
      AccountOrderCommandRequest.new(attrs)
    end

    # A decimal amount written as a bare JSON number token (the order schema types amounts as numbers): the JSON
    # generator calls #to_json, which returns the digits unquoted. Never a Float, never a quoted string.
    class RawNumber
      attr_reader :digits

      def initialize(digits)
        @digits = digits
      end

      def to_json(*)
        digits
      end

      def to_s
        digits
      end

      def ==(other)
        other.is_a?(RawNumber) && other.digits == digits
      end
    end

    DECIMAL_FIELD_KEYS = DECIMAL_FIELDS.map { |name| name.delete('_').downcase }.to_h { |name| [name, true] }.freeze
    DECIMAL_TEXT = /\A-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?\z/
    private_constant :DECIMAL_FIELD_KEYS, :DECIMAL_TEXT

    # Order inputs take a decimal string, an Integer, a BigDecimal or, for compatibility, a Float (COV15-04). Amounts
    # go out as exact JSON number literals. A BigDecimal is written as its plain digits (never "0.1e1"); a Float as its
    # shortest round-trip digits in plain notation ("0.1", "187.25", "0.0000001", never the binary expansion). Every
    # Float in the order is converted, nested legs included. A String under a decimal field name (the shared list,
    # FinaticServer::DECIMAL_FIELDS) that is a plain decimal keeps its digits and is written as a number. NaN and
    # Infinity raise ArgumentError.
    def exact_decimal_fields(value, field = nil)
      case value
      when Hash then value.each_with_object({}) { |(key, inner), out| out[key] = exact_decimal_fields(inner, key.to_s) }
      when Array then value.map { |inner| exact_decimal_fields(inner, field) }
      when BigDecimal then RawNumber.new(plain_decimal(value))
      when Float
        raise ArgumentError, "#{field || 'order value'} is not a finite decimal amount" unless value.finite?

        RawNumber.new(plain_decimal(BigDecimal(value.to_s)))
      when String
        decimal_field?(field) && DECIMAL_TEXT.match?(value.strip) ? RawNumber.new(plain_decimal(BigDecimal(value.strip))) : value
      else value
      end
    end

    def decimal_field?(field)
      !field.nil? && DECIMAL_FIELD_KEYS.key?(field.to_s.delete('_').downcase)
    end

    def plain_decimal(decimal)
      text = decimal.to_s('F')
      text = text.sub(/\.0\z/, '') # 5.0 -> 5
      text == '-0' ? '0' : text
    end

    # Canonical and uppercase read-model asset types mapped to the order wire
    # value (same table as the Node SDK's toOrderAssetTypeWire).
    ORDER_ASSET_TYPES = {
      'EQUITY' => 'equity', 'OPTION' => 'equity_option', 'EQUITY_OPTION' => 'equity_option', 'CRYPTO' => 'crypto',
      'FUTURE' => 'future', 'FUTURE_OPTION' => 'future_option', 'FOREX' => 'forex', 'BOND' => 'bond', 'CFD' => 'cfd',
      'EVENT_CONTRACT' => 'event_contract'
    }.freeze
    private_constant :ORDER_ASSET_TYPES

    def normalize_asset_type(order)
      %w[assetType asset_type].each do |key|
        value = order[key]
        wire = value.is_a?(String) || value.is_a?(Symbol) ? ORDER_ASSET_TYPES[value.to_s.strip.upcase] : nil
        order[key] = wire if wire
      end
      order
    end

    def require_key(idempotency_key)
      raise ArgumentError, 'idempotency_key is required for order commands' if idempotency_key.to_s.strip.empty?

      idempotency_key
    end

    def resolve_retries(max_retries)
      return max_retries.to_i unless max_retries.nil?

      env = ENV.fetch('FINATIC_MAX_RETRIES', nil)
      env && env.match?(/\A\d+\z/) ? env.to_i : RetryMiddleware::DEFAULT_MAX_RETRIES
    end

    def call
      yield
    rescue ApiError => e
      raise FinaticAPIError.from_api_error(e)
    end

    def success_data(envelope)
      raise FinaticAPIError.from_envelope(envelope.error, trace_id: envelope.trace_id) if envelope.error

      envelope.success&.data
    end

    def token_pages(limit, block, &fetch)
      enum = paginate(limit: limit, &fetch)
      block ? enum.each(&block) : enum
    end
  end
end
