# frozen_string_literal: true

RSpec.describe 'FinaticServer::Client orders' do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:client) { stub_client(stubs).tap { |c| c.session_id = 'sess_1' } }
  let(:result) { envelope(action: 'PLACE', accepted: true, order: { orderId: 'ord_1', accountId: 'acct_1', status: 'submitted' }) }

  it 'sends standard fields plus provider-specific fields unchanged' do
    sent = nil
    stubs.post('/api/v1/accounts/acct_1/orders') do |env|
      sent = env
      json_response(200, result)
    end
    order = { symbol: 'AAPL', assetType: 'EQUITY', orderType: 'limit', orderQty: '1.5', action: 'buy', price: '190.10',
              stopPrice: '189.00', 'tastyPriceEffect' => 'Debit', ibkrOutsideRth: true,
              legs: [{ symbol: 'AAPL', ratio: 1, venueCode: 'X' }] }
    client.place_order('acct_1', order, idempotency_key: 'partner-order-123', broker: 'tastytrade')
    body = JSON.parse(sent.request_body)
    expect(body['broker']).to eq('tastytrade')
    expect(body['order']).to include('symbol' => 'AAPL', 'assetType' => 'equity', 'orderType' => 'limit',
                                     'orderQty' => 1.5, 'action' => 'buy', 'price' => 190.1,
                                     'stopPrice' => 189, 'tastyPriceEffect' => 'Debit', 'ibkrOutsideRth' => true)
    expect(sent.request_body).to include('"orderQty":1.5,') # an exact number literal, not quoted text
    expect(body['order']['legs']).to eq([{ 'symbol' => 'AAPL', 'ratio' => 1, 'venueCode' => 'X' }])
    expect(sent.request_headers['Idempotency-Key']).to eq('partner-order-123')
  end

  it 'modify_order sends the wire field names' do
    sent = nil
    stubs.patch('/api/v1/accounts/acct_1/orders/ord_1') do |env|
      sent = env
      json_response(200, result)
    end
    client.modify_order('acct_1', 'ord_1', { price: '10.50', orderQty: '2', assetType: 'option' }, idempotency_key: 'm1')
    expect(JSON.parse(sent.request_body)['order']).to eq('price' => 10.5, 'orderQty' => 2, 'assetType' => 'equity_option')
  end

  it 'passes provider fields through the generated call too' do
    sent = nil
    stubs.patch('/api/v1/accounts/acct_1/orders/ord_1') do |env|
      sent = env
      json_response(200, result)
    end
    req = FinaticServer::AccountOrderCommandRequest.new(order: { 'orderQty' => '2', 'price' => '10.5',
                                                                 'alpacaExtendedHours' => false })
    client.accounts_api.modify_order('acct_1', 'ord_1', 'k2', req)
    expect(JSON.parse(sent.request_body)['order']).to eq('orderQty' => '2', 'price' => '10.5',
                                                         'alpacaExtendedHours' => false)
  end

  it 'requires an idempotency key and a Hash body' do
    expect { client.place_order('acct_1', { symbol: 'AAPL' }, idempotency_key: ' ') }.to raise_error(ArgumentError)
    expect { client.place_order('acct_1', 'AAPL', idempotency_key: 'k') }.to raise_error(ArgumentError)
  end

  it 'retries an order command only because it carries an Idempotency-Key' do
    calls = 0
    stubs.delete('/api/v1/accounts/acct_1/orders/ord_1') do
      calls += 1
      calls == 1 ? json_response(503, '{}') : json_response(200, result)
    end
    retrying = FinaticServer::Client.new(api_key: 'k', base_url: 'https://api.test', max_retries: 1) do |config|
      config.configure_faraday_connection { |conn| conn.adapter :test, stubs }
    end
    retrying.session_id = 'sess_1'
    retrying.cancel_order('acct_1', 'ord_1', idempotency_key: 'k3')
    expect(calls).to eq(2)
  end

  it 'decodes order, position and fill responses that carry unknown fields' do
    extra = { providerOnly: 'x', futureField: { nested: 1 } }
    stubs.get('/api/v1/accounts/acct_1/orders') do
      json_response(200, envelope([{ orderId: 'o1', accountId: 'acct_1', status: 'filled', symbol: 'AAPL' }.merge(extra)]))
    end
    stubs.get('/api/v1/accounts/acct_1/positions') do
      json_response(200, envelope([{ accountId: 'acct_1', connectionId: 'c', securityId: 'AAPL', securityIdType: 'ticker',
                                     assetType: 'equity', quantity: '3' }.merge(extra)]))
    end
    stubs.get('/api/v1/accounts/acct_1/orders/o1/fills') do
      json_response(200, envelope([{ fillId: 'f1', orderId: 'o1', securityId: 'AAPL', securityIdType: 'ticker',
                                     assetType: 'equity', side: 'buy', quantity: '1', price: '10',
                                     executedAt: '2026-12-12T15:00:00Z' }.merge(extra)]))
    end
    expect(client.each_order('acct_1').map(&:order_id)).to eq(['o1'])
    expect(client.each_position('acct_1').map(&:security_id)).to eq(['AAPL'])
    expect(client.each_order_fill('acct_1', 'o1').map(&:fill_id)).to eq(['f1'])
  end
end
