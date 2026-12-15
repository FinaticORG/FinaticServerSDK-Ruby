# frozen_string_literal: true

RSpec.describe 'FinaticServer::Client pagination' do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:client) { stub_client(stubs).tap { |c| c.session_id = 'sess_1' } }

  def order(id) = { orderId: id, accountId: 'acct_1', status: 'filled' }

  def fill(id)
    { fillId: id, orderId: 'ord_1', securityId: 'AAPL', securityIdType: 'ticker', assetType: 'equity',
      side: 'buy', quantity: '1', price: '10', executedAt: '2026-12-12T15:00:00Z' }
  end

  it 'follows meta.next_page_token' do
    tokens = []
    stubs.get('/api/v1/accounts/acct_1/orders') do |env|
      token = env.params['pageToken']
      tokens << token
      if token.nil?
        json_response(200, envelope([order('o1'), order('o2')], has_more: true, next_page_token: 'p2'))
      else
        json_response(200, envelope([order('o3')], has_more: false))
      end
    end
    ids = client.each_order('acct_1', limit: 2).map(&:order_id)
    expect(ids).to eq(%w[o1 o2 o3])
    expect(tokens).to eq([nil, 'p2'])
  end

  it 'stops on a repeated token' do
    calls = 0
    stubs.get('/api/v1/accounts/acct_1/transactions') do
      calls += 1
      json_response(200, envelope([{ id: 't', accountId: 'acct_1', transactionType: 'BUY', transactionDate: '2026-12-01T00:00:00Z', transactionAmount: 1.5, unitCode: 'USD', status: 'POSTED' }], has_more: true, next_page_token: 'same'))
    end
    expect(client.each_transaction('acct_1').to_a.size).to eq(2)
    expect(calls).to eq(2)
  end

  it 'follows meta.next_offset for order fills' do
    offsets = []
    stubs.get('/api/v1/accounts/acct_1/orders/ord_1/fills') do |env|
      offsets << env.params['offset']
      if env.params['offset'].nil?
        json_response(200, envelope([fill('f1'), fill('f2')], has_more: true, next_offset: 2))
      else
        json_response(200, envelope([fill('f3')], has_more: false))
      end
    end
    expect(client.each_order_fill('acct_1', 'ord_1', limit: 2).map(&:fill_id)).to eq(%w[f1 f2 f3])
    expect(offsets).to eq([nil, '2'])
  end

  it 'iterates account resources and balances, honoring early break' do
    stubs.get('/api/v1/accounts/acct_1/lots') { json_response(200, envelope([{ id: 1 }], has_more: false)) }
    stubs.get('/api/v1/accounts/acct_1/balances') do
      json_response(200, envelope([{ balanceId: 'b1', accountId: 'acct_1', balanceType: 'CASH' }, { balanceId: 'b2', accountId: 'acct_1', balanceType: 'CASH' }], has_more: true, next_page_token: 'n'))
    end
    expect(client.each_account_resource('acct_1', 'lots').to_a).to eq([{ 'id' => 1 }])
    rows = []
    client.each_balance('acct_1') do |row|
      rows << row
      break
    end
    expect(rows.size).to eq(1)
  end

  it 'raises FinaticAPIError on an error page' do
    stubs.get('/api/v1/accounts/acct_1/positions') do
      json_response(403, '{"error":{"message":"no grant","code":"forbidden"},"trace_id":"t"}')
    end
    expect { client.each_position('acct_1').to_a }.to raise_error(FinaticServer::FinaticAPIError, /forbidden/)
  end
end

RSpec.describe 'FinaticServer::Client#paginate' do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:client) { stub_client(stubs).tap { |c| c.session_id = 'sess_1' } }

  def fill(id)
    { fillId: id, orderId: 'o', securityId: 'AAPL', securityIdType: 'ticker', assetType: 'equity',
      side: 'buy', quantity: '1', price: '10', executedAt: '2026-12-12T15:00:00Z' }
  end

  it 'pages any generated list call lazily in token mode' do
    pages = 0
    stubs.get('/api/v1/accounts/acct_1/orders') do |env|
      pages += 1
      if env.params['pageToken']
        json_response(200, envelope([{ orderId: 'o3', accountId: 'acct_1', status: 'filled' }], has_more: false))
      else
        json_response(200, envelope([{ orderId: 'o1', accountId: 'acct_1', status: 'filled' },
                                     { orderId: 'o2', accountId: 'acct_1', status: 'filled' }],
                                    has_more: true, next_page_token: 'p2'))
      end
    end
    enum = client.paginate(limit: 2) { |opts| client.accounts_api.list_orders('acct_1', opts) }
    expect(pages).to eq(0)
    expect(enum.first(1).map(&:order_id)).to eq(['o1'])
    expect(pages).to eq(1)
    expect(enum.lazy.map(&:order_id).to_a).to eq(%w[o1 o2 o3])
  end

  it 'pages in offset mode and stops when the offset does not advance' do
    offsets = []
    stubs.get('/api/v1/accounts/acct_1/orders/o/fills') do |env|
      offsets << env.params['offset']
      json_response(200, envelope([fill('f1')], has_more: true, next_offset: 0))
    end
    rows = client.paginate(mode: :offset) { |opts| client.accounts_api.list_order_fills('acct_1', 'o', opts) }.to_a
    expect(rows.size).to eq(1)
    expect(offsets).to eq([nil])
  end

  it 'surfaces an error mid-way as FinaticAPIError after yielding earlier rows' do
    stubs.get('/api/v1/accounts/acct_1/orders') do |env|
      if env.params['pageToken']
        json_response(500, '{"error":{"message":"boom","code":"internal"},"trace_id":"t"}')
      else
        json_response(200, envelope([{ orderId: 'o1', accountId: 'acct_1', status: 'filled' }], has_more: true, next_page_token: 'n'))
      end
    end
    seen = []
    enum = client.paginate { |opts| client.accounts_api.list_orders('acct_1', opts) }
    expect { enum.each { |r| seen << r } }.to raise_error(FinaticServer::FinaticAPIError, /internal/)
    expect(seen.size).to eq(1)
  end
end
