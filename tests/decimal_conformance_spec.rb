# frozen_string_literal: true

require 'bigdecimal'
require 'openssl'

# The shared decimal vectors (tests/conformance/decimal.json, COV15-04) through every real decode path:
# REST models (fill, order leg, balance), a verified webhook, a realtime event, and the order-body writer.
# Money never passes through a Float.
RSpec.describe 'decimal conformance vectors (COV15-04)' do
  VECTORS = JSON.parse(File.read(File.expand_path('conformance/decimal.json', __dir__)))

  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:client) { stub_client(stubs).tap { |c| c.session_id = 'sess_1' } }

  def page(row) = %({"success":{"data":[#{row}],"meta":{"has_more":false,"limit":100}},"error":null,"trace_id":"t"})

  # Pairs of [path, expected decimal text].
  def expectations(vector)
    return vector['fields'].map { |f, e| [[f], e] } if vector['fields']

    [[vector['path'] || [vector['field']], vector['expect']]]
  end

  # Decimal-value equality, never through a Float: text, BigDecimal and Integer are all exact in Ruby.
  def expect_decimal(expected, actual, where)
    expect(actual).not_to be_a(Float), "#{where} was a Float"
    expect(actual).to be_a(String).or be_a(BigDecimal).or be_a(Integer)
    expect(BigDecimal(actual.is_a?(BigDecimal) ? actual.to_s('F') : actual.to_s)).to eq(BigDecimal(expected)), where
  end

  # Required model fields the vector does not carry get a plain default; the vector's own text is never altered.
  def with_defaults(inner, defaults)
    extra = defaults.reject { |k, _| inner.include?(%("#{k}":)) }.map { |k, v| %("#{k}":#{v}) }
    ([inner] + extra).join(',')
  end

  def dig(value, path)
    path.reduce(value) { |v, step| v.is_a?(Hash) || v.is_a?(Array) ? v[step] : nil }
  end

  VECTORS['parse'].each do |vector|
    context vector['name'] do
      let(:inner) { vector['json'][1..-2] }

      it 'decodes through the REST models' do
        first = vector['fields'] ? vector['fields'].keys.first : (vector['field'] || 'legs')
        if %w[quantity price commission].include?(first)
          stubs.get('/api/v1/accounts/acct_1/orders/o1/fills') do
            json_response(200, page(%({"fillId":"f1","orderId":"o1","securityId":"AAPL","securityIdType":"ticker","assetType":"equity","side":"buy","executedAt":"2026-12-12T15:00:00Z",#{with_defaults(inner, quantity: '"1"', price: '"1"')}})))
          end
          fill = client.each_order_fill('acct_1', 'o1').first
          expectations(vector).each { |(path, exp)| expect_decimal(exp, fill.public_send(path.first.gsub(/([A-Z])/) { "_#{$1.downcase}" }), path.first) }
        elsif %w[limitPrice stopPrice legs].include?(first)
          legs = first == 'legs' ? inner.sub('[{', '[{"legIndex":0,"securityId":"AAPL","securityIdType":"ticker","assetType":"equity","side":"buy",') : %("legs":[{"legIndex":0,"securityId":"AAPL","securityIdType":"ticker","assetType":"equity","side":"buy",#{with_defaults(inner, quantity: '"1"')}}])
          stubs.get('/api/v1/accounts/acct_1/orders') do
            json_response(200, page(%({"orderId":"o1","accountId":"a1","status":"filled",#{legs}})))
          end
          leg = client.each_order('acct_1').first.legs.first
          reader = first == 'legs' ? :quantity : first.gsub(/([A-Z])/) { "_#{$1.downcase}" }.to_sym
          expect_decimal(vector['expect'], leg.public_send(reader), first)
        else
          stubs.get('/api/v1/accounts/acct_1/balances') do
            json_response(200, page(%({"balanceId":"b1","accountId":"a1",#{with_defaults(inner.sub('"balance"', '"currentBalance"'), balanceType: '"cash"')}})))
          end
          expect_decimal(vector['expect'], client.each_balance('acct_1').first.current_balance, 'currentBalance')
        end
      end

      it 'decodes through a verified webhook' do
        body = '{"companyAccountId":"c","createdAt":"2026-12-12T15:04:05Z","environment":"live","eventId":"evt_1",' \
               '"eventType":"account.position.updated","resource":{"resourceId":"r","resourceType":"positions"},' \
               "\"data\":#{vector['json']}}"
        sig = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', 'whsec_test', body)}"
        event = FinaticServer::Webhooks.verify(body, { 'Finatic-Signature' => sig }, 'whsec_test', tolerance: nil)
        expectations(vector).each { |(path, exp)| expect_decimal(exp, dig(event.data, path), "webhook #{path.join('.')}") }
      end

      it 'decodes through a realtime event' do
        sockets = []
        factory = ->(url, m, c) { RtSocket.new(url, m, c).tap { |s| sockets << s } }
        rt = FinaticServer::Realtime::Client.new(ticket_provider: -> { { ticket: 't', url: 'wss://rt.test/ws' } },
                                                 socket_factory: factory, scheduler: RtScheduler.new, random: -> { 0.5 })
        got = []
        rt.subscribe { |m| got << m.event }
        sockets.last.push(JSON.generate(type: 'ready', latestSequence: 5, heartbeatSeconds: 30))
        sockets.last.push(%({"type":"event","sequence":6,"subscriptionId":"s1","event":#{vector['json']}}))
        expect(got.size).to eq(1)
        expectations(vector).each { |(path, exp)| expect_decimal(exp, dig(got.first, path), "realtime #{path.join('.')}") }
      end
    end
  end

  VECTORS['serialize'].each do |vector|
    it "writes #{vector['name']} into an order body without a float" do
      sent = nil
      stubs.post('/api/v1/accounts/acct_1/orders') do |env|
        sent = env.request_body
        json_response(200, envelope(action: 'PLACE', accepted: true, order: { orderId: 'o', accountId: 'a', status: 'submitted' }))
      end
      value = vector['value']
      [value, BigDecimal(value)].each do |v|
        client.place_order('acct_1', { symbol: 'AAPL', assetType: 'equity', orderType: 'limit', action: 'buy', orderQty: v, price: v },
                           idempotency_key: 'k')
        expect(sent).to include(%("price":#{vector['expect_wire_number']}}))
        expect(sent).to include(%("orderQty":#{vector['expect_wire_number']},))
      end
    end
  end

  VECTORS['serialize_float'].each do |vector|
    it "sends the float #{vector['name']} as its shortest round-trip digits" do
      sent = nil
      stubs.post('/api/v1/accounts/acct_1/orders') do |env|
        sent = env.request_body
        json_response(200, envelope(action: 'PLACE', accepted: true, order: { orderId: 'o', accountId: 'a', status: 'submitted' }))
      end
      f = Float(vector['double'])
      client.place_order('acct_1', { symbol: 'AAPL', orderType: 'limit', orderQty: f, price: f, legs: [{ quantity: f }] },
                         idempotency_key: 'k')
      want = vector['expect_wire_number']
      expect(sent).to include(%("price":#{want},))
      expect(sent).to include(%("orderQty":#{want},))
      expect(sent).to include(%("quantity":#{want}}))
    end
  end

  VECTORS['serialize_float_reject'].each do |text|
    it "rejects #{text}" do
      f = { 'NaN' => Float::NAN, 'Infinity' => Float::INFINITY, '-Infinity' => -Float::INFINITY }.fetch(text)
      expect do
        client.place_order('acct_1', { symbol: 'AAPL', price: f }, idempotency_key: 'k')
      end.to raise_error(ArgumentError)
    end
  end

  it 'sends a Float money field as its shortest decimal text' do
    sent = nil
    stubs.post('/api/v1/accounts/acct_1/orders') do |env|
      sent = env.request_body
      json_response(200, envelope(action: 'PLACE', accepted: true, order: { orderId: 'o', accountId: 'a', status: 'submitted' }))
    end
    client.place_order('acct_1', { symbol: 'AAPL', assetType: 'equity', orderType: 'limit', action: 'buy', orderQty: 1, price: 187.25 },
                       idempotency_key: 'k')
    expect(sent).to include('"price":187.25')
  end

  class RtScheduler
    Handle = Struct.new(:cancelled) { def cancel = self.cancelled = true }
    def spawn(&block) = block.call
    def after(_seconds, &_block) = Handle.new(false)
    def every(_seconds, &_block) = Handle.new(false)
  end

  class RtSocket
    attr_reader :url

    def initialize(url, on_message, on_close)
      @url = url
      @on_message = on_message
      @on_close = on_close
    end

    def send_text(_text); end
    def close(_code = 1000); end
    def push(text) = @on_message.call(text)
  end

  it 'keeps the decimal field list in step with the shared vectors' do
    expect(FinaticServer::DECIMAL_FIELDS).to eq(VECTORS['fields'])
  end

  it 'leaves a numeric-looking string under a non-decimal field quoted' do
    sent = nil
    stubs.post('/api/v1/accounts/acct_1/orders') do |env|
      sent = env.request_body
      json_response(200, envelope(action: 'PLACE', accepted: true, order: { orderId: 'o', accountId: 'a', status: 'submitted' }))
    end
    client.place_order('acct_1', { symbol: 'AAPL', price: '12345678901234567.89', clientOrderId: '187.25' }, idempotency_key: 'k')
    expect(sent).to include('"price":12345678901234567.89', '"clientOrderId":"187.25"')
  end
end
