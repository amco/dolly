# frozen_string_literal: true

require 'curb'
require 'dolly/cgi_escape'
require 'dolly/curl/stale_connection'
require 'dolly/curl/handle_pool'
require 'dolly/curl/response'
require 'dolly/curl/write_reconciler'

module Dolly
  module Curl
    # Pooled Curb transport with stale-connection handling.
    #
    # Each request checks a ::Curl::Easy handle out of a bounded, process-wide
    # HandlePool for a single HTTP exchange, snapshots the result into a
    # Response, and checks the handle back in. Handles that fail are closed
    # instead of being returned. Safe reads are retried once and ambiguous
    # writes are delegated to WriteReconciler.
    #
    # Pool size and wait timeout come from DOLLY_POOL_SIZE / DOLLY_POOL_TIMEOUT,
    # or from Dolly::Curl::Connection.configure_pool(size:, timeout:).
    #
    # +reader+ must respond to:
    # - fetch_document(doc_id) -> Hash or nil
    # - fetch_documents_by_ids(ids) -> Hash keyed by id
    class Connection
      MAX_STALE_RETRIES = 1
      READ_ONLY_POST_SUFFIXES = %w[/_find /_all_docs].freeze

      @pool_mutex = Mutex.new

      class << self
        def pool
          @pool || @pool_mutex.synchronize { @pool ||= build_default_pool }
        end

        # Replaces the shared pool. The old pool is retired: its idle handles
        # are closed now, and handles in use are closed when checked back in
        # (or handed to threads already waiting on it).
        def configure_pool(size: HandlePool::DEFAULT_SIZE, timeout: HandlePool::DEFAULT_TIMEOUT)
          new_pool = HandlePool.new(size: size, timeout: timeout)
          old_pool = @pool_mutex.synchronize do
            previous = @pool
            @pool = new_pool
            previous
          end
          old_pool&.retire!
          new_pool
        end

        def pool_stats
          pool.stats
        end

        private

        def build_default_pool
          size = ENV.fetch('DOLLY_POOL_SIZE', HandlePool::DEFAULT_SIZE)
          timeout = ENV.fetch('DOLLY_POOL_TIMEOUT', HandlePool::DEFAULT_TIMEOUT)
          HandlePool.new(size: size, timeout: timeout)
        rescue ArgumentError, TypeError => e
          raise ArgumentError, "invalid DOLLY_POOL_SIZE/DOLLY_POOL_TIMEOUT: #{e.message}"
        end
      end

      attr_reader :db_name, :reader

      def initialize(db_name:, reader:, reconciler: nil, pool: nil)
        @db_name = db_name
        @reader = reader
        @reconciler = reconciler
        @pool = pool
      end

      # +fresh+ forces a new connection; used when retrying after a dropped one.
      def request(method, uri, data = nil, retries = 0, fresh: false, &block)
        perform(method, uri, data, fresh: fresh, &block)
      rescue *StaleConnection::ERRORS => error
        if safe_to_retry?(method, uri)
          raise error if retries >= MAX_STALE_RETRIES

          return request(method, uri, data, retries + 1, fresh: true, &block)
        end

        reconciler.reconcile(method, uri, data, error, &block)
      end

      # Runs one HTTP exchange on a pooled handle and returns a Response.
      # The handle is reused only if the exchange completed; on any error
      # (including Thread#kill) it is closed so a broken connection never
      # goes back to the pool. +fresh: true+ skips idle handles, so a retry
      # after a dropped connection never lands on another stale one.
      def perform(method, uri, data = nil, fresh: false, &block)
        current_pool = pool
        handle = current_pool.checkout(fresh: fresh)
        completed = false

        begin
          prepare_handle(handle, uri, &block)
          dispatch_http(handle, method, data)
          response = Response.from(handle)
          completed = true
        ensure
          completed ? current_pool.checkin(handle) : current_pool.discard(handle)
        end

        response
      end

      def pool
        @pool || Connection.pool
      end

      private

      def reconciler
        @reconciler ||= WriteReconciler.new(
          transport: self,
          reader: reader,
          db_name: db_name
        )
      end

      def prepare_handle(handle, uri)
        multi = handle.multi
        handle.reset
        handle.multi = multi if multi
        handle.url = uri.to_s
        handle.headers['Content-Type'] = 'application/json'
        handle.headers['Accept'] = 'application/json'
        yield handle if block_given?
        handle
      end

      def dispatch_http(handle, method, data)
        case method.to_sym
        when :head then handle.http_head
        when :delete then handle.http_delete
        when :get then http_get(handle, data)
        when :post then handle.http_post(payload_json(data))
        when :put then handle.http_put(payload_json(data))
        else
          raise ArgumentError, "unsupported HTTP method: #{method}"
        end
      end

      def http_get(handle, data)
        apply_get_query!(handle, data)
        handle.http_get
      end

      def payload_json(data)
        return data if data.is_a?(String)

        data.to_json
      end

      def apply_get_query!(handle, data)
        return if data.nil? || data.empty?

        query = data.map do |key, value|
          "#{CGI.escape(key.to_s)}=#{CGI.escape(value.to_s)}"
        end.join('&')
        separator = handle.url.include?('?') ? '&' : '?'
        handle.url = "#{handle.url}#{separator}#{query}"
      end

      def safe_to_retry?(method, uri)
        case method.to_sym
        when :get, :head
          true
        when :post
          read_only_post?(uri)
        else
          false
        end
      end

      def read_only_post?(uri)
        READ_ONLY_POST_SUFFIXES.any? { |suffix| uri.path.end_with?(suffix) }
      end
    end
  end
end
