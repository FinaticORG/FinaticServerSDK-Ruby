# frozen_string_literal: true

require 'openssl'

RSpec.describe FinaticServer::Webhooks do
  let(:secret) { FIXTURES['secret'] }
  let(:fixture) { FIXTURES['fixtures'].first }

  def at(created_at, offset = 0)
    Time.iso8601(created_at) + offset
  end

  def sign(body, key = 'whsec_test')
    "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', key, body)}"
  end

  def reason_of
    yield
    nil
  rescue FinaticServer::WebhookVerificationError => e
    e.reason
  end

  FIXTURES['fixtures'].each do |fx|
    it "accepts the sender-signed fixture #{fx['name']}" do
      event = described_class.verify(fx['body'], fx['headers'], FIXTURES['secret'], now: at(fx['createdAt']))
      expect(event.event_id).not_to be_empty
      expect(event).to be_known_event_type
      expect(event.sync_summary).to be_a(FinaticServer::FDXSyncSummaryData) if described_class::GROUPED_SYNC_EVENT_RESOURCES.key?(event.event_type)
      expect(described_class.valid_signature?(fx['body'], fx['headers']['Finatic-Signature'], FIXTURES['secret'])).to be(true)
    end
  end

  it 'decodes the grouped-sync summary' do
    fx = FIXTURES['fixtures'].find { |f| f['name'] == 'orders_sync_summary' }
    event = described_class.verify(fx['body'], fx['headers'], secret, now: at(fx['createdAt']))
    expect(event.sync_summary.batch_id).not_to be_nil
    expect(event.sync_summary.result.resource_url).to include('/orders')
  end

  it 'accepts the mirrored X-Finatic-Signature alone, lower-case' do
    headers = { 'x-finatic-signature' => fixture['headers']['X-Finatic-Signature'] }
    expect { described_class.verify(fixture['body'], headers, secret, now: at(fixture['createdAt'])) }.not_to raise_error
  end

  it 'reads Rack env keys' do
    env = { 'HTTP_FINATIC_SIGNATURE' => fixture['headers']['Finatic-Signature'], 'rack.input' => nil }
    expect { described_class.verify(fixture['body'], env, secret, now: at(fixture['createdAt'])) }.not_to raise_error
  end

  {
    'tampered body' => [->(f) { f['body'] + ' ' }, ->(f) { f['headers'] }, '', 'signature_mismatch'],
    'wrong secret' => [->(f) { f['body'] }, ->(f) { f['headers'] }, 'x', 'signature_mismatch'],
    'missing header' => [->(f) { f['body'] }, ->(_) { {} }, '', 'missing_signature'],
    'no prefix' => [->(f) { f['body'] }, ->(f) { { 'Finatic-Signature' => f['headers']['Finatic-Signature'][7..] } }, '', 'invalid_signature_format'],
    'short hex' => [->(f) { f['body'] }, ->(_) { { 'Finatic-Signature' => 'sha256=abcd' } }, '', 'invalid_signature_format']
  }.each do |name, (body, headers, suffix, reason)|
    it "rejects #{name} with #{reason}" do
      got = reason_of { described_class.verify(body.call(fixture), headers.call(fixture), secret + suffix, now: at(fixture['createdAt'])) }
      expect(got).to eq(reason)
    end
  end

  it 'enforces the 300s replay window both ways and honors custom/disabled tolerance' do
    body = fixture['body']
    headers = fixture['headers']
    created = fixture['createdAt']
    expect(reason_of { described_class.verify(body, headers, secret, now: at(created, 301)) }).to eq('timestamp_outside_tolerance')
    expect(reason_of { described_class.verify(body, headers, secret, now: at(created, -301)) }).to eq('timestamp_outside_tolerance')
    expect(reason_of { described_class.verify(body, headers, secret, now: at(created, 299)) }).to be_nil
    expect(reason_of { described_class.verify(body, headers, secret, tolerance: nil) }).to be_nil
    expect(reason_of { described_class.verify(body, headers, secret, tolerance: 0) }).to be_nil
    expect(reason_of { described_class.verify(body, headers, secret, tolerance: 10, now: at(created, 11)) }).to eq('timestamp_outside_tolerance')
  end

  it 'accepts event types newer than the SDK and keeps unknown fields' do
    body = '{"companyAccountId":"c","createdAt":"2026-12-12T15:04:05Z","environment":"live","eventId":"evt_1",' \
           '"eventType":"account.future.thing","resource":{"resourceId":"r","resourceType":"x"},"newField":1}'
    event = described_class.verify(body, { 'Finatic-Signature' => sign(body) }, 'whsec_test', tolerance: nil)
    expect(event).not_to be_known_event_type
    expect(event['newField']).to eq(1)
  end

  {
    'not json' => ['not json', 'invalid_payload'],
    'array' => ['[1,2]', 'invalid_payload'],
    'no createdAt' => ['{"eventId":"e"}', 'missing_timestamp'],
    'bad model' => ['{"createdAt":"2026-12-12T15:04:05Z","eventId":"e"}', 'invalid_payload']
  }.each do |name, (body, reason)|
    it "rejects #{name} with #{reason}" do
      got = reason_of { described_class.verify(body, { 'Finatic-Signature' => sign(body) }, 'whsec_test', now: Time.utc(2026, 12, 12, 15, 4, 5)) }
      expect(got).to eq(reason)
    end
  end

  it 'requires fillsCreated on account.orders.updated summaries' do
    body = '{"companyAccountId":"c","createdAt":"2026-12-12T15:04:05Z","environment":"live","eventId":"evt_1",' \
           '"eventType":"account.orders.updated","resource":{"accountId":"a","grantId":"g","resourceId":"r","resourceType":"orders"},' \
           '"data":{"batchId":"b","origin":"poll","completedAt":"2026-12-12T15:04:05Z","changeCounts":{"created":1,"updated":0,"deleted":0,"unchanged":0},' \
           '"result":{"resourceUrl":"/api/v1/accounts/a/orders","cursor":"c"}}}'
    expect(reason_of { described_class.verify(body, { 'Finatic-Signature' => sign(body) }, 'whsec_test', tolerance: nil) }).to eq('invalid_payload')
  end

  it 'refuses an empty secret and a parsed body' do
    expect { described_class.verify('{}', {}, '') }.to raise_error(ArgumentError)
    expect { described_class.verify({}, {}, 's') }.to raise_error(TypeError)
  end
end
