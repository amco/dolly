# frozen_string_literal: true

require 'test_helper'

class Dolly::Curl::ConnectionTest < Test::Unit::TestCase
  DOC_URI = URI('http://localhost:5984/test/doc')

  setup do
    @reader = Object.new
    def @reader.fetch_document(*)
      nil
    end

    def @reader.fetch_documents_by_ids(*)
      {}
    end

    @pool = Dolly::Curl::HandlePool.new(size: 2, timeout: 0.2)
    @curl = Dolly::Curl::Connection.new(db_name: 'test', reader: @reader, pool: @pool)
  end

  teardown do
    @pool.close_idle
  end

  test 'perform returns a response snapshot and checks the handle back in' do
    stub_request(:get, DOC_URI.to_s).to_return(status: 200, body: '{"ok":true}')

    response = @curl.perform(:get, DOC_URI)

    assert_instance_of Dolly::Curl::Response, response
    assert_equal 200, response.status.to_i
    assert_equal '{"ok":true}', response.body_str
    assert_equal({ size: 2, created: 1, idle: 1, in_use: 0, waiting: 0 }, @pool.stats)
  end

  test 'sequential requests reuse the same pooled handle' do
    stub_request(:get, DOC_URI.to_s).to_return(status: 200, body: '{}')
    handles = []
    @curl.stubs(:dispatch_http).with { |handle, *_| handles << handle }

    3.times { @curl.perform(:get, DOC_URI) }

    assert_equal 1, handles.map(&:object_id).uniq.size
    assert_equal 1, @pool.stats[:created]
  end

  test 'perform discards the handle when the request fails' do
    handle = Curl::Easy.new
    @pool.stubs(:checkout).returns(handle)
    @pool.expects(:discard).with(handle).once
    @pool.expects(:checkin).never
    @curl.stubs(:dispatch_http).raises(Curl::Err::GotNothingError)

    assert_raises(Curl::Err::GotNothingError) { @curl.perform(:get, DOC_URI) }
  end

  test 'perform frees the pool slot after a failure' do
    @curl.stubs(:dispatch_http).raises(Curl::Err::RecvError)

    3.times { assert_raises(Curl::Err::RecvError) { @curl.perform(:get, DOC_URI) } }

    assert_equal({ size: 2, created: 0, idle: 0, in_use: 0, waiting: 0 }, @pool.stats)
  end

  test 'prepare_handle keeps the implicit multi across reset' do
    curl_easy = Curl::Easy.new
    multi = Curl::Multi.new
    curl_easy.multi = multi

    prepared = @curl.send(:prepare_handle, curl_easy, DOC_URI)

    assert_same curl_easy, prepared
    assert_same multi, prepared.multi
  end

  test 'connections share the process-wide pool by default' do
    a = Dolly::Curl::Connection.new(db_name: 'a', reader: @reader)
    b = Dolly::Curl::Connection.new(db_name: 'b', reader: @reader)

    assert_same Dolly::Curl::Connection.pool, a.pool
    assert_same a.pool, b.pool
  end

  test 'retries once after a stale connection error on get' do
    response = build_curl_response(status: 200, body: '{"ok":true}')

    @curl.stubs(:perform)
      .raises(Curl::Err::GotNothingError)
      .then.returns(response)

    result = @curl.request(:get, DOC_URI, {})

    assert_equal response, result
  end

  test 'raises after stale connection retries are exhausted on get' do
    @curl.expects(:perform).twice.raises(Curl::Err::RecvError)

    assert_raises(Curl::Err::RecvError) do
      @curl.request(:get, DOC_URI, {})
    end
  end

  test 'retries once after SendError on read-only post' do
    response = build_curl_response(status: 200, body: '{"docs":[]}')

    @curl.stubs(:perform)
      .raises(Curl::Err::SendError)
      .then.returns(response)

    result = @curl.request(
      :post,
      URI('http://localhost:5984/test/_find'),
      { selector: { type: 'doc' } }
    )

    assert_equal response, result
  end

  test 'retries once after PartialFileError on _all_docs post' do
    response = build_curl_response(status: 200, body: '{"rows":[]}')

    @curl.stubs(:perform)
      .raises(Curl::Err::PartialFileError)
      .then.returns(response)

    result = @curl.request(
      :post,
      URI('http://localhost:5984/test/_all_docs'),
      { keys: ['doc/1'] }
    )

    assert_equal response, result
  end

  test 'stale connection retry runs on a fresh curl handle' do
    stub_request(:get, DOC_URI.to_s).to_return(status: 200, body: '{"ok":true}')
    handles = []
    @curl.stubs(:dispatch_http).with do |handle, *_|
      handles << handle
      raise Curl::Err::GotNothingError if handles.size == 1

      true
    end

    @curl.request(:get, DOC_URI, {})

    assert_equal 2, handles.size
    refute_same handles[0], handles[1]
    assert_equal 1, @pool.stats[:created]
  end

  test 'stale connection retry skips idle handles that may also be dead' do
    stub_request(:get, DOC_URI.to_s).to_return(status: 200, body: '{"ok":true}')
    pool = Dolly::Curl::HandlePool.new(size: 3, timeout: 1)
    curl = Dolly::Curl::Connection.new(db_name: 'test', reader: @reader, pool: pool)
    idle = 3.times.map { pool.checkout }
    idle.each { |h| pool.checkin(h) }
    handles = []
    curl.stubs(:dispatch_http).with do |handle, *_|
      handles << handle
      raise Curl::Err::GotNothingError if handles.size == 1

      true
    end

    curl.request(:get, DOC_URI, {})

    assert_equal 2, handles.size
    assert_includes idle, handles[0]
    refute_includes idle, handles[1]
    # The failed handle was discarded; the retry's new handle took the slot of
    # the idle one it replaced and went back to the pool.
    assert_equal({ size: 3, created: 2, idle: 2, in_use: 0, waiting: 0 }, pool.stats)
  ensure
    pool&.close_idle
  end

  test 'configure_pool retires the previous pool' do
    old_pool = Dolly::Curl::Connection.pool
    new_pool = Dolly::Curl::Connection.configure_pool(size: 3, timeout: 1)

    assert old_pool.retired?
    refute new_pool.retired?
    assert_same new_pool, Dolly::Curl::Connection.pool
  ensure
    Dolly::Curl::Connection.instance_variable_set(:@pool, nil)
    new_pool&.retire!
  end

  test 'an invalid DOLLY_POOL_SIZE raises a descriptive error' do
    previous = Dolly::Curl::Connection.instance_variable_get(:@pool)
    Dolly::Curl::Connection.instance_variable_set(:@pool, nil)
    ENV['DOLLY_POOL_SIZE'] = 'lots'

    error = assert_raises(ArgumentError) { Dolly::Curl::Connection.pool }
    assert_match(/DOLLY_POOL_SIZE/, error.message)
  ensure
    ENV.delete('DOLLY_POOL_SIZE')
    Dolly::Curl::Connection.instance_variable_set(:@pool, previous)
  end

  test 'perform raises for unsupported http methods' do
    error = assert_raises(ArgumentError) do
      @curl.send(:perform, :patch, URI('http://localhost:5984/test/doc'), {})
    end

    assert_match(/unsupported HTTP method/, error.message)
  end

  test 'apply_get_query! is a no-op for nil or empty data' do
    curl = Curl::Easy.new
    curl.url = 'http://localhost:5984/test/doc'

    @curl.send(:apply_get_query!, curl, nil)
    assert_equal 'http://localhost:5984/test/doc', curl.url

    @curl.send(:apply_get_query!, curl, {})
    assert_equal 'http://localhost:5984/test/doc', curl.url
  end

  test 'apply_get_query! appends encoded query parameters' do
    curl = Curl::Easy.new
    curl.url = 'http://localhost:5984/test/doc'

    @curl.send(:apply_get_query!, curl, { 'a' => '1', :b => 'two' })

    assert_equal 'http://localhost:5984/test/doc?a=1&b=two', curl.url
  end

  test 'apply_get_query! uses ampersand when url already has query string' do
    curl = Curl::Easy.new
    curl.url = 'http://localhost:5984/test/doc?rev=1'

    @curl.send(:apply_get_query!, curl, { include_docs: true })

    assert_equal 'http://localhost:5984/test/doc?rev=1&include_docs=true', curl.url
  end

  test 'payload_json returns strings unchanged' do
    payload = '{"ok":true}'

    assert_equal payload, @curl.send(:payload_json, payload)
  end

  test 'payload_json encodes hashes as json' do
    assert_equal '{"ok":true}', @curl.send(:payload_json, ok: true)
  end

  test 'put raises AmbiguousWriteError and does not blind retry' do
    put_uri = URI('http://localhost:5984/test/doc%2F1')
    put_calls = 0

    @curl.stubs(:perform).with do |method, *_|
      put_calls += 1 if method.to_sym == :put
      true
    end.raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_document).returns(nil)

    error = assert_raises(Dolly::AmbiguousWriteError) do
      @curl.request(:put, put_uri, { _id: 'doc/1', _rev: '1-abc', foo: 'bar' })
    end

    assert_equal 1, put_calls
    assert_equal :put, error.method
    assert_equal put_uri, error.uri
    assert_kind_of Curl::Err::RecvError, error.cause
  end

  test 'put reconciles when committed document matches payload' do
    put_uri = URI('http://localhost:5984/test/doc%2F1')
    payload = { _id: 'doc/1', foo: 'bar' }
    stored = { _id: 'doc/1', _rev: '2-new', foo: 'bar' }

    @curl.stubs(:perform).raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_document).returns(stored)

    result = @curl.request(:put, put_uri, payload)

    assert_equal({ ok: true, id: 'doc/1', rev: '2-new' }, result)
  end

  test 'put retries once when create never landed' do
    put_uri = URI('http://localhost:5984/test/doc%2F1')
    payload = { _id: 'doc/1', foo: 'bar' }
    response = build_curl_response(status: 201, body: '{"ok":true,"id":"doc/1","rev":"1-abc"}')
    put_calls = 0

    @curl.stubs(:perform).with do |method, *_|
      put_calls += 1 if method.to_sym == :put
      true
    end.raises(Curl::Err::GotNothingError).then.returns(response)
    @reader.stubs(:fetch_document).returns(nil)

    result = @curl.request(:put, put_uri, payload)

    assert_equal response, result
    assert_equal 2, put_calls
  end

  test 'reconciled write retries run on a fresh connection' do
    put_uri = URI('http://localhost:5984/test/doc%2F1')
    payload = { _id: 'doc/1', foo: 'bar' }
    response = build_curl_response(status: 201, body: '{"ok":true,"id":"doc/1","rev":"1-abc"}')
    fresh_flags = []

    @curl.stubs(:perform).with do |_method, _uri, _data, opts = {}|
      fresh_flags << opts.fetch(:fresh, false)
      true
    end.raises(Curl::Err::GotNothingError).then.returns(response)
    @reader.stubs(:fetch_document).returns(nil)

    @curl.request(:put, put_uri, payload)

    assert_equal [false, true], fresh_flags
  end

  test 'put retries once when source revision is unchanged' do
    put_uri = URI('http://localhost:5984/test/doc%2F1')
    payload = { _id: 'doc/1', _rev: '1-abc', foo: 'baz' }
    stored = { _id: 'doc/1', _rev: '1-abc', foo: 'bar' }
    response = build_curl_response(status: 201, body: '{"ok":true,"id":"doc/1","rev":"2-def"}')
    put_calls = 0

    @curl.stubs(:perform).with do |method, *_|
      put_calls += 1 if method.to_sym == :put
      true
    end.raises(Curl::Err::PartialFileError).then.returns(response)
    @reader.stubs(:fetch_document).returns(stored)

    result = @curl.request(:put, put_uri, payload)

    assert_equal response, result
    assert_equal 2, put_calls
  end

  test 'put raises AmbiguousWriteError when stored content conflicts' do
    put_uri = URI('http://localhost:5984/test/doc%2F1')
    payload = { _id: 'doc/1', _rev: '1-abc', foo: 'bar' }
    stored = { _id: 'doc/1', _rev: '2-other', foo: 'other' }

    @curl.stubs(:perform).raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_document).returns(stored)

    assert_raises(Dolly::AmbiguousWriteError) do
      @curl.request(:put, put_uri, payload)
    end
  end

  test 'attachment put raises AmbiguousWriteError without blind retry' do
    put_uri = URI('http://localhost:5984/test/doc%2F1/attachment.txt')
    put_calls = 0

    @curl.stubs(:perform).with do |method, *_|
      put_calls += 1 if method.to_sym == :put
      true
    end.raises(Curl::Err::RecvError)

    assert_raises(Dolly::AmbiguousWriteError) do
      @curl.request(:put, put_uri, { _body: 'payload' })
    end

    assert_equal 1, put_calls
  end

  test 'delete reconciles when document is gone' do
    delete_uri = URI('http://localhost:5984/test/doc%2F1?rev=1-abc')

    @curl.stubs(:perform).raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_document).returns(nil)

    result = @curl.request(:delete, delete_uri, nil)

    assert_equal({ ok: true, id: 'doc/1' }, result)
  end

  test 'delete retries once when same revision is still present' do
    delete_uri = URI('http://localhost:5984/test/doc%2F1?rev=1-abc')
    stored = { _id: 'doc/1', _rev: '1-abc', foo: 'bar' }
    response = build_curl_response(status: 200, body: '{"ok":true}')
    delete_calls = 0

    @curl.stubs(:perform).with do |method, *_|
      delete_calls += 1 if method.to_sym == :delete
      true
    end.raises(Curl::Err::GotNothingError).then.returns(response)
    @reader.stubs(:fetch_document).returns(stored)

    result = @curl.request(:delete, delete_uri, nil)

    assert_equal response, result
    assert_equal 2, delete_calls
  end

  test 'delete raises AmbiguousWriteError when revision changed' do
    delete_uri = URI('http://localhost:5984/test/doc%2F1?rev=1-abc')
    stored = { _id: 'doc/1', _rev: '2-new', foo: 'bar' }

    @curl.stubs(:perform).raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_document).returns(stored)

    assert_raises(Dolly::AmbiguousWriteError) do
      @curl.request(:delete, delete_uri, nil)
    end
  end

  test 'unknown write post raises AmbiguousWriteError without blind retry' do
    post_uri = URI('http://localhost:5984/test/_index')
    post_calls = 0

    @curl.stubs(:perform).with do |method, *_|
      post_calls += 1 if method.to_sym == :post
      true
    end.raises(Curl::Err::RecvError)

    error = assert_raises(Dolly::AmbiguousWriteError) do
      @curl.request(:post, post_uri, { name: 'demo', index: { fields: ['_id'] } })
    end

    assert_equal 1, post_calls
    assert_equal :post, error.method
    assert_kind_of Curl::Err::RecvError, error.cause
  end

  test 'bulk docs reconciles when all documents are already committed' do
    bulk_uri = URI('http://localhost:5984/test/_bulk_docs')
    docs = [
      { _id: 'doc/1', name: 'a' },
      { _id: 'doc/2', name: 'b' }
    ]
    post_calls = 0

    @curl.stubs(:perform).with do |method, uri, *_|
      post_calls += 1 if method.to_sym == :post && uri.path.end_with?('/_bulk_docs')
      true
    end.raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_documents_by_ids).returns(
      'doc/1' => { id: 'doc/1', doc: { _id: 'doc/1', _rev: '1-a', name: 'a' } },
      'doc/2' => { id: 'doc/2', doc: { _id: 'doc/2', _rev: '1-b', name: 'b' } }
    )

    result = @curl.request(:post, bulk_uri, { docs: docs })

    assert_equal(
      [
        { ok: true, id: 'doc/1', rev: '1-a' },
        { ok: true, id: 'doc/2', rev: '1-b' }
      ],
      result
    )
    assert_equal 1, post_calls
  end

  test 'bulk docs retries only unapplied documents' do
    bulk_uri = URI('http://localhost:5984/test/_bulk_docs')
    docs = [
      { _id: 'doc/1', name: 'a' },
      { _id: 'doc/2', name: 'b' }
    ]
    pending_payloads = []
    retry_response = build_curl_response(
      status: 200,
      body: '[{"ok":true,"id":"doc/2","rev":"1-b"}]'
    )

    @curl.stubs(:perform).with do |method, uri, data, *_|
      if method.to_sym == :post && uri.path.end_with?('/_bulk_docs')
        pending_payloads << data
        raise Curl::Err::RecvError if pending_payloads.size == 1
      end
      true
    end.returns(retry_response)
    @reader.stubs(:fetch_documents_by_ids).returns(
      'doc/1' => { id: 'doc/1', doc: { _id: 'doc/1', _rev: '1-a', name: 'a' } },
      'doc/2' => { id: 'doc/2', error: 'not_found' }
    )

    result = @curl.request(:post, bulk_uri, { docs: docs })

    assert_equal [{ docs: [{ _id: 'doc/2', name: 'b' }] }], pending_payloads.drop(1)
    assert_equal(
      [
        { ok: true, id: 'doc/1', rev: '1-a' },
        { ok: true, id: 'doc/2', rev: '1-b' }
      ],
      result
    )
  end

  test 'bulk docs raises AmbiguousWriteError on conflicting content' do
    bulk_uri = URI('http://localhost:5984/test/_bulk_docs')
    docs = [{ _id: 'doc/1', name: 'a' }]

    @curl.stubs(:perform).raises(Curl::Err::RecvError)
    @reader.stubs(:fetch_documents_by_ids).returns(
      'doc/1' => { id: 'doc/1', doc: { _id: 'doc/1', _rev: '1-a', name: 'other' } }
    )

    assert_raises(Dolly::AmbiguousWriteError) do
      @curl.request(:post, bulk_uri, { docs: docs })
    end
  end

  private

  def build_curl_response(status:, body:, headers: '')
    stub(status: status.to_s, body_str: body, header_str: headers)
  end
end
