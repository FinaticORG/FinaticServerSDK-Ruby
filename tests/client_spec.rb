# frozen_string_literal: true

require 'uri'

RSpec.describe FinaticServer::Client do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:seen) { [] }

  def session_routes(user_id: nil)
    stubs.post('/api/v1/session/init') do |env|
      seen << env
      if env.request_headers['x-api-key'] == 'key_123'
        json_response(200, envelope(one_time_token: 'ott_1', expires_at: '2026-12-12T12:00:00Z'))
      else
        json_response(401, '{"error":{"message":"bad key","code":"unauthorized"},"trace_id":"t"}')
      end
    end
    stubs.post('/api/v1/session/start') do |env|
      seen << env
      data = { session_id: 'sess_1', company_id: 'co_1', status: 'active', expires_at: '2026-12-12T13:00:00Z' }
      data[:user_id] = user_id if user_id
      json_response(env.request_headers['One-Time-Token'] == 'ott_1' ? 200 : 401, envelope(data))
    end
    stubs.get('/api/v1/session/portal') do |env|
      seen << env
      json_response(200, envelope(portal_url: 'https://connect.finatic.dev/portal/tok?x=1'))
    end
  end

  describe '.resolve_environment' do
    around do |example|
      saved = ENV.delete('FINATIC_API_ENVIRONMENT')
      example.run
    ensure
      saved ? ENV['FINATIC_API_ENVIRONMENT'] = saved : ENV.delete('FINATIC_API_ENVIRONMENT')
    end

    it 'infers sandbox from the key prefix and defaults to live' do
      expect(described_class.resolve_environment('fntc_sandbox_abc')).to eq('sandbox')
      expect(described_class.resolve_environment('fntc_live_abc')).to eq('live')
      expect(described_class.resolve_environment('key_123')).to eq('live')
    end

    it 'lets an explicit value or FINATIC_API_ENVIRONMENT override the key' do
      expect(described_class.resolve_environment('fntc_sandbox_abc', 'live')).to eq('live')
      expect(described_class.resolve_environment('fntc_live_abc', :sandbox)).to eq('sandbox')
      ENV['FINATIC_API_ENVIRONMENT'] = 'sandbox'
      expect(described_class.resolve_environment('fntc_live_abc')).to eq('sandbox')
    end

    it 'sends the inferred environment header' do
      stubs.post('/api/v1/session/init') do |env|
        seen << env
        json_response(200, envelope(one_time_token: 'ott_1', expires_at: '2026-12-12T12:00:00Z'))
      end
      stub_client(stubs, api_key: 'fntc_sandbox_abc').get_token
      expect(seen.first.request_headers['X-Finatic-Environment']).to eq('sandbox')
    end
  end

  it 'starts an authenticated session with SDK and environment headers' do
    session_routes(user_id: 'user_1')
    client = stub_client(stubs, environment: 'sandbox')
    session = client.start_session(user_id: 'user_1')
    expect(session).to be_authenticated
    expect(session.user_id).to eq('user_1')
    expect(client.session_id).to eq('sess_1')
    seen.each do |env|
      expect(env.request_headers['X-Finatic-SDK']).to eq("finatic_server/#{FinaticServer::VERSION}")
      expect(env.request_headers['X-Finatic-Environment']).to eq('sandbox')
    end
    expect(seen[1].request_headers['x-api-key']).to be_nil
    expect(JSON.parse(seen[1].request_body)).to eq('user_id' => 'user_1')
  end

  it 'reports a portal-only session as not authenticated' do
    session_routes
    session = stub_client(stubs).start_session
    expect(session).not_to be_authenticated
    expect(session.user_id).to be_nil
    expect(session.status).to eq('active')
  end

  it 'turns API error envelopes into FinaticAPIError' do
    session_routes
    client = FinaticServer::Client.new(api_key: 'wrong', base_url: 'https://api.test', max_retries: 0) do |config|
      config.configure_faraday_connection { |conn| conn.adapter :test, stubs }
    end
    expect { client.get_token }.to raise_error(FinaticServer::FinaticAPIError) { |e|
      expect(e.status).to eq(401)
      expect(e.code).to eq('unauthorized')
      expect(e.message).to include('bad key')
    }
  end

  it 'builds the portal URL with Connect options after a session' do
    session_routes
    client = stub_client(stubs)
    expect { client.portal_url }.to raise_error(FinaticServer::FinaticAPIError)
    client.start_session
    url = client.portal_url(mode: 'dark', theme: 'default', brokers: ['alpaca'], kind: 'broker',
                            asset_classes: %w[equity crypto equity], capabilities: ['trading'],
                            stage: %w[production beta], email: 'a@b.co')
    q = URI.decode_www_form(URI.parse(url).query).to_h
    expect(q).to include('x' => '1', 'mode' => 'dark', 'theme' => 'default', 'type' => 'broker',
                         'asset_classes' => 'equity,crypto', 'functional_capabilities' => 'trading',
                         'stage' => 'production,beta', 'email' => 'a@b.co')
    expect(q['brokers'].unpack1('m0')).to eq('["alpaca"]')
    expect(seen.last.request_headers['x-session-id']).to eq('sess_1')
  end

  it 'encodes a custom theme and rejects invalid URLs' do
    url = FinaticServer::Portal.build_url('https://connect.finatic.dev/p', theme: { primary: '#000' })
    q = URI.decode_www_form(URI.parse(url).query).to_h
    expect(q['theme']).to eq('custom')
    expect(q['themeObject'].unpack1('m0')).to eq('{"primary":"#000"}')
    expect { FinaticServer::Portal.build_url('not a url') }.to raise_error(ArgumentError)
  end

  it 'reads FINATIC_MAX_RETRIES' do
    ENV['FINATIC_MAX_RETRIES'] = '1'
    calls = 0
    stubs.get('/api/v1/integrations') do
      calls += 1
      json_response(503, '{}')
    end
    client = FinaticServer::Client.new(api_key: 'k', base_url: 'https://api.test') do |config|
      config.configure_faraday_connection { |conn| conn.adapter :test, stubs }
    end
    expect { client.integrations_api.list_integrations }.to raise_error(FinaticServer::ApiError)
    expect(calls).to eq(2)
  ensure
    ENV.delete('FINATIC_MAX_RETRIES')
  end
end

RSpec.describe FinaticServer do
  it 'generates distinct idempotency keys' do
    a = described_class.new_idempotency_key
    expect(a).not_to eq(described_class.new_idempotency_key)
    expect(a).not_to be_empty
  end

  it 'exposes the detected environment and applies a timeout' do
    client = FinaticServer::Client.new(api_key: 'fntc_sandbox_x', base_url: 'https://api.test', timeout: 5)
    expect(client.environment).to eq('sandbox')
    expect(client.config.timeout).to eq(5)
  end
end
