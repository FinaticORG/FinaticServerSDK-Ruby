# frozen_string_literal: true
# Hand-written (not generated).

module FinaticServer
  # The generated Configuration holds the API key and session id in api_key.
  # Its inspect (p, pp, consoles, error reporters) prints neither.
  class Configuration
    def inspect
      "#<#{self.class.name} scheme=#{scheme.inspect} host=#{host.inspect} base_path=#{base_path.inspect} " \
        "api_key=[REDACTED: #{api_key.keys.sort.join(', ')}] debugging=#{debugging.inspect}>"
    end
    alias to_s inspect

    def pretty_print(q) = q.text(inspect)
  end
end
