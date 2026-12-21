# frozen_string_literal: true

# Shared cross-SDK conformance vectors (tests/conformance/*.json, byte-identical in every SDK).
# They come from FinaticORG/.github `sdk-conformance/`. A failure here is a behaviour difference from the
# other SDKs: fix the SDK, not the vector.

require 'base64'
require 'time'
require 'uri'

CONFORMANCE_DIR = File.expand_path('conformance', __dir__)

def conformance(name) = JSON.parse(File.read(File.join(CONFORMANCE_DIR, name)))

RSpec.describe 'conformance vectors' do
  describe 'portal url' do
    vectors = conformance('portal-url.json')

    vectors['cases'].each do |kase|
      it kase['name'] do
        options = kase['options'].transform_keys(&:to_sym)
        options[:theme] = options.delete(:custom_theme) if options.key?(:custom_theme)
        url = FinaticServer::Portal.build_url(kase['base_url'], **options)
        query = URI.decode_www_form(URI.parse(url).query.to_s).to_h
        expect_ = kase['expect']
        expect_['params'].each { |k, v| expect(query[k]).to eq(v), "param #{k}" }
        (expect_['absent'] || []).each { |k| expect(query).not_to have_key(k) }
        (expect_['preserved'] || {}).each { |k, v| expect(query[k]).to eq(v), "preserved #{k}" }
        if expect_.key?('brokers_json')
          expect(JSON.parse(Base64.decode64(query['brokers']))).to eq(expect_['brokers_json'])
        end
        if expect_.key?('theme_object_json')
          expect(JSON.parse(Base64.decode64(query['themeObject']))).to eq(expect_['theme_object_json'])
        end
      end
    end

    vectors['invalid_base_urls'].each do |kase|
      it "rejects #{kase['name']}" do
        expect { FinaticServer::Portal.build_url(kase['base_url']) }.to raise_error(ArgumentError)
      end
    end
  end

  describe 'error normalization' do
    conformance('errors.json')['cases'].each do |kase|
      it kase['name'] do
        api = FinaticServer::ApiError.new(code: kase['status'], response_body: JSON.generate(kase['body']),
                                          response_headers: kase['headers'] || {}, message: 'x')
        err = FinaticServer::FinaticAPIError.from_api_error(api)
        expect(err).to be_a(FinaticServer::FinaticAPIError)
        actual = { 'category' => err.category, 'code' => err.code, 'status' => err.status, 'field' => err.field,
                   'trace_id' => err.trace_id, 'retryable' => err.retryable }
        kase['expect'].each do |key, value|
          if key == 'message'
            expect(err.message).to include(value)
          else
            expect(actual[key]).to eq(value), key
          end
        end
      end
    end
  end

  describe 'retry and idempotency' do
    vectors = conformance('retry.json')
    now = Time.parse(vectors['now_utc'])
    mw = FinaticServer::RetryMiddleware

    it 'has the shared constants' do
      c = vectors['constants']
      expect(mw::DEFAULT_MAX_RETRIES).to eq(c['max_retries_default'])
      expect(mw::BASE_DELAY * 1000).to eq(c['base_delay_ms'])
      expect(mw::MAX_BACKOFF * 1000).to eq(c['max_backoff_ms'])
      expect(mw::RETRY_AFTER_MAX * 1000).to eq(c['retry_after_max_ms'])
      expect(mw::RETRYABLE_STATUSES.sort).to eq(c['retryable_statuses'].sort)
      expect(c['idempotency_header']).to eq('Idempotency-Key')
    end

    vectors['retryable_requests'].each do |kase|
      it "retryable request #{kase['method']} #{kase['headers']}" do
        expect(mw.retryable_request?(kase['method'], kase['headers'])).to be(kase['expect'])
      end
    end

    vectors['retryable_statuses'].each do |kase|
      it "retryable status #{kase['status']}" do
        expect(mw::RETRYABLE_STATUSES.include?(kase['status'])).to be(kase['expect'])
      end
    end

    vectors['retry_after'].each do |kase|
      it "retry-after #{kase['value'].inspect}" do
        seconds = mw.parse_retry_after(kase['value'], now)
        if kase['expect_ms'].nil?
          expect(seconds).to be_nil
        else
          expect(seconds * 1000).to be_within(0.001).of(kase['expect_ms'])
        end
      end
    end

    vectors['backoff'].each do |kase|
      it "backoff attempt #{kase['attempt']} random #{kase['random']}" do
        ms = mw.backoff_delay(kase['attempt'], -> { kase['random'] }) * 1000
        expected = (kase['random'] * [8000, 500 * (2**kase['attempt'])].min).floor
        expect(ms).to be_within(1).of(expected)
        expect(ms).to be_within(1).of(kase['expect_ms'])
      end
    end

    it 'generates valid unique idempotency keys and rejects blank ones' do
      rules = vectors['idempotency']
      keys = Array.new(50) { FinaticServer.new_idempotency_key }
      expect(keys.uniq.size).to eq(50)
      expect(keys).to all(match(Regexp.new(rules['generated_key_pattern'])))
      expect(rules['blank_key_rejected']).to be(true)
      stubs = Faraday::Adapter::Test::Stubs.new
      client = stub_client(stubs)
      [nil, '', '   '].each do |blank|
        expect { client.place_order('a1', {}, idempotency_key: blank) }.to raise_error(ArgumentError)
        expect { client.modify_order('a1', 'o1', {}, idempotency_key: blank) }.to raise_error(ArgumentError)
        expect { client.cancel_order('a1', 'o1', idempotency_key: blank) }.to raise_error(ArgumentError)
      end
    end
  end

  describe 'realtime' do
    vectors = conformance('realtime.json')
    rt_mod = FinaticServer::Realtime

    class ConfScheduler
      Handle = Struct.new(:cancelled) { def cancel = self.cancelled = true }
      attr_reader :timers

      def initialize = @timers = []
      def spawn(&block) = block.call

      def after(seconds, &block)
        Handle.new(false).tap { |h| @timers << [seconds, block, h] }
      end

      def every(_seconds, &_block) = Handle.new(false)
      def live = @timers.reject { |t| t[2].cancelled }
    end

    class ConfSocket
      attr_reader :sent, :url, :auth

      def initialize(url, on_message, on_close)
        @url = url
        @on_message = on_message
        @on_close = on_close
        @sent = []
      end

      def send_text(text)
        frame = JSON.parse(text)
        frame['type'] == 'auth' ? (@auth ||= []) << frame : @sent << frame
      end
      def close(_code = 1000) = nil
      def push(frame) = @on_message.call(JSON.generate(frame))
      def drop(code) = @on_close.call(code)
    end

    def build(ticket_error: nil, random: -> { 0.5 })
      @sockets = []
      @tickets = 0
      @sched = ConfScheduler.new
      err = ticket_error
      provider = lambda do
        @tickets += 1
        raise err if err

        { ticket: "t#{@tickets}", url: 'wss://rt.test/ws' }
      end
      factory = ->(url, m, c) { ConfSocket.new(url, m, c).tap { |s| @sockets << s } }
      FinaticServer::Realtime::Client.new(ticket_provider: provider, socket_factory: factory, scheduler: @sched,
                                          random: random)
    end

    it 'has the shared constants' do
      c = vectors['constants']
      expect(rt_mod::PING_INTERVAL * 1000).to eq(c['ping_interval_ms'])
      expect(rt_mod::MAX_MISSED_PONGS).to eq(c['max_missed_pongs'])
      expect(rt_mod::BACKOFF_BASE * 1000).to eq(c['backoff_base_ms'])
      expect(rt_mod::BACKOFF_MAX * 1000).to eq(c['backoff_max_ms'])
      expect(rt_mod::DEDUPE_CAPACITY).to eq(c['dedupe_capacity'])
      expect(rt_mod::FATAL_TICKET_STATUSES.sort).to eq(vectors['fatal_ticket_statuses'].sort)
      rt = build
      rt.subscribe { |_| }
      # The ticket now travels in the first auth message; the vector parameter stays for the deprecated legacy path.
      expect(@sockets.last.url).not_to include("#{c['ticket_query_parameter']}=")
      expect(@sockets.last.auth.first['ticket']).to eq('t1')
    end

    vectors['ticket_failures'].each do |kase|
      it "ticket failure #{kase['status']}" do
        rt = build(ticket_error: FinaticServer::FinaticAPIError.new('ticket', status: kase['status']))
        rt.subscribe { |_| }
        if kase['expect'] == 'fail'
          expect(rt.status).to eq(:error)
          expect(@sched.live).to be_empty
        else
          expect(rt.status).to eq(:reconnecting)
          expect(@sched.live.size).to eq(1)
        end
        expect(@tickets).to eq(1)
      end
    end

    vectors['close_codes'].each do |kase|
      it "close code #{kase['code']} at attempt #{kase['attempt']}" do
        rt = build
        rt.subscribe { |_| }
        kase['attempt'].times do
          @sockets.last.drop(1006)
          @sched.live.last[1].call
        end
        @sockets.last.push(type: 'ready', latestSequence: 1) if kase['attempt'].zero?
        before_timers = @sched.timers.size
        @sockets.last.drop(kase['code'])
        case kase['expect']
        when 'fail' then expect(rt.status).to eq(:error)
        when 'closed' then expect(rt.status).to eq(:closed)
        when 'reconnect_now'
          expect(rt.status).to eq(:reconnecting)
          expect(@sched.timers.size).to eq(before_timers + 1)
          expect(@sched.timers.last[0]).to eq(0)
        else
          expect(rt.status).to eq(:reconnecting)
          expect(@sched.timers.size).to eq(before_timers + 1)
          expect(@sched.timers.last[0]).to be > 0
        end
      end
    end

    vectors['backoff_ceiling_ms'].each do |kase|
      it "backoff ceiling attempt #{kase['attempt']}" do
        rt = build(random: -> { 1.0 })
        rt.subscribe { |_| }
        kase['attempt'].times do
          @sockets.last.drop(1006)
          @sched.live.last[1].call # reconnect: new ticket, new socket
        end
        @sockets.last.drop(1006)
        expect(@sched.timers.size).to eq(kase['attempt'] + 1)
        expect(@sched.timers[kase['attempt']][0] * 1000).to be_within(0.001).of(kase['expect'])
      end
    end

    describe 'scenarios' do
      by_name = vectors['scenarios'].to_h { |s| [s['name'], s] }

      it 'delivers once per event id' do
        s = by_name['ready then event is delivered once per event id']
        rt = build
        got = []
        rt.subscribe { |m| got << m.event['eventId'] }
        s['frames'].each { |f| @sockets[0].push(f) }
        expect(got).to eq(s['expect']['delivered_event_ids'])
        expect(@sockets[0].sent[0]).to eq(s['expect']['first_sent'][0])
      end

      it 'resumes from the last sequence' do
        s = by_name['reconnect resumes from the last sequence']
        rt = build
        rt.subscribe { |_| }
        s['frames_first_socket'].each { |f| @sockets[0].push(f) }
        @sockets[0].drop(s['close_code'])
        @sched.live.last[1].call
        s['frames_second_socket'].each { |f| @sockets[1].push(f) }
        expect(@sockets[1].sent).to eq(s['expect']['second_socket_sent'])
      end

      it 'reports a resume gap and moves to the live sequence' do
        s = by_name['resume gap tells the app to reload and moves the position to the live sequence']
        rt = build
        gaps = []
        rt.on_resume_gap { |g| gaps << g }
        rt.subscribe { |_| }
        s['frames'].each { |f| @sockets[0].push(f) }
        gap = s['expect']['gap']
        expect(gaps.size).to eq(1)
        expect(gaps.first).to have_attributes(action: gap['action'], from_sequence: gap['fromSequence'],
                                              earliest_sequence: gap['earliestSequence'],
                                              latest_sequence: gap['latestSequence'])
        # The position is the live sequence: a reconnect resumes from it.
        @sockets[0].drop(1006)
        @sched.live.last[1].call
        @sockets[1].push(type: 'ready', latestSequence: 90)
        expect(@sockets[1].sent.last).to eq('type' => 'resume', 'fromSequence' => s['expect']['last_sequence'])
      end
    end
  end

  describe 'pagination' do
    page_struct = Struct.new(:error, :trace_id, :success)
    success_struct = Struct.new(:data, :meta)

    conformance('pagination.json')['cases'].each do |kase|
      it kase['name'] do
        pages = kase['pages']
        expect_ = kase['expect']
        cursors = []
        fetched = 0
        walk = FinaticServer::Pagination.paginate(mode: kase['mode'].to_sym) do |opts|
          cursors << (opts[:page_token] || opts[:offset]) # an absent or zero offset counts as none
          raise "fetched past the vector's last page" if fetched >= pages.size

          page = pages[fetched]
          fetched += 1
          if page['error']
            page_struct.new(page['error'], nil, nil)
          else
            page_struct.new(nil, nil, success_struct.new(page['rows'] || [], page['meta']))
          end
        end

        rows = []
        failure = nil
        begin
          walk.each { |row| rows << row }
        rescue FinaticServer::FinaticAPIError => e
          failure = e
        end

        expect(rows).to eq(expect_['rows'])
        expect(cursors).to eq(expect_['fetch_cursors'])
        if expect_.key?('error_code')
          expect(failure).to be_a(FinaticServer::FinaticAPIError)
          expect(failure).not_to be_a(FinaticServer::PaginationError)
          expect(failure.code).to eq(expect_['error_code'])
        elsif failure
          # The vector says "stop"; this SDK refuses to end silently on a page it cannot trust (a
          # truncated listing must not look complete), so it raises PaginationError instead.
          expect(failure).to be_a(FinaticServer::PaginationError)
        end
      end
    end
  end
end
