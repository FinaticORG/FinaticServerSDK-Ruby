# frozen_string_literal: true
# Hand-written (not generated).
#
# Realtime event stream (beta: rolling out, may not be enabled on every
# environment yet). Use it for live screens; keep webhooks for your backend and
# REST for the first load and for recovery after on_resume_gap.
#
# The default socket needs the optional gem `websocket-client-simple`
# (add `gem 'websocket-client-simple'` to your Gemfile). Without it, starting a
# connection reports a RealtimeError with code 'no_websocket'. Any socket can be
# injected with socket_factory:.

require 'bigdecimal'
require 'json'
require 'monitor'
require 'openssl'
require 'socket'
require 'timeout'
require 'uri'

module FinaticServer
  module Realtime
    PING_INTERVAL = 30.0
    MAX_MISSED_PONGS = 2
    BACKOFF_BASE = 0.5
    BACKOFF_MAX = 30.0
    DEDUPE_CAPACITY = 1000
    DEFAULT_MESSAGES_PER_SECOND = 10
    SEND_WINDOW = 1.0
    SEND_MARGIN = 0.05
    FATAL_TICKET_STATUSES = [400, 401, 403, 404, 422].freeze
    STATUSES = %i[idle connecting open reconnecting closed error].freeze

    # Failure reported by the realtime client (fatal close, ticket failure,
    # server error frame, handler exception).
    class RealtimeError < StandardError
      attr_reader :code, :subscription_id

      def initialize(message, code = nil, subscription_id = nil)
        super(message)
        @code = code
        @subscription_id = subscription_id
      end
    end

    # One delivered frame: event is the exact webhook body (Hash).
    Message = Struct.new(:sequence, :subscription_id, :event, keyword_init: true)
    # The server could not replay everything since the last processed sequence:
    # reload accounts, balances, positions and orders through REST.
    ResumeGap = Struct.new(:action, :from_sequence, :earliest_sequence, :latest_sequence, keyword_init: true)

    # Returned by Client#subscribe.
    class Subscription
      attr_reader :id

      def initialize(id, &on_unsubscribe)
        @id = id
        @on_unsubscribe = on_unsubscribe
      end

      def unsubscribe = @on_unsubscribe.call
    end

    # Runs work on threads. Inject a fake in tests (spawn inline, collect timers).
    class ThreadScheduler
      class Handle
        def initialize(thread) = @thread = thread
        def cancel = @thread.kill
      end

      def spawn(&block)
        Thread.new(&block)
      end

      def after(seconds, &block)
        Handle.new(Thread.new { sleep(seconds); block.call })
      end

      def every(seconds, &block)
        Handle.new(Thread.new { loop { sleep(seconds); block.call } })
      end
    end

    # Default socket factory. Needs the optional gem `websocket-client-simple`
    # (it brings the `websocket` protocol gem, which is what is used here: the
    # simple client itself never reports a dropped connection, nor close codes).
    # Returns an object with send_text(String) and close(code).
    class DefaultSocket
      def self.factory
        begin
          require 'websocket-client-simple'
        rescue LoadError
          raise RealtimeError.new("realtime needs the optional 'websocket-client-simple' gem " \
                                  "(add gem 'websocket-client-simple' to your Gemfile) or a socket_factory:", 'no_websocket')
        end
        ->(url, on_message, on_close) { new(url, on_message, on_close) }
      end

      CONNECT_TIMEOUT = 10

      # Connects in the caller's thread (errors propagate), then reads on a
      # thread. A closed, reset or failed connection ends in on_close: the
      # peer's close code, or 1006 for an abnormal end.
      def initialize(url, on_message, on_close)
        @on_message = on_message
        @on_close = on_close
        @closed = false
        @write_lock = Mutex.new
        @state_lock = Mutex.new
        @version = ::WebSocket::Handshake::Client.new(url: url).version
        @io = open_io(URI.parse(url))
        handshake(url)
        @reader = Thread.new { read_loop }
      end

      def send_text(text)
        write(::WebSocket::Frame::Outgoing::Client.new(data: text, type: :text, version: @version).to_s)
      end

      def close(code = 1000)
        return if @closed

        begin
          write(::WebSocket::Frame::Outgoing::Client.new(data: '', type: :close, code: code,
                                                           version: @version).to_s)
        rescue StandardError
          nil
        end
        finish(code)
      end

      private

      def open_io(uri)
        tcp = TCPSocket.new(uri.host, uri.port || (uri.scheme == 'wss' ? 443 : 80), connect_timeout: CONNECT_TIMEOUT)
        return tcp unless %w[wss https].include?(uri.scheme)

        ssl = OpenSSL::SSL::SSLSocket.new(tcp, OpenSSL::SSL::SSLContext.new.tap { |c| c.set_params })
        ssl.hostname = uri.host
        ssl.sync_close = true
        Timeout.timeout(CONNECT_TIMEOUT) { ssl.connect }
        ssl
      rescue StandardError
        tcp&.close
        raise
      end

      def handshake(url)
        hs = ::WebSocket::Handshake::Client.new(url: url)
        Timeout.timeout(CONNECT_TIMEOUT) do
          @io.write(hs.to_s)
          hs << @io.readpartial(4096) until hs.finished?
        end
        raise RealtimeError.new('websocket handshake failed', 'handshake') unless hs.valid?

        @leftover = hs.leftovers.to_s
      rescue StandardError
        @io.close rescue nil # rubocop:disable Style/RescueModifier
        raise
      end

      def read_loop
        frame = ::WebSocket::Frame::Incoming::Client.new(version: @version)
        frame << @leftover unless @leftover.empty?
        loop do
          while (msg = frame.next)
            case msg.type
            when :text then @on_message.call(msg.data.to_s)
            when :ping then write(::WebSocket::Frame::Outgoing::Client.new(data: msg.data, type: :pong, version: @version).to_s)
            when :close then return finish(msg.code || 1005)
            end
          end
          frame << @io.readpartial(16_384)
        end
      rescue StandardError
        finish(1006)
      end

      def write(bytes)
        @write_lock.synchronize { @io.write(bytes) }
      end

      # Idempotent; the first caller reports the code and tears down the socket.
      def finish(code)
        first = @state_lock.synchronize { !@closed && (@closed = true) }
        return unless first

        begin
          @io.close
        rescue StandardError
          nil
        end
        @reader&.kill unless Thread.current == @reader
        @on_close.call(code)
      end
    end

    # Get one with FinaticServer::Client#realtime.
    #
    # ticket_provider: callable returning { ticket:, url: } (called on every
    # connect; FinaticAPIError with status 400/401/403/404/422 is fatal, any
    # other failure backs off). socket_factory: callable (url, on_message,
    # on_close) returning a socket with send_text(String) and close(code);
    # on_message gets a String, on_close an Integer close code.
    # heartbeat_seconds: ping interval until the server says otherwise.
    # scheduler: spawn/after/every provider. random: callable returning [0, 1).
    class Client
      attr_reader :status, :error

      def initialize(ticket_provider:, socket_factory: nil, heartbeat_seconds: PING_INTERVAL, scheduler: nil,
                     random: nil)
        @ticket_provider = ticket_provider
        @socket_factory = socket_factory
        @heartbeat_seconds = heartbeat_seconds
        @scheduler = scheduler || ThreadScheduler.new
        @random = random || Random.method(:rand)
        @lock = Monitor.new
        @subscriptions = {}
        @listeners = { status: [], error: [], gap: [] }
        @seen = {}
        @status = :idle
        @error = nil
        @socket = nil
        @ready = false
        @generation = 0
        @attempt = 0
        @next_id = 1
        @last_sequence = nil
        @pending_pings = 0
        @reconnect_timer = nil
        @ping_timer = nil
        @send_queue = []
        @send_times = []
        @send_limit = DEFAULT_MESSAGES_PER_SECOND
        @send_timer = nil
      end

      # Subscribe to events for the session's end user. events (event type
      # strings) and accounts (granted account ids) are optional filters. The
      # block receives a Message. Opens the socket if it is not open.
      def subscribe(events: nil, accounts: nil, &handler)
        raise ArgumentError, 'subscribe needs a handler block' unless handler

        @lock.synchronize do
          id = "s#{@next_id}"
          @next_id += 1
          sub = { id: id, events: events, accounts: accounts, handler: handler }
          @subscriptions[id] = sub
          if @ready
            send_subscribe(sub)
          elsif %i[idle closed error].include?(@status)
            set_status(:connecting)
            @scheduler.spawn { connect }
          end
          Subscription.new(id) { unsubscribe(id) }
        end
      end

      # Listener blocks; each returns a lambda that removes the listener.
      def on_status_change(&listener) = add_listener(:status, listener)
      def on_error(&listener) = add_listener(:error, listener)
      def on_resume_gap(&listener) = add_listener(:gap, listener)

      # Closes the socket and drops all state; status becomes :closed.
      def close
        @lock.synchronize do
          teardown
          @attempt = 0
          @last_sequence = nil
          @seen.clear
          set_status(:closed)
        end
      end

      private

      def add_listener(kind, listener)
        raise ArgumentError, 'a listener block is required' unless listener

        @lock.synchronize { @listeners[kind] << listener }
        -> { @lock.synchronize { @listeners[kind].delete(listener) } }
      end

      def unsubscribe(id)
        @lock.synchronize do
          return unless @subscriptions.delete(id)

          if @subscriptions.empty?
            close
          elsif @ready
            send_frame(type: 'unsubscribe', subscriptionId: id)
          end
        end
      end

      def teardown
        @generation += 1
        @ready = false
        @reconnect_timer&.cancel
        @reconnect_timer = nil
        stop_ping
        drop_socket
      end

      def drop_socket
        socket = @socket
        @socket = nil
        reset_pacing
        return unless socket

        begin
          socket.close(1000)
        rescue StandardError
          nil
        end
      end

      def set_status(status, error = nil)
        @error = error
        return if status == @status && error.nil?

        @status = status
        @listeners[:status].dup.each { |l| safely { l.call(status, error) } }
      end

      def connect
        generation = @lock.synchronize do
          @generation += 1
          set_status(@attempt.zero? ? :connecting : :reconnecting)
          @generation
        end
        begin
          ticket = @ticket_provider.call
          # The ticket goes in the first message, never in the URL (proxy and access logs).
          url = ticket[:url].to_s
          ticket_value = ticket[:ticket].to_s
        rescue StandardError => e
          @lock.synchronize { handle_ticket_failure(e) if generation == @generation }
          return
        end
        @lock.synchronize { open_socket(url, ticket_value) if generation == @generation }
      end

      def open_socket(url, ticket_value)
        factory = @socket_factory ||= DefaultSocket.factory
        generation = @generation
        # Callbacks from a socket that was already dropped are ignored.
        current = -> { @lock.synchronize { generation == @generation } }
        @socket = factory.call(url,
                               ->(data) { handle_message(data) if current.call },
                               ->(code) { handle_close(code) if current.call })
        authenticate(ticket_value)
      rescue RealtimeError => e
        fail_with(e)
      rescue StandardError => e
        fail_with(RealtimeError.new(e.message))
      end

      def handle_ticket_failure(error)
        status = error.respond_to?(:status) ? error.status : nil
        if FATAL_TICKET_STATUSES.include?(status)
          fail_with(RealtimeError.new(error.message, status))
        else
          schedule_reconnect(false)
        end
      end

      def handle_close(code)
        @lock.synchronize do
          @socket = nil
          @ready = false
          stop_ping
          reset_pacing
          case code
          when 4400, 4403
            fail_with(RealtimeError.new(code == 4403 ? 'No granted account left; run Finatic Connect again' : 'Realtime connection closed for a malformed message', code))
          when 1000
            set_status(:closed)
          else
            # 4401/4410 get a new ticket at once; everything else (including 4429) backs off.
            schedule_reconnect([4401, 4410].include?(code) && @attempt.zero?)
          end
        end
      end

      def fail_with(error)
        teardown
        @attempt = 0
        set_status(:error, error)
      end

      def schedule_reconnect(immediate)
        teardown
        ceiling = [BACKOFF_MAX, BACKOFF_BASE * (2**@attempt)].min
        delay = immediate ? 0 : @random.call * ceiling
        @attempt += 1
        set_status(:reconnecting)
        @reconnect_timer = @scheduler.after(delay) do
          @lock.synchronize { @reconnect_timer = nil }
          connect
        end
      end

      def handle_message(data)
        frame = begin
          # Decimals stay exact (BigDecimal), like webhooks: a quantity with many digits must not round.
          JSON.parse(data.to_s, decimal_class: BigDecimal)
        rescue JSON::ParserError
          nil
        end
        return unless frame.is_a?(Hash)

        # The event handler runs after the lock is released, so a slow handler
        # never stalls pings, subscribe or close (COV15-11). Messages arrive on
        # one reader thread, so handlers still run in order.
        deliver = @lock.synchronize do
          case frame['type']
          when 'ready' then handle_ready(frame)
          when 'event' then handle_event(frame)
          when 'pong' then @pending_pings = 0
          when 'resume_gap' then handle_resume_gap(frame)
          when 'error' then handle_server_error(frame)
          end
        end
        deliver.call if deliver.is_a?(Proc)
      end

      def handle_ready(frame)
        @ready = true
        @attempt = 0
        limit = frame.dig('limits', 'maxMessagesPerSecond') if frame['limits'].is_a?(Hash)
        @send_limit = limit.is_a?(Integer) && limit.positive? ? limit : DEFAULT_MESSAGES_PER_SECOND
        @subscriptions.each_value { |sub| send_subscribe(sub) }
        if @last_sequence.nil?
          @last_sequence = frame['latestSequence'].is_a?(Numeric) ? frame['latestSequence'] : 0
        else
          send_frame(type: 'resume', fromSequence: @last_sequence)
        end
        seconds = frame['heartbeatSeconds'].is_a?(Numeric) && frame['heartbeatSeconds'].positive? ? frame['heartbeatSeconds'] : @heartbeat_seconds
        start_ping(seconds)
        set_status(:open)
      end

      def handle_event(frame)
        sequence = frame['sequence']
        event = frame['event']
        # A malformed event frame is ignored whole: it never moves the position.
        return unless sequence?(sequence) && frame['subscriptionId'].is_a?(String) && event.is_a?(Hash)

        sub = @subscriptions[frame['subscriptionId']]
        @last_sequence = [@last_sequence || 0, sequence].max
        return if sub.nil? || duplicate?(sub[:id], event['eventId'])

        message = Message.new(sequence: sequence, subscription_id: sub[:id], event: event)
        lambda do
          sub[:handler].call(message)
        rescue StandardError => e
          emit_error(RealtimeError.new(e.message, 'handler_error', sub[:id]))
        end
      end

      # At-least-once delivery: skip an event already handled for this subscription.
      # An event without an id is never a duplicate (COV15-15).
      def duplicate?(subscription_id, event_id)
        return false if event_id.nil? || event_id.to_s.empty?

        key = "#{subscription_id}:#{event_id}"
        return true if @seen.key?(key)

        @seen[key] = true
        @seen.delete(@seen.first[0]) if @seen.size > DEDUPE_CAPACITY
        false
      end

      def sequence?(value) = value.is_a?(Integer) && value >= 0

      def handle_resume_gap(frame)
        # earliestSequence is null when nothing is buffered.
        unless sequence?(frame['fromSequence']) && sequence?(frame['latestSequence']) &&
               (frame['earliestSequence'].nil? || sequence?(frame['earliestSequence']))
          return
        end

        gap = ResumeGap.new(action: 'refresh_via_rest', from_sequence: frame['fromSequence'],
                            earliest_sequence: frame['earliestSequence'], latest_sequence: frame['latestSequence'])
        # The app reloads state now; later resumes start from the live position.
        @last_sequence = [@last_sequence || 0, gap.latest_sequence].max
        @listeners[:gap].dup.each { |l| safely { l.call(gap) } }
      end

      def handle_server_error(frame)
        code = frame['code'].to_s
        request_id = frame['requestId'].is_a?(String) ? frame['requestId'] : nil
        rejected = request_id && @subscriptions.key?(request_id)
        emit_error(RealtimeError.new((frame['message'] || code).to_s, code, request_id))
        # It would be rejected again on every reconnect.
        unsubscribe(request_id) if rejected && code == 'invalid_subscription'
      end

      def emit_error(error)
        @listeners[:error].dup.each { |l| safely { l.call(error) } }
      end

      def safely
        yield
      rescue StandardError
        nil
      end

      def send_subscribe(sub)
        frame = { type: 'subscribe', requestId: sub[:id], subscriptionId: sub[:id] }
        frame[:eventTypes] = sub[:events] if sub[:events]
        frame[:accountIds] = sub[:accounts] if sub[:accounts]
        send_frame(frame)
      end

      # First frame on a new socket. A failed send reconnects with a fresh ticket.
      def authenticate(ticket_value)
        @socket.send_text(JSON.generate(type: 'auth', ticket: ticket_value))
      rescue StandardError
        begin
          @socket&.close
        rescue StandardError
          nil
        end
        @socket = nil
        schedule_reconnect(false)
      end

      # Every client frame goes through one in-order queue, paced to the server's per-second limit
      # (ready.limits.maxMessagesPerSecond): a frame the server would drop as rate_limited waits instead.
      def send_frame(frame)
        return unless @socket

        @send_queue << JSON.generate(frame)
        pump_sends
      end

      def pump_sends
        return if @send_timer

        until @send_queue.empty?
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @send_times.shift while @send_times.first && now - @send_times.first > SEND_WINDOW + SEND_MARGIN
          if @send_times.size >= @send_limit
            wait = @send_times.first + SEND_WINDOW + SEND_MARGIN - now
            generation = @generation
            @send_timer = @scheduler.after([wait, 0].max) do
              @lock.synchronize do
                next unless generation == @generation

                @send_timer = nil
                pump_sends
              end
            end
            return
          end
          @send_times << now
          @socket&.send_text(@send_queue.shift)
        end
      end

      # The history belongs to the socket: dropped with it.
      def reset_pacing
        @send_timer&.cancel
        @send_timer = nil
        @send_queue.clear
        @send_times.clear
      end

      def start_ping(seconds)
        stop_ping
        @pending_pings = 0
        @ping_timer = @scheduler.every(seconds) do
          @lock.synchronize do
            if @pending_pings >= MAX_MISSED_PONGS
              # Not inline: teardown cancels this very timer.
              @scheduler.spawn { @lock.synchronize { schedule_reconnect(false) } }
            else
              @pending_pings += 1
              send_frame(type: 'ping')
            end
          end
        end
      end

      def stop_ping
        @ping_timer&.cancel
        @ping_timer = nil
      end
    end
  end
end
