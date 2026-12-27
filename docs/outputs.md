# Output Configuration

## Logstash Listener Configuration

In order for logstash to correctly receive and parse the events, you will need to
configure and run a listener that uses the `json_lines` codec. For example, to receive
events over UDP on port 5228:

```ruby
input {
  udp {
    host => "0.0.0.0"
    port => 5228
    codec => json_lines
  }
}
```

File and Redis inputs should use the `json` codec instead. For more information
read the [Logstash docs](https://www.elastic.co/guide/en/logstash/current/plugins-codecs-json_lines.html).

See the [samples](https://github.com/dwbutler/logstash-logger/tree/master/samples) directory for more configuration samples.

## Timeouts

A TCP output gives up connecting, including the TLS handshake, after
`connect_timeout` seconds (default 5), and gives up writing a record after
`write_timeout` seconds (default 5), so an unreachable collector, or one that
stops reading, cannot hold up the thread that is logging. `write_timeout` applies with and without TLS, and a Unix
socket output has the same `write_timeout`. On MRI, `connect_timeout` also
applies to looking up the host name; JRuby has no timeout for that step. Set
either to `nil` to wait as long as the operating system does.

```ruby
LogStashLogger.new(type: :tcp, host: 'logstash.example.com', port: 5228, connect_timeout: 2, write_timeout: 2)
```

A connect or write that times out is handled like any other connection error:
the connection is dropped, the records stay in the buffer, and a later flush
tries again. While the collector does not answer, at most one thread in each process
waits per `buffer_max_interval`; see
[Slow or unresponsive collectors](buffering.md#slow-or-unresponsive-collectors). A record that was partly sent when the write timed out is sent
again in full on the new connection, so the collector may see a cut-off copy
of it on the old one.

When the logger is closed or the process exits, a TCP output tells the collector that no more records will come, and waits for it to end the connection too. This keeps records that the collector has not read yet from being lost. A collector that keeps up answers at once. For one that is behind, the output waits at most one second, or `write_timeout` if that is shorter, in addition to the timeouts above and `final_flush_timeout`. Only if a TLS 1.3 collector has not sent its session tickets yet, which it normally does right after the handshake, can the wait last up to `write_timeout` (5 seconds if that is `nil`).

An HTTP output has these limits for each request, all 5 seconds by default:

* `connect_timeout` - Connecting. With `https`, the TLS handshake that follows gets the same time again.
* `write_timeout` - Sending. The limit is for the time without progress, so a large batch may take longer if the collector keeps reading.
* `read_timeout` - Waiting for the answer. This limit is also for the time without progress.

Each can be set to `nil` for no limit. They can be Strings, such as values from `ENV`, and can be set in the query of a [URI](usage.md#http-uris).

If sending or waiting for the answer times out, the output cannot know whether the collector got the batch, so it sends the batch again later. A collector that needs more than 5 seconds to answer can therefore receive the same records several times. If yours is that slow, raise `read_timeout`:

```ruby
LogStashLogger.new(type: :http, url: 'https://logs.example.com/ingest', read_timeout: 30)
```

A higher limit also lets a collector that does not answer hold up a log call, `close` and the exit of the process for longer.

## HTTP

Supports rudimentary writes (buffered, non-persistent connections) to the [Logstash HTTP Input](https://www.elastic.co/guide/en/logstash/current/plugins-inputs-http.html):

```ruby
input {
  http {
    port => 8080
  }
}
```

```ruby
LogStashLogger.new \
  type: :http,
  url: 'http://localhost:8080'
```

A batch that gets an error status, or no answer within `read_timeout` seconds (see [Timeouts](#timeouts)), is retried on the next flush. If the collector rejects the content
(400, 413, 415 or 422), the records are sent one at a time and only the rejected ones are dropped.
See [Records that can never be delivered](buffering.md#records-that-can-never-be-delivered).

You can also use a [URI](usage.md#http-uris), which selects the HTTP output by itself:

```ruby
LogStashLogger.new(uri: 'http://localhost:8080')
```

With `url`, the whole query is sent to the collector. With `uri`, options such as `buffer_max_items` are read from the query first. Relies on [Net:HTTP](https://ruby-doc.org/stdlib-2.7.1/libdoc/net/http/rdoc/Net/HTTP.html#class-Net::HTTP-label-HTTPS) to auto-detect SSL usage from the scheme.

By default, each batch is sent as a JSON array, which is what the Logstash HTTP Input expects. For endpoints that expect newline-delimited JSON (NDJSON), with one event per line, set `format: :ndjson`:

```ruby
LogStashLogger.new \
  type: :http,
  url: 'https://example.com:8071/?token=TOKEN',
  format: :ndjson
```

The `format` option accepts `:json_array` (the default) or `:ndjson`. With `:ndjson` the request is sent with `Content-Type: application/x-ndjson`; with `:json_array` it uses `application/json`. If your endpoint expects a different header, set it explicitly with `content_type`:

```ruby
LogStashLogger.new \
  type: :http,
  url: 'https://example.com:8071/?token=TOKEN',
  format: :ndjson,
  content_type: 'application/json'
```

To send custom HTTP headers with every request, such as credentials, use `headers`:

```ruby
LogStashLogger.new \
  type: :http,
  url: 'https://logs.example.com/ingest',
  headers: { 'Authorization' => "Bearer #{ENV.fetch('LOG_TOKEN')}" }
```
