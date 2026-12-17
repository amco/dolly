# frozen_string_literal: true

module Dolly
  module Curl
    # Snapshot of a finished HTTP exchange, so the ::Curl::Easy handle can go
    # back to the pool before the response is parsed.
    Response = Struct.new(:status, :body_str, :header_str, keyword_init: true) do
      def self.from(handle)
        new(status: handle.status, body_str: handle.body_str, header_str: handle.header_str)
      end
    end
  end
end
