# frozen_string_literal: true
# Hand-written (not generated).

module FinaticServer
  # Raised while paginating when meta.has_more is true but the next cursor is
  # missing, empty, repeats an earlier page or does not advance: stopping
  # there would return a truncated list that looks complete.
  # Its +code+ is PAGINATION_STALLED (shared by every Finatic SDK).
  class PaginationError < FinaticAPIError
    CODE = 'PAGINATION_STALLED'

    def initialize(message = nil, **opts)
      super(message, **{ code: CODE }.merge(opts))
    end
  end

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
    # Stops when meta.has_more is false. Raises PaginationError when has_more is
    # true but the token is missing, empty or repeats any earlier page (A-B-A
    # loops included), or the offset is missing or does not advance. An
    # envelope error raises FinaticAPIError.
    def paginate(mode: :token, limit: nil, &fetch)
      raise ArgumentError, 'paginate needs a block that fetches one page' unless fetch
      raise ArgumentError, "mode must be one of #{MODES.join(', ')}" unless MODES.include?(mode)

      Enumerator.new do |yielder|
        cursor = nil
        seen = {}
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
          break unless meta_value(meta, 'has_more')

          cursor = next_cursor(mode, meta, cursor, seen)
        end
      end
    end

    def unwrap(envelope)
      raise FinaticAPIError.from_envelope(envelope.error, trace_id: envelope.trace_id) if envelope.error

      success = envelope.success
      data = success&.data
      rows = if data.nil? then []
             elsif data.is_a?(Array) then data
             else [data]
             end
      [rows, success&.meta || {}]
    end

    def next_cursor(mode, meta, current, seen)
      if mode == :token
        token = meta_value(meta, 'next_page_token')
        raise PaginationError, 'list has more rows but no next_page_token' unless token.is_a?(String) && !token.empty?
        raise PaginationError, 'next_page_token repeats an earlier page' if seen.key?(token) || token == current

        seen[token] = true
        token
      else
        offset = meta_value(meta, 'next_offset')
        raise PaginationError, 'list has more rows but no next_offset' unless offset.is_a?(Integer)
        raise PaginationError, 'next_offset does not advance' unless offset > (current || 0)

        offset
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
