# Rails Integration

Supports Rails 8.0 and 8.1.

By default, every Rails log message will be written to logstash in `LogStash::Event` JSON format.

For minimal, more-structured logstash events, try one of the following gems:

* [lograge](https://github.com/roidrage/lograge)
* [yarder](https://github.com/rurounijones/yarder)

Currently these gems output a JSON string, which LogStashLogger then parses.
LogStashLogger uses the time of the log call for `@timestamp` and moves any
`@timestamp` or `@version` in that JSON under `message_fields`. To keep the
values these gems write, set `trust_message_fields` (see
[Fields Set by the Log Call](customization.md#fields-set-by-the-log-call)).
Future versions of these gems could potentially have deeper integration with LogStashLogger
(e.g. by directly writing `LogStash::Event` objects).

## Rails Configuration

Add the following to your `config/environments/production.rb`:

### Common Options

```ruby
# Optional, Rails sets the default to :info
config.log_level = :debug

# Optional, defaults to true in every environment. It sets the `sync` option, so
# each record is sent as it is logged. With false, network outputs send in batches.
# Either way a request can wait for a collector that does not answer, but at most one
# per process and buffer_max_interval: see "Slow or unresponsive collectors" in buffering.md.
config.autoflush_log = false

# Optional, use a URI to configure
config.logstash.uri = ENV['LOGSTASH_URI']

# Optional. Defaults to :json_lines. If there are multiple outputs,
# they will all share the same formatter.
config.logstash.formatter = :json_lines

# Optional, the logger to log writing errors to. Defaults to logging to $stderr
config.logstash.error_logger = Logger.new($stderr)

# Optional, max number of items to buffer before flushing. Defaults to 50
config.logstash.buffer_max_items = 50

# Optional, max number of seconds to wait between flushes. Defaults to 5
config.logstash.buffer_max_interval = 5

# Optional, drop message when a connection error occurs. Defaults to false
config.logstash.drop_messages_on_flush_error = false

# Optional, drop messages when the buffer is full. Defaults to true
config.logstash.drop_messages_on_full_buffer = true
```

### UDP

```ruby
# Optional, defaults to '0.0.0.0'
config.logstash.host = 'localhost'

# Optional, defaults to :udp.
config.logstash.type = :udp

# Required, the port to connect to
config.logstash.port = 5228
```

### TCP

```ruby
# Optional, defaults to '0.0.0.0'
config.logstash.host = 'localhost'

# Required, the port to connect to
config.logstash.port = 5228

# Required
config.logstash.type = :tcp

# Optional, enables SSL and verifies the server certificate against the system trust store
config.logstash.ssl_enable = true

# Optional, trusts this certificate (for a self-signed or private-CA server) and enables SSL
# config.logstash.ssl_certificate = '/path/to/certificate.crt'
```

See [SSL Configuration](ssl.md) for other options.

### Unix Socket

```ruby
# Required
config.logstash.type = :unix

# Required
config.logstash.path = '/tmp/sock'
```

### Syslog

On Ruby 3.4 and later, add the syslog gem to your Gemfile. Ruby 3.3 includes it.

    gem 'syslog'

```ruby
# Required
config.logstash.type = :syslog

# Optional. Defaults to 'ruby'
config.logstash.program_name = 'MyApp'

# Optional default facility level. Only works in Ruby 2+
config.logstash.facility = Syslog::LOG_LOCAL0
```

### Redis

Add the redis gem to your Gemfile:

    gem 'redis'

```ruby
# Required
config.logstash.type = :redis

# Optional, will default to the 'logstash' list
config.logstash.list = 'logstash'

# All other options are passed in to the Redis client
# Supported options include host, port, path, username, password, timeout, url
# Example:

# Optional, Redis will default to localhost
config.logstash.host = 'localhost'

# Optional, Redis will default to port 6379
config.logstash.port = 6379

# Optional, connects over TLS and verifies the server certificate
config.logstash.ssl_enable = true
```

Or use a URI, with `rediss://` for TLS:

```ruby
config.logstash.uri = 'rediss://user:password@redis.example.com:6379/2?timeout=5'
```

In the `outputs` of a multi delegator, balancer or multi logger, set both `type` and `uri`:

```ruby
config.logstash.type = :multi_logger
config.logstash.outputs = [
  { type: :file, path: 'log/production.log' },
  { type: :redis, uri: ENV['LOGSTASH_URI'] }
]
```

See [Redis URIs](usage.md#redis-uris) for the format, and [TLS with Redis](ssl.md#tls-with-redis) for other options.

### HTTP

```ruby
# Required
config.logstash.type = :http

# Required
config.logstash.url = 'https://logs.example.com/ingest'
```

Or use a URI:

```ruby
config.logstash.uri = 'https://logs.example.com/ingest?token=TOKEN&buffer_max_items=100'
```

See [HTTP URIs](usage.md#http-uris) for how the query is read, and [HTTP](outputs.md#http) for other options.

### Kafka

Add the ruby-kafka gem to your Gemfile:

    gem 'ruby-kafka'

```ruby
# Required
config.logstash.type = :kafka

# Required
config.logstash.topic = 'logstash-topic'

# Required, can be in one of two formats:
# String format (splits on single space):
config.logstash.brokers = 'localhost:9092 some-other-host.net:9300'
# Array format
config.logstash.brokers = %w(localhost:9092 some-other-host.net:9300)

# Optional, defaults to 'ruby-kafka'
config.logstash.client_id = 'logstash-client-alpha'

# Optional, transmit over TLS
# NOTE: either 0 or all 3 ssl_parameters must be provided for a
# successful connection. An exception will be raised if 1 or 2 params
# are povided
config.logstash.ssl_ca_cert: ENV['CLOUDKAFKA_CA']
config.logstash.ssl_client_cert: ENV['CLOUDKAFKA_CERT']
config.logstash.ssl_client_cert_key: ENV['CLOUDKAFKA_PRIVATE_KEY']
```

### Kinesis

Add the aws-sdk gem to your Gemfile:

    # aws-sdk >= 3.0
    gem 'aws-sdk-kinesis'

    # aws-sdk < 3.0
    gem 'aws-sdk'

```ruby
# Required
config.logstash.type = :kinesis

# Optional, will default to the 'logstash' stream
config.logstash.stream = 'my-stream-name'

# Optional, will default to AWS default region config chain
config.logstash.aws_region = 'us-west-2'

# Optional, will default to the AWS_ACCESS_KEY_ID environment variable
config.logstash.aws_access_key_id = 'ASKASKHLD12341'

# Optional, will default to the AWS_SECRET_ACCESS_KEY environment variable
config.logstash.aws_secret_access_key = 'ASKASKHLD1234123412341234'
```

### Firehose

Add the aws-sdk gem to your Gemfile:

    # aws-sdk >= 3.0
    gem 'aws-sdk-firehose'

    # aws-sdk < 3.0
    gem 'aws-sdk'

```ruby
# Required
config.logstash.type = :firehose

# Optional, will default to the 'logstash' delivery stream
config.logstash.stream = 'my-stream-name'

# Optional, will default to AWS default region config chain
config.logstash.aws_region = 'us-west-2'

# Optional, will default to AWS default credential provider chain
config.logstash.aws_access_key_id = 'ASKASKHLD12341'

# Optional, will default to AWS default credential provider chain
config.logstash.aws_secret_access_key = 'ASKASKHLD1234123412341234'
```

### File

```ruby
# Required
config.logstash.type = :file

# Optional, defaults to Rails log path
config.logstash.path = 'log/production.log'

# Optional, enable log rotation
config.logstash.shift_age = 7
config.logstash.shift_size = 10 * 1024 * 1024

# Optional, time-based rotation
config.logstash.shift_age = 'daily' # or 'weekly'/'monthly'
config.logstash.shift_period_suffix = '%Y-%m-%d'
```

### IO

```ruby
# Required
config.logstash.type = :io

# Required
config.logstash.io = io
```

### Multi Delegator

```ruby
# Required
config.logstash.type = :multi_delegator

# Required
config.logstash.outputs = [
  {
    type: :file,
    path: 'log/production.log'
  },
  {
    type: :udp,
    port: 5228,
    host: 'localhost'
  }
]
```

### Multi Logger

```ruby
# Required
config.logstash.type = :multi_logger

# Required. Each logger may have its own formatter. Loggers without one
# use config.logstash.formatter.
config.logstash.outputs = [
  {
    type: :file,
    path: 'log/production.log',
    formatter: ::Logger::Formatter
  },
  {
    type: :udp,
    port: 5228,
    host: 'localhost'
  }
]
```

You can also set `config.logstash` to an Array, which makes a multi logger with one output per entry:

```ruby
config.logstash = [
  { type: :file },
  { uri: ENV['LOGSTASH_URI'] }
]
```

Each entry takes the same options as `config.logstash`. As there, a file output without a `path` uses the Rails log path, and `config.autoflush_log` replaces `sync`. No logger is set up for an empty Array.

## Request tags

`config.log_tags` works as with Rails' own logger. Every record of a request gets the tags in its `tags` field, whatever the type of the logger:

```ruby
config.log_tags = [:request_id]
# {"message":"Completed 200 OK in 5ms","tags":["0d2ab3e5-6a5e-4f0b-9f0a-3c1d3f1b7c55"],...}
```

The tags belong to the thread, so other LogStashLogger loggers that you use during the request add them too.

The formatters of this gem write the tags. Other formatters, such as `::Logger::Formatter`, do not. To put the tags in front of the message there, as Rails does, extend the formatter:

```ruby
formatter = ::Logger::Formatter.new
config.logstash.formatter = formatter
config.after_initialize { formatter.extend(ActiveSupport::TaggedLogging::Formatter) }
```

## Logging HTTP request data

In web applications, you can log data from HTTP requests (such as headers) using the
[RequestStore](https://github.com/steveklabnik/request_store) middleware. The following
example assumes Rails.

```ruby
# in Gemfile
gem 'request_store'
```

```ruby
# in application.rb
LogStashLogger.configure do |config|
  config.customize_event do |event|
    event["session_id"] = RequestStore.store[:load_balancer_session_id]
  end
end
```

```ruby
# in app/controllers/application_controller.rb
before_filter :track_load_balancer_session_id

def track_load_balancer_session_id
  RequestStore.store[:load_balancer_session_id] = request.headers["X-LOADBALANCER-SESSIONID"]
end
```

## Cleaning up resources when forking

If your application forks (as is common with many web servers), each worker
process opens its own connection and starts its own buffer the first time it
logs, so workers never write to the connection they inherited. Calling `#reset`
after forking is no longer required, but it is still safe, and it releases the
inherited connection right away instead of on the first log call. On `reset`,
network outputs drop their connection and reconnect on the next write, file
outputs reopen their file, and IO outputs leave the IO you passed in open.

Kinesis and Firehose outputs rely on the AWS SDK emptying its connection pool,
which is broken in aws-sdk-core 3.194.2 to 3.196.0. On those releases they log a
warning and a worker may share the parent's connections (recreating the logger
does not help, because the pool belongs to the whole process), so upgrade
aws-sdk-core to 3.196.1 or later.

A worker that uses the AWS SDK from several threads (another Kinesis or Firehose
client, say) should still call `reset` right after forking, before any of those
threads makes a request: the SDK expects its pools to be emptied before a forked
process starts AWS work, and the logger only does it on its own first use.

This does not cover an `io` output (`type: :io`) given a socket or other
connection you opened yourself: LogStashLogger cannot reopen it, so create a new
IO and logger in each worker after forking.

Here is sample configuration for several common web servers used with Rails:

### Passenger

```ruby
::PhusionPassenger.on_event(:starting_worker_process) do |forked|
  Rails.logger.reset
end
```

### Puma

```ruby
# In config/puma.rb
on_worker_boot do
  Rails.logger.reset
end
```

### Unicorn

```ruby
# In config/unicorn.rb
after_fork do |server, worker|
  Rails.logger.reset
end
```
