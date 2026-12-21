# frozen_string_literal: true
# Hand-written (not generated).

require 'json'
require 'uri'

module FinaticServer
  # Connect portal URL options.
  module Portal
    module_function

    # Apply options to a portal URL returned by the API.
    #
    # theme: preset name, or a Hash (custom theme, sent as base64 JSON)
    # brokers: broker ids; kind: "broker" | "exchange"; asset_classes,
    # capabilities: AND filters; stage: any of "production", "beta", "alpha";
    # email: prefill; mode: "light" | "dark".
    def build_url(portal_url, theme: nil, brokers: nil, kind: nil, asset_classes: nil, asset_types: nil,
                  capabilities: nil, stage: nil, email: nil, mode: nil)
      uri = URI.parse(portal_url.to_s)
      # The URL is a secret, so the error never quotes it.
      raise ArgumentError, 'finatic: invalid portal URL received from API' unless uri.scheme && uri.host

      params = URI.decode_www_form(uri.query || '')
      set = lambda do |key, value|
        params.reject! { |k, _| k == key }
        params << [key, value]
      end
      if theme.is_a?(Hash)
        set.call('theme', 'custom')
        set.call('themeObject', [JSON.generate(theme)].pack('m0'))
      elsif theme && !theme.to_s.empty?
        set.call('theme', theme.to_s)
      end
      set.call('brokers', [JSON.generate(Array(brokers))].pack('m0')) if brokers && !brokers.empty?
      set.call('type', kind.to_s) if kind
      classes = dedupe(Array(asset_classes) + Array(asset_types))
      set.call('asset_classes', classes.join(',')) unless classes.empty?
      caps = dedupe(Array(capabilities))
      set.call('functional_capabilities', caps.join(',')) unless caps.empty?
      set.call('stage', Array(stage).join(',')) if stage && !Array(stage).empty?
      set.call('email', email) if email
      set.call('mode', mode.to_s) if mode
      uri.query = URI.encode_www_form(params)
      uri.to_s
    rescue URI::InvalidURIError
      raise ArgumentError, 'finatic: invalid portal URL received from API'
    end

    def dedupe(values)
      values.map { |v| v.to_s.strip }.reject(&:empty?).uniq
    end
  end
end
