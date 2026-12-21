# frozen_string_literal: true

# Coverage gate: hand-written runtime only. Generated code (api/, models/,
# api_client, configuration, api_model_base, api_error) is excluded.
require 'simplecov'
SimpleCov.start do
  root File.expand_path('..', __dir__)
  add_filter %r{^/tests/}
  add_filter %r{^/lib/finatic_server/(api|models)/}
  add_filter %r{^/lib/finatic_server/(api_client|api_error|api_model_base|configuration)\.rb$}
  enable_coverage :branch
  minimum_coverage line: 96, branch: 80
end

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'finatic_server'
require 'json'

FIXTURES = JSON.parse(File.read(File.expand_path('fixtures/webhook-signature-fixtures.json', __dir__)))

module Helpers
  def envelope(data, meta = nil)
    JSON.generate(success: { data: data, meta: meta }, error: nil, trace_id: 't')
  end

  def json_response(status, body)
    [status, { 'Content-Type' => 'application/json' }, body]
  end

  # A Client whose Faraday stack ends in the test adapter (retry middleware included).
  def stub_client(stubs, api_key: 'key_123', **opts)
    FinaticServer::Client.new(api_key: api_key, base_url: 'https://api.test', max_retries: 0, **opts) do |config|
      config.configure_faraday_connection { |conn| conn.adapter :test, stubs }
    end
  end
end

RSpec.configure do |c|
  c.include Helpers
  c.disable_monkey_patching!
end
