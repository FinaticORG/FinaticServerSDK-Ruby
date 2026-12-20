# frozen_string_literal: true

require 'logger'
require 'pp'
require 'stringio'

RSpec.describe 'secrets in string forms, errors and debug logs' do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:client) { stub_client(stubs, api_key: 'fntc_live_SECRETKEY').tap { |c| c.session_id = 'sess_SECRET' } }

  it 'never prints the API key or session id from Client, Configuration or Session' do
    session = FinaticServer::Session.new(session_id: 'sess_SECRET', company_id: 'co_1', status: 'active',
                                         authenticated: true, raw: { session_id: 'sess_SECRET' })
    [client, client.config, client.api_client, session].each do |obj|
      [obj.inspect, obj.to_s, obj.pretty_inspect].each do |text|
        expect(text).not_to include('SECRET')
      end
    end
    expect(session.inspect).to include('co_1', '[REDACTED]')
    expect(client.config.inspect).to include('x-api-key', 'x-session-id')
  end

  it 'keeps the portal URL out of the invalid portal URL error' do
    expect { FinaticServer::Portal.build_url('nope?session=SECRET') }
      .to raise_error(ArgumentError) { |e| expect(e.message).not_to include('SECRET') }
  end

  it 'logs no request or response bodies with config.debugging' do
    out = StringIO.new
    c = FinaticServer::Client.new(api_key: 'fntc_live_SECRETKEY', base_url: 'https://api.test', max_retries: 0) do |config|
      config.configure_faraday_connection { |conn| conn.adapter :test, stubs }
      config.debugging = true
      config.logger = Logger.new(out)
    end
    c.session_id = 'sess_SECRET'
    stubs.post('/api/v1/accounts/acct_1/orders') do
      json_response(200, envelope(action: 'PLACE', accepted: true, order: { orderId: 'o1', accountId: 'acct_1', status: 'submitted', note: 'BODYSECRET' }))
    end
    c.place_order('acct_1', { symbol: 'BODYSECRET' }, idempotency_key: 'k1')
    expect(out.string).not_to include('SECRET')
    expect(out.string).to include('bytes (not logged')
  end

  it 'sends one X-Request-Id per call' do
    seen = []
    stubs.get('/api/v1/accounts/acct_1/orders') do |env|
      seen << env.request_headers['X-Request-Id']
      json_response(200, envelope([], limit: 2, has_more: false))
    end
    client.each_order('acct_1').to_a
    expect(seen.first).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
  end
end
