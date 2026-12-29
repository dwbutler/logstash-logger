# Usage Examples

## Basic Usage

```ruby
require 'logstash-logger'

# Defaults to UDP on 0.0.0.0
logger = LogStashLogger.new(port: 5228)

# Specify host and type (UDP or TCP) explicitly
udp_logger = LogStashLogger.new(type: :udp, host: 'localhost', port: 5228)
tcp_logger = LogStashLogger.new(type: :tcp, host: 'localhost', port: 5229)

# Other types of loggers
file_logger = LogStashLogger.new(type: :file, path: 'log/development.log', sync: true)
unix_logger = LogStashLogger.new(type: :unix, path: '/tmp/sock')
syslog_logger = LogStashLogger.new(type: :syslog)
redis_logger = LogStashLogger.new(type: :redis)
kafka_logger = LogStashLogger.new(type: :kafka, brokers: 'localhost:9092', topic: 'logstash-topic')
stdout_logger = LogStashLogger.new(type: :stdout)
stderr_logger = LogStashLogger.new(type: :stderr)
io_logger = LogStashLogger.new(type: :io, io: io)
```

## Outputs That Need Another Gem

LogStashLogger does not install these gems for you. If you use one of these outputs, add its gems to your Gemfile:

| Output | Gems |
| --- | --- |
| `:redis` | `redis` |
| `:kafka` | `ruby-kafka`. On Ruby 3.4 and later also `bigdecimal` and `base64`, which `ruby-kafka` 1.5 uses but does not install. Rails already includes both. |
| `:kinesis` | `aws-sdk-kinesis` |
| `:firehose` | `aws-sdk-firehose` |
| `:syslog` | `syslog` on Ruby 3.4 and later. Ruby 3.3 includes it. |

## Using Formatters

```ruby
# Use a different formatter
cee_logger = LogStashLogger.new(
  type: :tcp,
  host: 'logsene-receiver-syslog.sematext.com',
  port: 514,
  formatter: :cee_syslog
)

custom_formatted_logger = LogStashLogger.new(
  type: :redis,
  formatter: MyCustomFormatter
)

lambda_formatted_logger = LogStashLogger.new(
  type: :stdout,
  formatter: ->(severity, time, progname, msg) { "[#{progname}] #{msg}" }
)

ruby_default_formatter_logger = LogStashLogger.new(
  type: :file,
  path: 'log/development.log',
  formatter: ::Logger::Formatter
)
```

## Multiple Outputs

```ruby
# Send messages to multiple outputs. Each output will have the same format.
# Syslog cannot be an output because it requires a separate logger.
# If one output raises an error, the error is reported to the error_logger
# and the other outputs still receive the message.
multi_delegating_logger = LogStashLogger.new(
  type: :multi_delegator,
  outputs: [
    { type: :file, path: 'log/development.log' },
    { type: :udp, host: 'localhost', port: 5228 }
  ])

# Balance messages between several outputs.
# Works the same as multi delegator, but randomly chooses an output to send each message.
# While an output is down, messages go to the others. See "Balancer failover" below.
balancer_logger = LogStashLogger.new(
  type: :balancer,
  outputs: [
    { type: :tcp, host: 'host1', port: 5228 },
    { type: :tcp, host: 'host2', port: 5228 }
  ])

# Send messages to multiple loggers.
# Use this if you need to send different formats to different outputs.
# If you need to log to syslog, you must use this.
multi_logger = LogStashLogger.new(
  type: :multi_logger,
  outputs: [
    { type: :file, path: 'log/development.log', formatter: ::Logger::Formatter },
    { type: :tcp, host: 'localhost', port: 5228, formatter: :json }
  ])
```

Options given at the top level, such as `sync`, `error_logger`, `buffer_max_items` or
`ssl_enable`, apply to every output of a `multi_delegator`, `balancer` or `multi_logger`.
For a `multi_logger` this includes `formatter` and `customize_event`.
An option set on an output overrides the top-level value for that output.
The top-level `type` is not passed on. An output can be given as a [URI](#uri-configuration), such as
`{ uri: 'tcp://localhost:5228' }`, which also sets its type. An output with neither a `type` nor a `uri`
uses UDP, which needs a `port`.
`ssl_enable` turns on TLS for TCP and Redis outputs. The other TLS options of the TCP
output do not work with Redis, so set them on the TCP output rather than at the top
level. See [TLS with Redis](ssl.md#tls-with-redis).

### Balancer failover

A balancer sends each message to one randomly chosen output. If that output raises an error, as a file or IO output does, the error is reported to the `error_logger` and the message goes to another output.

The outputs that send over a connection have a [buffer](buffering.md) and retry by themselves. The balancer passes over such an output, with `sync` on or off, while its last attempt to send failed or its buffer is full:

* Messages that the output had already accepted are not moved, because part of them may have arrived. They wait in its buffer, are sent when it recovers, and are lost if the process exits before that. With `sync: true` this is usually one message, otherwise up to `buffer_max_items`.
* The background flush tries the output again every `buffer_max_interval` seconds (5 by default), and new messages go to it again once that succeeds. With a long `buffer_max_interval`, recovery takes that long. A `logger.flush` that sends something can end it sooner.
* With `drop_messages_on_flush_error`, no message waits to be tried again. The output is then given one new message for each attempt, which is lost if the output is still down.
* If no working output has room, the message waits in the buffer of one that is down. If every buffer is full, it is dropped and reported as described in [Full Buffer](buffering.md#full-buffer). If any output has `drop_messages_on_full_buffer: false`, the log call instead waits for the first output with room.

A failure is noticed only when sending fails. A TCP connection that has just ended can still accept messages, which are then lost. A UDP output cannot tell that nobody is listening, so the balancer does not reliably switch away from it: use TCP, HTTP or Redis outputs for failover.

## Logging Messages

```ruby
# The following messages are written to UDP port 5228:

logger.info 'test'
# {"message":"test","@timestamp":"2014-05-22T09:37:19.204-07:00","@version":"1","severity":"INFO","host":"[hostname]"}

logger.error '{"message": "error"}'
# {"message":"error","@timestamp":"2014-05-22T10:10:55.877-07:00","@version":"1","severity":"ERROR","host":"[hostname]"}

logger.error '{"message": "error", "severity": "DEBUG"}'
# {"message":"error","@timestamp":"2014-05-22T10:10:55.877-07:00","@version":"1","severity":"ERROR","message_fields":{"severity":"DEBUG"},"host":"[hostname]"}

logger.debug message: 'test', foo: 'bar'
# {"message":"test","foo":"bar","@timestamp":"2014-05-22T09:43:24.004-07:00","@version":"1","severity":"DEBUG","host":"[hostname]"}

logger.warn LogStash::Event.new(message: 'test', foo: 'bar')
# {"message":"test","foo":"bar","@timestamp":"2014-05-22T16:44:37.364Z","@version":"1","severity":"WARN","host":"[hostname]"}

# Tagged logging
logger.tagged('foo') { logger.fatal('bar') }
# {"message":"bar","@timestamp":"2014-05-26T20:35:14.685-07:00","@version":"1","severity":"FATAL","host":"[hostname]","tags":["foo"]}
```

A JSON or Hash message cannot change the fields that describe the log call,
such as `severity`. See [Fields Set by the Log Call](customization.md#fields-set-by-the-log-call).

## URI Configuration

You can use a URI to configure your logstash logger instead of a hash. This is useful in environments
such as Heroku where you may want to read configuration values from the environment. The URI scheme
is `type://host:port/path?key=value`. Some sample URI configurations are given below.

```
udp://localhost:5228
tcp://localhost:5229
unix:///tmp/socket
file:///path/to/file
redis://localhost:6379
rediss://localhost:6379
kafka://localhost:9092/logstash-topic
http://localhost:8080/path
https://localhost:8080/path
stdout:/
stderr:/
```

Pass the URI into your logstash logger like so:

```ruby
# Read the URI from an environment variable
logger = LogStashLogger.new(uri: ENV['LOGSTASH_URI'])
```

An IPv6 address needs brackets in a URI, for example `tcp://[::1]:5229`, and none in the `host` option: `host: '::1'`. The UDP output uses IPv6 only if the host has no IPv4 address, so for a name with both, such as `localhost`, the collector must listen on IPv4. On JRuby, checking a TLS certificate for an IPv6 address requires jruby-openssl 0.19.0 or later, which is included in JRuby 10.1.

When the same option is set in more than one place, the query of the URI wins over the rest of the URI, and the URI wins over the other options.

### Redis URIs

A Redis URI can also contain a user, a password and a database number:

```
redis://user:password@localhost:6379/2
redis://:password@localhost:6379
rediss://user:password@redis.example.com:6379/2?timeout=5
```

Percent-encode special characters in the user and password, for example `%40` for `@`, `%2F` for `/` and `%25` for `%`. `URI.encode_uri_component` does this. A `+` stays a plus sign. Leave the user empty to log in as the default user. A database number in the path wins over `db` in the query.

`rediss://` connects over TLS, and nothing in the query turns that off. See [TLS with Redis](ssl.md#tls-with-redis).

Options of the Redis client can be set in the query. The timeouts, such as `timeout` and `connect_timeout`, are numbers of seconds, and `reconnect_attempts` and `db` are whole numbers. An `ArgumentError` is raised if one of them is not a number.

### HTTP URIs

An `http://` or `https://` URI selects the [HTTP output](outputs.md#http), and `https://` connects over TLS:

```
https://logs.example.com/ingest?token=TOKEN&format=ndjson&buffer_max_items=100
```

These options can be set in the query, and are not sent to the collector: `format`, `content_type`, `sync`, `buffer_max_items`, `buffer_max_interval`, `buffer_flush_at_exit`, `drop_messages_on_flush_error`, `drop_messages_on_full_buffer`, `final_flush_timeout` and `max_record_bytes`. For `sync`, `buffer_flush_at_exit` and the `drop_messages_on_` options, `false` in any letter case turns the option off, and any other value turns it on.

Every other parameter stays in the URL exactly as written, such as `token` above. That includes the names of other options, such as `type`, `host`, `url` or `ssl_enable`, so nothing in the query can change where records are sent or turn off TLS. If your collector has a parameter with the same name as one of the options above, such as `format`, use `type: :http` with `url` instead, which sends the whole query to the collector.

A user and password in the URI are not sent, and neither are those in `url`. To log in to the collector, use the [`headers` option](outputs.md#http).

When both `uri` and `url` are given, records are sent to the `uri`.

## What type of logger should I use?

It depends on your specific needs, but most applications should use the default (UDP). Here are the advantages and
disadvantages of each type:

* UDP is faster than TCP because it's asynchronous (fire-and-forget). However, this means that log messages could get dropped.
  This is okay for many applications.
* TCP verifies that every message has been received via two-way communication. It also supports SSL for secure transmission
  of log messages over a network. This could slow your app down to a crawl if the TCP listener is under heavy load.
* A file is simple to use, but you will have to worry about log rotation and running out of disk space. If a tool such as logrotate moves the file, call `logger.reopen` afterwards. It works for the files of a multi delegator, balancer or multi logger too, and does nothing to other outputs. As with Ruby's own Logger, call it outside of the signal handler itself, for example in a thread that the handler starts.
* Writing to a Unix socket is faster than writing to a TCP or UDP port, but only works locally.
* Writing to Redis is good for distributed setups that generate tons of logs. However, you will have another moving part and
  have to worry about Redis running out of memory.
* Writing to stdout is only recommended for debugging purposes.

For a more detailed discussion of UDP vs TCP, I recommend reading this article:
[UDP vs. TCP](http://gafferongames.com/networking-for-game-programmers/udp-vs-tcp/)
