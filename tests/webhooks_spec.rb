# frozen_string_literal: true

require 'openssl'

RSpec.describe FinaticServer::Webhooks do
  let(:secret) { FIXTURES['secret'] }

  def sign(body, key = 'whsec_test')
    "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', key, body)}"
  end

  def reason_of
    yield
    nil
  rescue FinaticServer::WebhookVerificationError => e
    e.reason
  end

  # Apply a shared-fixture case's tampering to a delivery.
  def build_delivery(kase)
    fx = FIXTURES['fixtures'].find { |f| f['name'] == kase['fixture'] }
    headers = fx['headers'].dup
    (kase['removeHeaders'] || []).each { |h| headers.delete(h) }
    (kase['setHeaders'] || {}).each { |k, v| headers[k] = v }
    case kase['headerNameCase']
    when 'lower' then headers = headers.transform_keys(&:downcase)
    when 'upper' then headers = headers.transform_keys(&:upcase)
    end
    [fx['body'] + (kase['bodySuffix'] || ''), headers]
  end

  FIXTURES['cases'].each do |kase|
    it "shared case #{kase['name']} -> #{kase['expect']}" do
      body, headers = build_delivery(kase)
      secrets = kase['secrets']
      secrets = secrets.first if secrets.length == 1
      got = reason_of do
        event = described_class.verify(body, headers, secrets, tolerance: kase['tolerance'], now: kase['now'])
        expect(event.event_id).not_to be_empty
      end
      expect(got).to eq(kase['expect'] == 'ok' ? nil : kase['expect'])
    end
  end

  it 'accepts a late delivery (week-old event) using the default tolerance' do
    fx = FIXTURES['fixtures'].first
    event = described_class.verify(fx['body'], fx['headers'], secret, now: fx['sentAt'])
    expect(event).to be_known_event_type
    expect(described_class.valid_signature?(fx['body'], fx['headers']['Finatic-Signature'], secret)).to be(true)
  end

  it 'reads Rack env keys' do
    fx = FIXTURES['fixtures'].first
    env = {
      'HTTP_FINATIC_SIGNATURE' => fx['headers']['Finatic-Signature'],
      'HTTP_FINATIC_SIGNATURE_TIMESTAMP' => fx['headers']['Finatic-Signature-Timestamp'],
      'HTTP_FINATIC_SIGNATURE_V2' => fx['headers']['Finatic-Signature-V2'],
      'rack.input' => nil
    }
    expect { described_class.verify(fx['body'], env, secret, now: fx['sentAt']) }.not_to raise_error
  end

  it 'accepts event types newer than the SDK and keeps unknown fields' do
    body = '{"companyAccountId":"c","createdAt":"2026-12-12T15:04:05Z","environment":"live","eventId":"evt_1",' \
           '"eventType":"account.future.thing","resource":{"resourceId":"r","resourceType":"x"},"newField":1}'
    event = described_class.verify(body, { 'Finatic-Signature' => sign(body) }, 'whsec_test')
    expect(event).not_to be_known_event_type
    expect(event['newField']).to eq(1)
  end

  {
    'not json' => ['not json', 'invalid_payload'],
    'array' => ['[1,2]', 'invalid_payload'],
    'bad model' => ['{"createdAt":"2026-12-12T15:04:05Z","eventId":"e"}', 'invalid_payload']
  }.each do |name, (body, reason)|
    it "rejects #{name} with #{reason}" do
      expect(reason_of { described_class.verify(body, { 'Finatic-Signature' => sign(body) }, 'whsec_test') }).to eq(reason)
    end
  end

  it 'keeps decimals exact in the verified body' do
    body = '{"companyAccountId":"c","createdAt":"2026-12-12T15:04:05Z","environment":"live","eventId":"evt_1",' \
           '"eventType":"account.position.updated","resource":{"resourceId":"r","resourceType":"positions"},' \
           '"data":{"quantity":0.000000000000000001,"count":3}}'
    event = described_class.verify(body, { 'Finatic-Signature' => sign(body) }, 'whsec_test')
    expect(event.data['quantity']).to eq(BigDecimal('0.000000000000000001'))
    expect(event.data['count']).to eq(3)
  end

  it 'refuses an empty secret and a parsed body' do
    expect { described_class.verify('{}', {}, '') }.to raise_error(ArgumentError)
    expect { described_class.verify('{}', {}, []) }.to raise_error(ArgumentError)
    expect { described_class.verify({}, {}, 's') }.to raise_error(TypeError)
  end
end
