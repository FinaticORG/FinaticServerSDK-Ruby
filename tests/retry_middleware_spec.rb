# frozen_string_literal: true

RSpec.describe FinaticServer::RetryMiddleware do
  let(:slept) { [] }
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }

  def connection(max_retries: 3)
    Faraday.new(url: 'https://api.test') do |conn|
      conn.use described_class, max_retries: max_retries, sleeper: ->(s) { slept << s }, random: -> { 0.5 }
      conn.adapter :test, stubs
    end
  end

  def sequence(method, path, statuses, headers: {}, bodies: nil)
    calls = 0
    stubs.public_send(method, path) do |env|
      calls += 1
      bodies << env.body if bodies
      expect(env.request_headers['X-Finatic-SDK']).to eq(FinaticServer::SDK_HEADER_VALUE)
      [statuses[calls - 1] || 200, headers, '']
    end
    -> { calls }
  end

  [429, 502, 503, 504].each do |status|
    it "retries GET on #{status} with full-jitter backoff" do
      calls = sequence(:get, '/x', [status, status])
      expect(connection.get('/x').status).to eq(200)
      expect(calls.call).to eq(3)
      expect(slept).to eq([0.25, 0.5])
    end
  end

  it 'does not retry 500' do
    calls = sequence(:get, '/x', [500])
    expect(connection.get('/x').status).to eq(500)
    expect(calls.call).to eq(1)
  end

  it 'retries writes only with an Idempotency-Key, replaying the body' do
    calls = sequence(:post, '/w', [503])
    expect(connection.post('/w', '{"a":1}').status).to eq(503)
    expect(calls.call).to eq(1)

    stubs2 = Faraday::Adapter::Test::Stubs.new
    bodies = []
    n = 0
    stubs2.post('/w') do |env|
      n += 1
      bodies << env.body
      [n == 1 ? 503 : 200, {}, '']
    end
    conn = Faraday.new(url: 'https://api.test') do |c|
      c.use described_class, sleeper: ->(_) {}, random: -> { 0.5 }
      c.adapter :test, stubs2
    end
    expect(conn.post('/w', '{"a":1}', 'Idempotency-Key' => 'k1').status).to eq(200)
    expect(bodies).to eq(['{"a":1}', '{"a":1}'])
    expect(described_class.retryable_request?(:delete, { 'Idempotency-Key' => '  ' })).to be(false)
  end

  it 'honors Retry-After up to 60s and returns the response beyond it' do
    calls = sequence(:get, '/r', [429], headers: { 'Retry-After' => '2' })
    connection.get('/r')
    expect(calls.call).to eq(2)
    expect(slept).to eq([2.0])

    calls2 = sequence(:get, '/long', [429], headers: { 'Retry-After' => '61' })
    expect(connection.get('/long').status).to eq(429)
    expect(calls2.call).to eq(1)
  end

  it 'parses an HTTP-date Retry-After' do
    now = Time.utc(2026, 12, 12, 15)
    expect(described_class.parse_retry_after((now + 5).httpdate, now)).to eq(5.0)
    expect(described_class.parse_retry_after('soon', now)).to be_nil
  end

  it 'stops after max_retries and can be disabled' do
    calls = sequence(:get, '/m', [503] * 5)
    expect(connection.get('/m').status).to eq(503)
    expect(calls.call).to eq(4)
    calls2 = sequence(:get, '/z', [503])
    connection(max_retries: 0).get('/z')
    expect(calls2.call).to eq(1)
  end

  it 'retries connection errors then re-raises' do
    n = 0
    stubs.get('/down') do
      n += 1
      raise Faraday::ConnectionFailed, 'refused'
    end
    expect { connection(max_retries: 2).get('/down') }.to raise_error(Faraday::ConnectionFailed)
    expect(n).to eq(3)
    expect(slept.size).to eq(2)
  end

  it 'caps backoff at 8s' do
    expect(described_class.backoff_delay(10, -> { 0.999999 })).to be <= 8.0
  end
end
