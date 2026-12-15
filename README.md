# Dolly

CouchDB adapter for Ruby. The thing you move your couch with...

![example workflow](https://github.com/amco/dolly/actions/workflows/ruby.yml/badge.svg)

## Requirements

- Ruby **3.2** or later (CI runs on 3.2 and 3.3)
- libcurl with development headers (e.g. `libcurl4-openssl-dev` on Ubuntu), needed to build [Curb](https://github.com/taf2/curb)

## Installation

Add this line to your application's Gemfile:

```ruby
gem 'dolly'
```

And then execute:

    $ bundle

Or install it yourself as:

    $ gem install dolly

Configure CouchDB in `config/couchdb.yml` (see the [sample config](config/couchdb.yml) in this repo).

## Usage

Define documents as usual:

```ruby
class FooBar < Dolly::Document
  property :foo, :bar
  timestamps!
end

doc = FooBar.create(foo: 'a', bar: 'b')
FooBar.find(doc.id)
```

The public `Dolly::Connection` API (`get`, `post`, `put`, `delete`, `request`, `view`, `attach`, `uuids`, etc.) is unchanged for application code.

### Connection reuse (Curb)

Dolly uses [Curb](https://github.com/taf2/curb) under the hood. Newer Curb releases keep HTTP connections alive, which previously leaked one TCP socket per Dolly request and could exhaust CouchDB's accept backlog during bursts (Sidekiq jobs, seeds, Passenger workers).

Dolly keeps a **bounded, process-wide pool of `Curl::Easy` handles** via internal `Dolly::Curl`
collaborators (`HandlePool` for handles, `Connection` for transport/retries, `WriteReconciler` for ambiguous writes):

- Each request checks a handle out for a single HTTP exchange and returns it afterwards, so keep-alive connections are reused across requests and threads
- The pool size caps the sockets (and libcurl DNS resolver threads) a process opens, no matter how many threads call Dolly
- When every handle is busy, callers wait up to the pool timeout, then get `Dolly::PoolTimeoutError`
- Handles that fail are closed instead of returned; after a `fork` the child starts with an empty pool and never touches the parent's sockets

Configure the pool with environment variables:

| Variable | Default | Meaning |
|----------|---------|---------|
| `DOLLY_POOL_SIZE` | `10` | Maximum `Curl::Easy` handles (and CouchDB sockets) per process |
| `DOLLY_POOL_TIMEOUT` | `5` | Seconds to wait for a free handle before raising `Dolly::PoolTimeoutError` |

The pool is built lazily, so an invalid value (non-numeric, or a size of `0`) raises `ArgumentError` on the first CouchDB request, not at boot. Call `Dolly::Curl::Connection.pool` in an initializer to fail fast.

Waiting threads are served first-come, first-served. `configure_pool` retires the previous pool: its idle handles are closed immediately and in-use handles when their request finishes.

or in code, e.g. in an initializer:

```ruby
Dolly::Curl::Connection.configure_pool(size: 20, timeout: 2)
Dolly::Curl::Connection.pool_stats # => { size: 20, created: 3, idle: 3, in_use: 0, waiting: 0 }
```

### Stale keep-alive handling

If CouchDB closes an idle keep-alive socket, Curb may raise a transport error (`GotNothingError`, `RecvError`, `SendError`, `PartialFileError`). Dolly always closes the dead handle and retries (or reconciles) on a **new** connection rather than another idle one, which may be dead too, then:

| Request | Behavior |
|---------|----------|
| `GET`, `HEAD` | Retry once on a fresh connection |
| Read-only `POST` (`/_find`, `/_all_docs`) | Retry once on a fresh connection |
| Document `PUT` | Reconcile by reading the document; succeed if content matches, retry once if the write clearly did not land, otherwise raise |
| Document `DELETE` (with `rev`) | Reconcile by reading the document; succeed if gone/deleted, retry once if the same rev is still present, otherwise raise |
| `POST /_bulk_docs` | Reconcile via `/_all_docs`; retry only documents that clearly did not apply |
| Attachments and other writes | Do **not** blind-retry; raise |

### `Dolly::AmbiguousWriteError`

Raised when a write may or may not have been applied (transport failed after the request was possibly processed, and reconciliation cannot prove the outcome).

```ruby
begin
  doc.save!
rescue Dolly::AmbiguousWriteError => e
  e.method # => :put
  e.uri    # => #<URI::HTTP ...>
  e.cause  # => original Curl::Err::*
end
```

Handle this in jobs/seeds by reloading or re-checking the document before retrying the business operation.

## Development

After checking out the repo, run `bin/setup` to install dependencies. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

```bash
bundle exec rake test
```

To install this gem onto your local machine, run `bundle exec rake install`. To release a new version, update the version number in `version.rb`, and then run `bundle exec rake release`, which will create a git tag for the version, push git commits and tags, and push the `.gem` file to [rubygems.org](https://rubygems.org).

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/amco/dolly.

## Migrating from CouchDB 1.x to 2.x

[Official docs](https://docs.couchdb.org/en/2.3.1/install/index.html)

You will need to uninstall the couchdb service with brew:

```bash
brew services stop couchdb
brew services uninstall couchdb
```

Download the application from http://couchdb.apache.org/#download, launch Fauxton, and check your installation.

Copy [this file](https://github.com/apache/couchdb/blob/master/rel/overlay/bin/couchup) into your filesystem, make it executable, and run it:

```bash
chmod +x couchup.py
./couchup.py -h
```

You might need Python 3, pip3, and:

```bash
pip3 install requests progressbar2
```

Move your `.couch` files into the specified `database_dir` in your [Fauxton config](http://127.0.0.1:5984/_utils/#_config/couchdb@localhost), then:

```bash
./couchup list           # Shows your unmigrated 1.x databases
./couchup replicate -a   # Replicates your 1.x DBs to 2.x
./couchup rebuild -a     # Optional; starts rebuilding your views
./couchup delete -a      # Deletes your 1.x DBs (careful!)
./couchup list           # Should show no remaining databases!
```
