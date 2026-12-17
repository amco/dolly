# frozen_string_literal: true

require 'curb'
require 'dolly/exceptions'

module Dolly
  module Curl
    # Bounded, process-wide pool of ::Curl::Easy handles.
    #
    # Each handle keeps its own keep-alive connection, so the pool size caps the
    # number of sockets (and libcurl resolver threads) Dolly opens, no matter
    # how many threads issue requests. Threads that find the pool exhausted
    # wait up to +timeout+ seconds for a handle.
    #
    # Waiting is first-come, first-served: a returned handle (or a freed slot)
    # is handed directly to the longest-waiting thread, and new arrivals cannot
    # take it while anyone is queued. This keeps tail latency close to the
    # queue length instead of letting unlucky threads starve until timeout.
    #
    # Handles are checked out for a single HTTP exchange only, so nested Dolly
    # calls (e.g. write reconciliation) never hold two handles at once.
    class HandlePool
      DEFAULT_SIZE = 10
      DEFAULT_TIMEOUT = 5

      Waiter = Struct.new(:cond, :handle, :slot) do
        def granted?
          !handle.nil? || slot
        end
      end
      private_constant :Waiter

      attr_reader :size, :timeout

      def initialize(size: DEFAULT_SIZE, timeout: DEFAULT_TIMEOUT)
        @size = Integer(size)
        @timeout = Float(timeout)
        raise ArgumentError, 'pool size must be positive' unless @size.positive?

        @mutex = Mutex.new
        reset_state
      end

      # Takes a handle, waiting in line if the pool is exhausted.
      #
      # With +fresh: true+ the caller always gets a newly created handle (and
      # so a new connection): a reused handle it is given is closed and its
      # slot used to create one. Use it to retry after a dropped connection,
      # when other idle handles may be dead too.
      def checkout(fresh: false)
        handle = @mutex.synchronize do
          reset_state if forked?
          take_without_waiting || wait_for_turn
        end

        return new_handle if handle == :create
        return handle unless fresh

        self.class.close_handle(handle)
        new_handle
      end

      # Returns a healthy handle for reuse. On a retired pool the handle still
      # goes to a thread already waiting here, otherwise it is closed.
      def checkin(handle)
        retired_handle = @mutex.synchronize do
          # A handle checked out before a fork belongs to the parent's pool.
          return if forked?

          if @retired && @waiters.empty?
            @created -= 1
            handle
          else
            hand_off_handle(handle)
            nil
          end
        end
        self.class.close_handle(retired_handle) if retired_handle
        nil
      end

      # Stops reusing handles: idle ones are closed now, checked-out ones when
      # they are checked in. Used when Connection.configure_pool replaces it.
      def retire!
        @mutex.synchronize { @retired = true }
        close_idle
      end

      def retired?
        @mutex.synchronize { @retired }
      end

      def discard(handle)
        owned = @mutex.synchronize do
          next false if forked?

          release_slot
          true
        end
        self.class.close_handle(handle) if owned
        nil
      end

      def close_idle
        handles = @mutex.synchronize do
          if forked?
            # Never close handles inherited from the parent process.
            reset_state
            next []
          end

          idle = @idle
          @idle = []
          @created -= idle.size
          idle
        end
        handles.each { |handle| self.class.close_handle(handle) }
        nil
      end

      def stats
        @mutex.synchronize do
          reset_state if forked?
          {
            size: size,
            created: @created,
            idle: @idle.size,
            in_use: @created - @idle.size,
            waiting: @waiters.size
          }
        end
      end

      # Curb runs each Easy through an implicit Curl::Multi that owns the
      # libcurl connection cache. Easy#close leaves that Multi (and its
      # keep-alive socket) open until GC, so close both.
      def self.close_handle(handle)
        return unless handle

        multi = handle.multi if handle.respond_to?(:multi)
        begin
          handle.close
        rescue StandardError
          nil
        end
        begin
          multi&.close
        rescue StandardError
          nil
        end
        nil
      end

      private

      # Must hold @mutex. Never jumps the queue.
      def take_without_waiting
        return unless @waiters.empty?
        return @idle.pop unless @idle.empty?
        return unless @created < size

        @created += 1
        :create
      end

      # Must hold @mutex. Queues the caller and sleeps until a handle or slot
      # is handed to it, or the timeout passes.
      def wait_for_turn
        waiter = Waiter.new(ConditionVariable.new, nil, false)
        @waiters.push(waiter)
        deadline = monotonic_now + timeout
        done = false

        begin
          until waiter.granted?
            remaining = deadline - monotonic_now
            raise Dolly::PoolTimeoutError.new(size, timeout) if remaining <= 0

            waiter.cond.wait(@mutex, remaining)
          end
          done = true
          waiter.slot ? :create : waiter.handle
        ensure
          abandon(waiter) unless done
        end
      end

      def abandon(waiter)
        @waiters.delete(waiter)
        if waiter.handle
          hand_off_handle(waiter.handle)
        elsif waiter.slot
          release_slot
        end
      end

      def hand_off_handle(handle)
        waiter = @waiters.shift
        if waiter
          waiter.handle = handle
          waiter.cond.signal
        else
          @idle.push(handle)
        end
      end

      def release_slot
        waiter = @waiters.shift
        if waiter
          waiter.slot = true
          waiter.cond.signal
        else
          @created -= 1
        end
      end

      def new_handle
        ::Curl::Easy.new
      rescue Exception # rubocop:disable Lint/RescueException
        @mutex.synchronize { release_slot unless forked? }
        raise
      end

      # After fork the child must not touch the parent's sockets: closing them
      # could shut down (or, for TLS, corrupt) the parent's connections. The
      # inherited handles are abandoned and the child starts an empty pool.
      def forked?
        @pid != Process.pid
      end

      def reset_state
        @pid = Process.pid
        @idle = []
        @waiters = []
        @created = 0
        @retired ||= false
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
