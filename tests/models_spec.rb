# frozen_string_literal: true

# Orders, fills and positions keep their money values whether the API sends a decimal as a JSON
# string or a JSON number (COV15-04: numbers were Float, and whole numbers in a Float|String union
# were dropped to nil).
RSpec.describe 'FinaticServer generated models' do
  let(:stubs) { Faraday::Adapter::Test::Stubs.new }
  let(:client) { stub_client(stubs).tap { |c| c.session_id = 'sess_1' } }

  def page(rows_json)
    %({"success":{"data":[#{rows_json}],"meta":{"has_more":false,"limit":100}},"error":null,"trace_id":"t"})
  end

  it 'decodes position money from strings and numbers without binary float' do
    stubs.get('/api/v1/accounts/acct_1/positions') do
      json_response(200, page('{"accountId":"acct_1","connectionId":"conn_1","securityId":"AAPL","securityIdType":"ticker",' \
                              '"assetType":"EQUITY","quantity":10,"averageBuyPrice":"187.25","currentPrice":190.1,' \
                              '"marketValue":"1901","costBasis":1872.5,"unrealizedProfitLoss":-0.000000000000000001,"status":"OPEN"}'))
    end
    position = client.each_position('acct_1').first
    expect(position.quantity).to eq('10')
    expect(position.average_buy_price).to eq('187.25')
    expect(position.current_price).to eq('190.1')
    expect(position.market_value).to eq('1901')
    expect(position.cost_basis).to eq('1872.5')
    expect(position.unrealized_profit_loss).to eq('-0.000000000000000001')
    expect(position.asset_type).to eq('EQUITY')
    expect(position.status).to eq('OPEN')
  end

  it 'decodes order commission and leg money' do
    stubs.get('/api/v1/accounts/acct_1/orders') do
      json_response(200, page('{"orderId":"ord_1","accountId":"acct_1","status":"filled","orderType":"limit","commission":0.35,' \
                              '"legs":[{"legIndex":0,"securityId":"AAPL","securityIdType":"ticker","assetType":"equity",' \
                              '"side":"buy","quantity":10,"limitPrice":187.25,"filledQuantity":"10"}]}'))
    end
    order = client.each_order('acct_1').first
    expect(order.status).to eq('filled')
    expect(order.commission).to eq('0.35')
    leg = order.legs.first
    expect(leg.quantity).to eq('10')
    expect(leg.limit_price).to eq('187.25')
    expect(leg.filled_quantity).to eq('10')
  end

  it 'decodes fill money' do
    stubs.get('/api/v1/accounts/acct_1/orders/ord_1/fills') do
      json_response(200, page('{"fillId":"fill_1","orderId":"ord_1","securityId":"AAPL","securityIdType":"ticker",' \
                              '"assetType":"equity","side":"buy","quantity":"1.5","price":187.25,"commission":"0.01",' \
                              '"executedAt":"2026-12-12T15:00:00Z"}'))
    end
    fill = client.each_order_fill('acct_1', 'ord_1').first
    expect(fill.quantity).to eq('1.5')
    expect(fill.price).to eq('187.25')
    expect(fill.commission).to eq('0.01')
  end
end
