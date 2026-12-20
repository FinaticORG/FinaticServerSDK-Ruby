# frozen_string_literal: true
# Hand-written (not generated).

module FinaticServer
  # Generic auto-pagination over any generated list call.
  module Pagination
    MODES = %i[token offset].freeze

    module_function

    # Lazily yields every row of a paginated list call; pages are fetched only
    # as the Enumerator is consumed. The block fetches ONE page: it receives an
    # opts Hash (:limit and :page_token, or :limit and :offset) to pass to the
    # generated call and returns that call's response envelope.
    #
    #   FinaticServer::Pagination.paginate(limit: 100) { |opts| accounts_api.list_orders('acct_1', opts) }
    #
    # mode :token follows meta.next_page_token; :offset follows meta.next_offset.
    # Stops when meta.has_more is false, the token is empty or repeated, or the
    # offset does not advance. An envelope error raises FinaticAPIError.
    def paginate(mode: :token, limit: nil, &fetch)
      raise ArgumentError, 'paginate needs a block that fetches one page' unless fetch
      raise ArgumentError, "mode must be one of #{MODES.join(', ')}" unless MODES.include?(mode)

      Enumerator.new do |yielder|
        cursor = nil
        loop do
          opts = {}
          opts[:limit] = limit if limit
          if mode == :token
            opts[:page_token] = cursor if cursor
          elsif cursor
            opts[:offset] = cursor
          end
          rows, meta = unwrap(fetch.call(opts))
          rows.each { |row| yielder << row }
          following = next_cursor(mode, meta, cursor)
          break if following.nil?

          cursor = following
        end
      end
    end

    def unwrap(envelope)
      raise FinaticAPIError.from_envelope(envelope.error, trace_id: envelope.trace_id) if envelope.error

      success = envelope.success
      [Array(success&.data), success&.meta || {}]
    end

    def next_cursor(mode, meta, current)
      return nil unless meta_value(meta, 'has_more')

      if mode == :token
        token = meta_value(meta, 'next_page_token')
        token.is_a?(String) && !token.empty? && token != current ? token : nil
      else
        offset = meta_value(meta, 'next_offset')
        offset.is_a?(Integer) && offset > (current || 0) ? offset : nil
      end
    end

    # meta is the generated PageMeta on typed list calls, a Hash elsewhere.
    def meta_value(meta, key)
      return meta.public_send(key) if !meta.is_a?(Hash) && meta.respond_to?(key)
      return nil unless meta.respond_to?(:[])

      meta[key] || meta[key.to_sym]
    end
  end
end
