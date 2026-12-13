# frozen_string_literal: true

# Smoke test against the Prism mock (mock/run.sh server). CI runs it.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'finatic_server'

base = ENV.fetch('FINATIC_BASE_URL', 'http://127.0.0.1:4010')
client = FinaticServer::Client.new(api_key: 'mock-key', base_url: base, max_retries: 0)
token = client.get_token
session = client.start_session
portal_url = client.portal_url(mode: 'dark')
accounts = client.accounts_api.list_accounts.success.data
unless token == 'ott_mock_123' && session.session_id == 'sess_mock_123' &&
       portal_url.include?('mode=dark') && accounts.size == 2
  abort "SMOKE FAIL: #{[token, session.session_id, portal_url, accounts.size].inspect}"
end
puts 'SMOKE OK ruby'
