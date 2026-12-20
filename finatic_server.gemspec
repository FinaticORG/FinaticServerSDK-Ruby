# frozen_string_literal: true

require_relative 'lib/finatic_server/version'

Gem::Specification.new do |s|
  s.name        = 'finatic_server'
  s.version     = FinaticServer::VERSION
  s.platform    = Gem::Platform::RUBY
  s.authors     = ['Finatic']
  s.homepage    = 'https://github.com/FinaticORG/FinaticServerSDK-Ruby'
  s.summary     = 'Finatic server SDK for Ruby'
  s.description = 'Embed Finatic in your backend: sessions, Connect portal URLs, account data, ' \
                  'orders, safe retries, pagination and webhook verification.'
  s.license     = 'Apache-2.0'
  s.required_ruby_version = '>= 3.1'
  s.metadata = {
    'homepage_uri' => s.homepage,
    'source_code_uri' => s.homepage,
    'changelog_uri' => "#{s.homepage}/blob/main/CHANGELOG.md",
    'documentation_uri' => 'https://finatic.dev/docs',
    'rubygems_mfa_required' => 'true'
  }

  s.add_dependency 'bigdecimal', '>= 3.1'
  s.add_dependency 'faraday', '>= 2.0', '< 3.0'
  s.add_dependency 'faraday-multipart', '~> 1.0'
  s.add_dependency 'marcel', '>= 1', '< 3'

  s.files = Dir['lib/**/*.rb'] + %w[README.md CHANGELOG.md LICENSE NOTICE]
  s.require_paths = ['lib']
end
