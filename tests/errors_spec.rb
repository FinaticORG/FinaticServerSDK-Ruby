# frozen_string_literal: true

RSpec.describe FinaticServer::FinaticAPIError do
  def api_error(code, body, headers = {})
    FinaticServer::ApiError.new(code: code, response_body: body, response_headers: headers, message: 'x')
  end

  it 'parses the envelope with status, code, category, trace id and details' do
    body = JSON.generate(error: { type: 'rate_limit', code: 'rate_limited', message: 'slow down', status: 429,
                                  details: { limit: 5 } }, trace_id: 'tr_1')
    err = described_class.from_api_error(api_error(429, body, 'Retry-After' => '7'))
    expect(err).to have_attributes(status: 429, code: 'rate_limited', trace_id: 'tr_1', category: 'RATE_LIMITED',
                                   retry_after: 7.0, field: nil)
    expect(err.details['details']).to eq('limit' => 5)
    expect(err.message).to include('slow down')
  end

  it 'extracts field from the API validation envelope (details.errors[].loc)' do
    body = '{"trace_id":"t1","error":{"type":"VALIDATION","code":"VALIDATION_ERROR","message":"Invalid order payload for broker: assetType: Field required","status":422,"details":{"errors":[{"type":"missing","loc":["assetType"],"msg":"Field required"}]}}}'
    err = described_class.from_api_error(api_error(422, body))
    expect(err).to have_attributes(field: 'assetType', trace_id: 't1', status: 422, code: 'VALIDATION_ERROR')
  end

  it 'extracts field from error.field, details.field, fields[].path and 422 detail[].loc' do
    env = ->(error) { described_class.from_api_error(api_error(422, JSON.generate(error: error, trace_id: 't'))) }
    expect(env.call('message' => 'm', 'field' => 'a', 'details' => { 'field' => 'b' }).field).to eq('a')
    expect(env.call('message' => 'm', 'details' => { 'field' => 'b' }).field).to eq('b')
    expect(env.call('message' => 'm', 'fields' => [{ 'path' => 'order.qty' }]).field).to eq('order.qty')
    expect(env.call('message' => 'm').field).to be_nil
    err = described_class.from_api_error(api_error(422, JSON.generate(detail: [{ loc: %w[body order qty], msg: 'bad' }])))
    expect(err).to have_attributes(status: 422, field: 'body.order.qty')
    expect(err.message).to include('bad')
  end

  it 'surfaces non-envelope bodies and network failures as the same type' do
    err = described_class.from_api_error(api_error(502, '<html>bad gateway</html>'))
    expect(err).to be_a(described_class)
    expect(err).to have_attributes(status: 502, field: nil, code: 'INTERNAL', category: 'INTERNAL', retryable: true)
    expect(err.details['body']).to include('bad gateway')
    net = described_class.from_api_error(FinaticServer::ApiError.new('Connection failed'))
    expect(net).to be_a(described_class)
    expect(net.status).to be_nil
    expect(net.message).to include('Connection failed')
  end

  it 'keeps headers out of the message and cuts a long body' do
    html = "<html>#{'x' * 2000}</html>"
    err = described_class.from_api_error(api_error(502, html, 'Set-Cookie' => 'session=SECRET'))
    expect(err.message).not_to include('SECRET')
    expect(err.message).not_to include('Response headers')
    expect(err.message.length).to be < 600
  end

  it 'reads an HTTP-date Retry-After' do
    date = (Time.now + 30).httpdate
    err = described_class.from_api_error(api_error(503, '{}', 'retry-after' => date))
    expect(err.retry_after).to be_between(25, 31)
  end
end
