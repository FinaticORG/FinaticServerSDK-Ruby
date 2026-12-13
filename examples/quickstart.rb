# frozen_string_literal: true

# Quick start: mint a token for a Client SDK, start a session, read accounts.
#
#   FINATIC_API_KEY=fntc_sandbox_... ruby -Ilib examples/quickstart.rb
require 'finatic_server'

client = FinaticServer::Client.new(api_key: ENV.fetch('FINATIC_API_KEY'), environment: 'sandbox')

# Browser/mobile Client SDKs: hand them this 90-second token, never the API key.
puts "one-time token: #{client.get_token}"

# Redirect flow: start a portal session, then send the user to Connect.
client.start_session
puts "send the user to: #{client.portal_url(mode: 'dark')}"

# After account.grant.created, start a session for that portal user and read.
user_id = ENV.fetch('FINATIC_USER_ID', nil)
exit if user_id.nil?

session = client.start_session(user_id: user_id)
abort "session is #{session.status}, not authenticated" unless session.authenticated?

client.accounts_api.list_accounts.success.data.each do |account|
  puts "account #{account[:accountId] || account['accountId']}"
  client.each_position(account[:accountId] || account['accountId']) do |position|
    puts "  position #{position.security_id} #{position.quantity}"
  end
end
