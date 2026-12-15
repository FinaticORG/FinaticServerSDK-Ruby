# frozen_string_literal: true
# Hand-written (not generated).

require 'securerandom'

module FinaticServer
  # Identifies this SDK in the X-Finatic-SDK header.
  SDK_NAME = 'finatic_server'
  # Sent on every request as "<SDK_NAME>/<VERSION>" so Finatic can see which
  # SDK versions are in use. It carries no user data.
  SDK_HEADER_NAME = 'X-Finatic-SDK'
  SDK_HEADER_VALUE = "#{SDK_NAME}/#{VERSION}".freeze

  # A random Idempotency-Key for order place/modify/cancel calls.
  def self.new_idempotency_key
    SecureRandom.uuid
  end
end
