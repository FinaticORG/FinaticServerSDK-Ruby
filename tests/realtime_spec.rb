# frozen_string_literal: true

RSpec.describe FinaticServer::Realtime::Client do
  # Runs spawned work inline; timers fire only when the test says so.
  class FakeScheduler
    Handle = Struct.new(:cancelled) { def cancel = self.cancelled = true }
    attr_reader :timers

    def initialize = @timers = []
    def spawn(&block) = block.call

    def after(seconds, &block)
      h = Handle.new(false)
      @timers << [:after, seconds, block, h]
      h
    end

    def every(seconds, &block)
      h = Handle.new(false)
      @timers << [:every, seconds, block, h]
      h
    end

    def live(kind) = @timers.select { |t| t[0] == kind && !t[3].cancelled }
    def fire_last(kind) = live(kind).last[2].call
  end

  class FakeSocket
    attr_reader :sent, :auth, :closed_with

    def initialize(url, on_message, on_close)
      @url = url
      @on_message = on_message
      @on_close = on_close
      @sent = []
      @auth = []
    end

    attr_reader :url

    def send_text(text)
      frame = JSON.parse(text)
      frame['type'] == 'auth' ? @auth << frame : @sent << frame
    end
    def close(code = 1000) = @closed_with = code
    def push(frame) = @on_message.call(frame.is_a?(String) ? frame : JSON.generate(frame))
    def drop(code) = @on_close.call(code)
  end

  let(:sockets) { [] }
  let(:scheduler) { FakeScheduler.new }
  let(:tickets) { [] }
  let(:ticket_error) { nil }
  let(:factory) { ->(url, m, c) { FakeSocket.new(url, m, c).tap { |s| sockets << s } } }
  let(:provider) do
    lambda do
      tickets << 1
      raise ticket_error if ticket_error

      { ticket: "t#{tickets.size}", url: 'wss://rt.test/ws' }
    end
  end
  let(:rt) do
    described_class.new(ticket_provider: provider, socket_factory: factory, scheduler: scheduler, random: -> { 0.5 })
  end
  let(:statuses) { [] }

  before { rt.on_status_change { |s, e| statuses << [s, e&.code] } }

  def event(id) = { 'eventId' => id, 'eventType' => 'account.orders.updated' }
  def ready(sock, extra = {}) = sock.push({ type: 'ready', latestSequence: 5, heartbeatSeconds: 10 }.merge(extra))

  it 'fetches a ticket, connects with it, subscribes on ready and delivers events' do
    got = []
    rt.subscribe(events: ['account.orders.updated'], accounts: ['a1']) { |m| got << m }
    sock = sockets.last
    expect(sock.url).to eq('wss://rt.test/ws')
    expect(sock.auth).to eq([{ 'type' => 'auth', 'ticket' => 't1' }])
    expect(rt.status).to eq(:connecting)
    ready(sock)
    expect(rt.status).to eq(:open)
    expect(sock.sent.first).to eq('type' => 'subscribe', 'requestId' => 's1', 'subscriptionId' => 's1',
                                  'eventTypes' => ['account.orders.updated'], 'accountIds' => ['a1'])
    expect(scheduler.live(:every).last[1]).to eq(10)
    sock.push(type: 'event', sequence: 6, subscriptionId: 's1', event: event('e1'))
    sock.push(type: 'event', sequence: 7, subscriptionId: 's1', event: event('e1'))
    sock.push('not json')
    expect(got.map { |m| [m.sequence, m.event['eventId']] }).to eq([[6, 'e1']])
  end

  it 'delivers every event that has no eventId (no dedupe key)' do
    got = []
    rt.subscribe { |m| got << m.sequence }
    ready(sockets.last)
    sockets.last.push(type: 'event', sequence: 6, subscriptionId: 's1', event: { 'eventType' => 'x' })
    sockets.last.push(type: 'event', sequence: 7, subscriptionId: 's1', event: { 'eventType' => 'x' })
    expect(got).to eq([6, 7])
  end

  it 'keeps event decimals exact instead of rounding them to a float' do
    got = []
    rt.subscribe { |m| got << m.event }
    ready(sockets.last)
    sockets.last.push('{"type":"event","sequence":6,"subscriptionId":"s1","event":{"eventId":"e1","quantity":0.1234567890123456789012,"count":3}}')
    expect(got.first['quantity']).to eq(BigDecimal('0.1234567890123456789012'))
    expect(got.first['count']).to eq(3)
  end

  it 'runs the event handler outside the client lock' do
    held = nil
    rt.subscribe { held = rt.instance_variable_get(:@lock).mon_owned? }
    ready(sockets.last)
    sockets.last.push(type: 'event', sequence: 6, subscriptionId: 's1', event: event('e1'))
    expect(held).to be(false)
  end

  it 'routes handler exceptions to on_error' do
    errors = []
    rt.on_error { |e| errors << e }
    rt.subscribe { raise 'boom' }
    ready(sockets.last)
    sockets.last.push(type: 'event', sequence: 6, subscriptionId: 's1', event: event('e1'))
    expect(errors.first).to have_attributes(code: 'handler_error', subscription_id: 's1', message: 'boom')
  end

  it 'reports server error frames and drops a rejected subscription' do
    errors = []
    rt.on_error { |e| errors << e.code }
    rt.subscribe { |_| }
    ready(sockets.last)
    sockets.last.push(type: 'error', code: 'invalid_subscription', message: 'bad', requestId: 's1')
    expect(errors).to eq(['invalid_subscription'])
    expect(rt.status).to eq(:closed)
  end

  it 'reconnects with a new ticket, resumes from the last sequence and reports a gap' do
    gaps = []
    rt.on_resume_gap { |g| gaps << g }
    rt.subscribe { |_| }
    ready(sockets.last)
    sockets.last.push(type: 'event', sequence: 9, subscriptionId: 's1', event: event('e1'))
    sockets.last.drop(1006)
    expect(rt.status).to eq(:reconnecting)
    timer = scheduler.live(:after).last
    expect(timer[1]).to eq(0.25) # 0.5 * 500ms ceiling
    scheduler.fire_last(:after)
    expect(tickets.size).to eq(2)
    expect(sockets.last.url).not_to include('ticket')
    expect(sockets.last.auth.first['ticket']).to eq('t2')
    ready(sockets.last)
    expect(sockets.last.sent.map { |f| f['type'] }).to eq(%w[subscribe resume])
    expect(sockets.last.sent.last['fromSequence']).to eq(9)
    sockets.last.push(type: 'resume_gap', fromSequence: 9, earliestSequence: 20, latestSequence: 30)
    expect(gaps.first).to have_attributes(action: 'refresh_via_rest', latest_sequence: 30)
  end

  it 'retries a 4401 close once at once with a new ticket' do
    rt.subscribe { |_| }
    ready(sockets.last)
    sockets.last.drop(4401)
    expect(scheduler.live(:after).last[1]).to eq(0)
  end

  it 'treats 1000 as closed and 4400/4403 as fatal' do
    rt.subscribe { |_| }
    ready(sockets.last)
    sockets.last.drop(1000)
    expect(rt.status).to eq(:closed)
    rt.subscribe { |_| }
    ready(sockets.last)
    sockets.last.drop(4403)
    expect(rt.status).to eq(:error)
    expect(rt.error.code).to eq(4403)
    expect(scheduler.live(:after)).to be_empty
  end

  context 'when the ticket route answers 401' do
    let(:ticket_error) { FinaticServer::FinaticAPIError.new('nope', status: 401) }

    it 'is fatal' do
      rt.subscribe { |_| }
      expect(rt.status).to eq(:error)
      expect(rt.error.code).to eq(401)
      expect(sockets).to be_empty
    end
  end

  context 'when the ticket route answers 503' do
    let(:ticket_error) { FinaticServer::FinaticAPIError.new('later', status: 503) }

    it 'backs off and retries' do
      rt.subscribe { |_| }
      expect(rt.status).to eq(:reconnecting)
    end
  end

  it 'reconnects after two missed pongs' do
    rt.subscribe { |_| }
    ready(sockets.last)
    sock = sockets.last
    scheduler.fire_last(:every)
    scheduler.fire_last(:every)
    expect(sock.sent.count { |f| f['type'] == 'ping' }).to eq(2)
    sock.push(type: 'pong')
    scheduler.fire_last(:every)
    expect(rt.status).to eq(:open)
    scheduler.fire_last(:every)
    scheduler.fire_last(:every)
    expect(rt.status).to eq(:reconnecting)
    expect(sock.closed_with).to eq(1000)
  end

  it 'closes with the last unsubscribe and supports explicit close' do
    a = rt.subscribe { |_| }
    b = rt.subscribe { |_| }
    sock = sockets.last
    ready(sock)
    a.unsubscribe
    expect(sock.sent.last).to eq('type' => 'unsubscribe', 'subscriptionId' => 's1')
    b.unsubscribe
    expect(rt.status).to eq(:closed)
    expect(sock.closed_with).to eq(1000)
    rt.close
    expect(statuses.map(&:first)).to eq(%i[connecting open closed])
  end

  it 'ignores callbacks from a dropped socket' do
    rt.subscribe { |_| }
    old = sockets.last
    rt.close
    old.drop(1006)
    expect(rt.status).to eq(:closed)
  end

  it 'reports a clear error when the default websocket gem is absent' do
    allow(FinaticServer::Realtime::DefaultSocket).to receive(:require).with('websocket-client-simple').and_raise(LoadError)
    plain = described_class.new(ticket_provider: provider, scheduler: scheduler)
    plain.subscribe { |_| }
    expect(plain.status).to eq(:error)
    expect(plain.error.code).to eq('no_websocket')
    expect(plain.error.message).to include('websocket-client-simple')
  end

  it 'is built by Client#realtime from the ticket route and needs a session' do
    stubs = Faraday::Adapter::Test::Stubs.new
    client = stub_client(stubs)
    expect { client.realtime }.to raise_error(FinaticServer::FinaticAPIError, /session/)
    client.session_id = 'sess_1'
    stubs.post('/api/v1/realtime/ticket') do
      json_response(200, envelope(ticket: 'tk', url: 'wss://rt.test/ws', expires_at: '2026-12-12T12:00:00Z'))
    end
    made = client.realtime(socket_factory: factory, scheduler: scheduler)
    made.subscribe { |_| }
    expect(sockets.last.url).to eq('wss://rt.test/ws')
    expect(sockets.last.auth.first['ticket']).to eq('tk')
  end

  it 'sends the ticket verbatim in the first auth message and never in the URL' do
    raw = { ticket: "a b+c&d#e?f=g*h/i~j-k_l.m\u00e9", url: 'wss://rt.test/ws?x=1' }
    custom = described_class.new(ticket_provider: -> { raw }, socket_factory: factory, scheduler: scheduler)
    custom.subscribe { |_| }
    expect(sockets.last.url).to eq('wss://rt.test/ws?x=1')
    expect(sockets.last.auth.first['ticket']).to eq(raw[:ticket])
  end

  it 'ignores malformed event and resume_gap frames whole' do
    got = []
    gaps = []
    rt.on_resume_gap { |g| gaps << g }
    rt.subscribe { |m| got << m }
    sock = sockets.last
    ready(sock)
    [{ sequence: 99.5, subscriptionId: 's1', event: event('x1') },
     { sequence: -1, subscriptionId: 's1', event: event('x2') },
     { sequence: true, subscriptionId: 's1', event: event('x3') },
     { sequence: 99, subscriptionId: 7, event: event('x4') },
     { sequence: 99, subscriptionId: 's1', event: 'nope' }].each do |f|
      sock.push({ type: 'event' }.merge(f))
    end
    sock.push(type: 'resume_gap', fromSequence: 'a', earliestSequence: nil, latestSequence: 99)
    sock.push(type: 'resume_gap', fromSequence: 1, earliestSequence: 'x', latestSequence: 99)
    expect(got).to be_empty
    expect(gaps).to be_empty
    sock.drop(1006)
    scheduler.fire_last(:after)
    ready(sockets.last)
    expect(sockets.last.sent.last).to eq('type' => 'resume', 'fromSequence' => 5)
  end

  it 'accepts a resume_gap whose earliestSequence is null' do
    gaps = []
    rt.on_resume_gap { |g| gaps << g }
    rt.subscribe { |_| }
    ready(sockets.last)
    sockets.last.push(type: 'resume_gap', fromSequence: 5, earliestSequence: nil, latestSequence: 40,
                      action: 'refresh_via_rest')
    expect(gaps.map(&:earliest_sequence)).to eq([nil])
    expect(gaps.first.latest_sequence).to eq(40)
  end

  it 'paces client frames to ready.limits.maxMessagesPerSecond, in order' do
    rt.subscribe { |_| }
    sock = sockets.last
    ready(sock, limits: { maxMessagesPerSecond: 3 })
    4.times { rt.subscribe { |_| } }
    expect(sock.sent.map { |f| f['subscriptionId'] }).to eq(%w[s1 s2 s3])
    scheduler.fire_last(:after) # the window has not passed: nothing is sent, the timer re-arms
    expect(sock.sent.size).to eq(3)
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(Float::MAX / 2)
    scheduler.fire_last(:after)
    expect(sock.sent.map { |f| f['subscriptionId'] }).to eq(%w[s1 s2 s3 s4 s5])
  end
end
