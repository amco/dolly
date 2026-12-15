# frozen_string_literal: true

require 'test_helper'

class Dolly::Curl::HandlePoolTest < Test::Unit::TestCase
  setup do
    @pool = Dolly::Curl::HandlePool.new(size: 2, timeout: 0.2)
  end

  teardown do
    @pool.close_idle
  end

  test 'creates handles lazily up to the pool size' do
    assert_equal 0, @pool.stats[:created]

    a = @pool.checkout
    b = @pool.checkout

    assert_instance_of Curl::Easy, a
    refute_same a, b
    assert_equal({ size: 2, created: 2, idle: 0, in_use: 2, waiting: 0 }, @pool.stats)
  ensure
    [a, b].compact.each { |h| @pool.checkin(h) }
  end

  test 'reuses checked-in handles' do
    handle = @pool.checkout
    @pool.checkin(handle)

    assert_same handle, @pool.checkout
    assert_equal 1, @pool.stats[:created]
  ensure
    @pool.checkin(handle)
  end

  test 'raises PoolTimeoutError when exhausted for longer than the timeout' do
    held = 2.times.map { @pool.checkout }

    error = assert_raises(Dolly::PoolTimeoutError) { @pool.checkout }
    assert_equal 2, error.size
    assert_match(/pool size: 2/, error.message)
  ensure
    held&.each { |h| @pool.checkin(h) }
  end

  test 'a waiting thread gets a handle once one is checked in' do
    held = 2.times.map { @pool.checkout }
    waiter = Thread.new { @pool.checkout }
    wait_until { @pool.stats[:waiting] == 1 }

    @pool.checkin(held.first)

    assert_same held.first, waiter.value
  ensure
    @pool.checkin(held.last) if held
    @pool.checkin(waiter.value) if waiter
  end

  test 'discard closes the handle and its multi and frees the slot' do
    handle = @pool.checkout
    multi = Curl::Multi.new
    handle.stubs(:multi).returns(multi)
    handle.expects(:close).once
    multi.expects(:close).once

    @pool.discard(handle)

    assert_equal({ size: 2, created: 0, idle: 0, in_use: 0, waiting: 0 }, @pool.stats)
  end

  test 'discard ignores errors while closing' do
    handle = @pool.checkout
    handle.stubs(:close).raises(StandardError, 'broken handle')

    assert_nil @pool.discard(handle)
    assert_equal 0, @pool.stats[:created]
  end

  test 'close_idle closes idle handles only' do
    idle = @pool.checkout
    busy = @pool.checkout
    @pool.checkin(idle)
    idle.expects(:close).once

    @pool.close_idle

    assert_equal({ size: 2, created: 1, idle: 0, in_use: 1, waiting: 0 }, @pool.stats)
  ensure
    @pool.checkin(busy)
  end

  test 'caps concurrent handles across many threads' do
    seen = Queue.new

    threads = 20.times.map do
      Thread.new do
        handle = @pool.checkout
        seen << handle.object_id
        sleep 0.005
        @pool.checkin(handle)
      end
    end
    threads.each(&:join)

    ids = []
    ids << seen.pop until seen.empty?
    assert_operator ids.uniq.size, :<=, 2
    assert_equal 2, @pool.stats[:idle]
  end

  test 'after fork the child abandons inherited handles' do
    inherited = @pool.checkout
    @pool.checkin(inherited)
    inherited.expects(:close).never

    child_pid = Process.pid + 1
    Process.stubs(:pid).returns(child_pid)
    fresh = @pool.checkout

    refute_same inherited, fresh
    assert_equal({ size: 2, created: 1, idle: 0, in_use: 1, waiting: 0 }, @pool.stats)
  ensure
    Process.unstub(:pid)
  end

  test 'waiting threads are served in arrival order' do
    pool = Dolly::Curl::HandlePool.new(size: 1, timeout: 2)
    held = pool.checkout
    served = Queue.new

    waiters = 5.times.map do |i|
      t = Thread.new do
        handle = pool.checkout
        served << i
        pool.checkin(handle)
      end
      wait_until { pool.stats[:waiting] == i + 1 }
      t
    end

    pool.checkin(held)
    waiters.each(&:join)

    order = []
    order << served.pop until served.empty?
    assert_equal [0, 1, 2, 3, 4], order
  ensure
    pool&.close_idle
  end

  test 'a new arrival cannot take a returned handle ahead of a queued thread' do
    pool = Dolly::Curl::HandlePool.new(size: 1, timeout: 2)
    held = pool.checkout
    waiter = Thread.new { pool.checkout }
    wait_until { pool.stats[:waiting] == 1 }

    pool.checkin(held)
    # The handle is already reserved for the waiter, so a newcomer must queue.
    pool.instance_variable_set(:@timeout, 0.05)
    assert_raises(Dolly::PoolTimeoutError) { pool.checkout }
    assert_same held, waiter.value
  ensure
    pool&.checkin(waiter.value) if waiter
    pool&.close_idle
  end

  test 'a discarded handle frees its slot for the next waiter' do
    pool = Dolly::Curl::HandlePool.new(size: 1, timeout: 2)
    held = pool.checkout
    waiter = Thread.new { pool.checkout }
    wait_until { pool.stats[:waiting] == 1 }

    pool.discard(held)
    fresh = waiter.value

    refute_same held, fresh
    assert_equal({ size: 1, created: 1, idle: 0, in_use: 1, waiting: 0 }, pool.stats)
  ensure
    pool&.checkin(fresh) if fresh
    pool&.close_idle
  end

  test 'a killed waiter leaves the queue without leaking the pool slot' do
    pool = Dolly::Curl::HandlePool.new(size: 1, timeout: 2)
    held = pool.checkout
    doomed = Thread.new { pool.checkout }
    wait_until { pool.stats[:waiting] == 1 }

    doomed.kill
    doomed.join
    pool.checkin(held)

    assert_equal({ size: 1, created: 1, idle: 1, in_use: 0, waiting: 0 }, pool.stats)
    assert_same held, pool.checkout
  ensure
    pool&.checkin(held) if held
    pool&.close_idle
  end

  test 'a timed out waiter leaves the queue' do
    held = 2.times.map { @pool.checkout }

    assert_raises(Dolly::PoolTimeoutError) { @pool.checkout }
    assert_equal 0, @pool.stats[:waiting]
  ensure
    held&.each { |h| @pool.checkin(h) }
  end

  test 'checkout fresh replaces an idle handle with a new one' do
    idle = @pool.checkout
    @pool.checkin(idle)
    idle.expects(:close).once

    fresh = @pool.checkout(fresh: true)

    refute_same idle, fresh
    assert_equal({ size: 2, created: 1, idle: 0, in_use: 1, waiting: 0 }, @pool.stats)
  ensure
    @pool.checkin(fresh) if fresh
  end

  test 'close_idle and stats never touch handles inherited across fork' do
    inherited = @pool.checkout
    @pool.checkin(inherited)
    inherited.expects(:close).never
    child_pid = Process.pid + 1
    Process.stubs(:pid).returns(child_pid)

    @pool.close_idle

    assert_equal({ size: 2, created: 0, idle: 0, in_use: 0, waiting: 0 }, @pool.stats)
  ensure
    Process.unstub(:pid)
  end

  test 'retire! closes idle handles and closes handles checked in later' do
    idle = @pool.checkout
    busy = @pool.checkout
    @pool.checkin(idle)
    idle.expects(:close).once
    busy.expects(:close).once

    @pool.retire!
    @pool.checkin(busy)

    assert @pool.retired?
    assert_equal({ size: 2, created: 0, idle: 0, in_use: 0, waiting: 0 }, @pool.stats)
  end

  test 'a retired pool still serves threads already waiting on it' do
    pool = Dolly::Curl::HandlePool.new(size: 1, timeout: 2)
    held = pool.checkout
    waiter = Thread.new { pool.checkout }
    wait_until { pool.stats[:waiting] == 1 }

    pool.retire!
    pool.checkin(held)

    assert_same held, waiter.value
  ensure
    pool&.checkin(held) if held
  end

  test 'rejects a non-positive size' do
    assert_raises(ArgumentError) { Dolly::Curl::HandlePool.new(size: 0) }
  end

  private

  def wait_until(timeout: 2)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      raise 'condition not met in time' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
  end
end
