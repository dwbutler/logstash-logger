# Troubleshooting

## Logstash never receives any logs

If you are using a device backed by a Ruby IO object (such as a TCP socket, or a file with `sync: false`), please be aware that Ruby
keeps its own internal buffer. Despite the fact that LogStashLogger buffers
messages and flushes them periodically, the data written to the IO object can
be buffered by Ruby internally indefinitely, and may not even write until the
program terminates. If this bothers you or you need to see log messages
immediately, your only recourse is to set the `sync: true` option.

The UDP output does not use this Ruby buffer: whatever `sync` is, a record that leaves LogStashLogger's own buffer is sent at once, in its own datagram.

## JSON::GeneratorError

Your application is probably attempting to log data that is not encoded in a valid way. When this happens, Ruby's
standard JSON library will raise an exception. The `json` and `json_lines` formatters report the error to the error
logger, convert every String in the record (message, tags and any other field, at any depth) to valid UTF-8, replacing
invalid bytes with `U+FFFD`, and write the repaired record. If two keys of the same Hash repair to the same String, the
later one gets a numeric suffix (`"a\uFFFD"`, then `"a\uFFFD_2"`), so no value is lost. A record that needs repair is
rebuilt from plain Hashes and Arrays, so custom Hash or Array subclasses in it are converted to plain ones. If the
error has another cause, a placeholder record is written instead (see below). You may also be able to overcome this by
swapping out a different JSON encoder such as Oj. Use the [oj_mimic_json](https://github.com/ohler55/oj_mimic_json) gem to use Oj for JSON generation.

## Records tagged `_logstashlogger_format_failure`

When a log call cannot be turned into a record, for example because a logged
value cannot be serialized to JSON, LogStashLogger writes a placeholder record
instead. It is framed like any other record, so the records around it are not
affected. The placeholder has the message `Failed to format log event`, the
tag `_logstashlogger_format_failure`, the logger's time and severity, and the
error class in an `error` field. The error itself is reported to the error
logger. Before 1.1.0 a bare `Failed to format log event` string was written
without a line ending, which could merge with the next record.

## The `cee_syslog` header shows the local hostname

The `cee_syslog` formatter writes a `hostname progname:@cee:` header before
each record. The hostname is always this machine's hostname, and control
characters in the header are replaced with spaces. A `host` field in the logged
content, or one set in `customize_event`, appears only in the JSON body.

## No logs getting sent on Heroku

Heroku recommends installing the [rails_12factor](https://github.com/heroku/rails_12factor) so that logs get sent to STDOUT.
Unfortunately, this overrides LogStashLogger, preventing logs from being sent to their configured destination. The solution
is to remove `rails_12factor` from your Gemfile.

## Logging eventually stops in production

This is most likely not a problem with LogStashLogger, but rather a different gem changing the log level of `Rails.logger`.
This is especially likely if you're using a threaded server such as Puma, since gems often change the log level of
`Rails.logger` in a non thread-safe way. See [#17](https://github.com/dwbutler/logstash-logger/issues/17) for more information.

## Sometimes two lines of JSON log messages get sent as one message

If you're using UDP output and writing to a logstash listener, you are most likely encountering a bug in the UDP implementation
of the logstash listener. There is no known fix at this time. See [#43](https://github.com/dwbutler/logstash-logger/issues/43)
for more information.

## Errno::EMSGSIZE - Message too long

The UDP output sends each record as one datagram, and a datagram has a size
limit: 65,507 bytes for IPv4, and less on some hosts (macOS allows 9,216 bytes
by default). The UDP output replaces any formatted record larger than
`max_datagram_size` (65,507 bytes by default), or that the host rejects with
`Errno::EMSGSIZE`, with a small placeholder record that has the message
`Record of N bytes replaced: too large for one UDP datagram`, the tag
`_logstashlogger_record_too_large`, an `original_size` field, and the original
`@timestamp`, `@version`, `severity`, `host` and `type` when each is small
(and they fit under `max_datagram_size`). Records over 1 MiB are not parsed, so
their placeholder has no copied fields. With the `cee` and `cee_syslog`
formatters, the placeholder keeps the record's header up to `@cee:`, unless
the header would put it over `max_datagram_size`. If the host also rejects the
placeholder, the notice is sent once more without the copied fields before the
record is dropped. The error logger gets the size, never the content. If your
host or collector accepts smaller datagrams, set `max_datagram_size` to its
limit, so oversized records are replaced before they are sent. It must be from
512 to 65,507 bytes, the IPv4 limit (65,535 minus the 20-byte IPv4 and 8-byte
UDP headers):

```ruby
logger = LogStashLogger.new(type: :udp, host: 'localhost', port: 5228, max_datagram_size: 9216)
```

`max_message_size` truncates only the `message` field, so it cannot keep a
record under the datagram limit on its own:

```ruby
LogStashLogger.configure do |config|
  config.max_message_size = 2000
end
```

The limit is the size of the message in UTF-8 bytes. A character that would only partly fit is left out.

Other fields are never truncated. A logged Hash can carry fields of any size,
and a logged String that starts with `{` is parsed as JSON into fields, so text
that your application logs as is (such as a request body) can put a large value
in a field other than `message`. If records must arrive whole, use the TCP
output, which has no per-record limit.

The opt-in `max_record_bytes` option (see [Buffering](buffering.md)) is checked
first, when a record is logged, and drops a record over it without a
replacement.

# Breaking changes

## Version 2.0+

* `severity`, `@timestamp` and `@version` in a logged JSON string or Hash no longer replace the logger's own values. They are moved under `message_fields`. If you use lograge, yarder or another formatter that sets them, see [Fields Set by the Log Call](customization.md#fields-set-by-the-log-call).
* When the buffer is full, only the new record is dropped, and the records already in the buffer are kept. The log call that fills the buffer now flushes it, so that call can take longer. See [Full Buffer](buffering.md#full-buffer).
* TCP outputs give up connecting after 5 seconds, and TCP and Unix socket outputs give up a write after 5 seconds. The records stay in the buffer and are retried. Exiting or closing the logger can take up to 1 second longer for each TCP output if the collector is behind, and in rare cases up to `write_timeout`. See [Timeouts](outputs.md#timeouts).
* Records still in the buffer when a process forks are sent only by the parent. If you use `Process.daemon`, call `logger.close` just before it, or they are lost. See [Forking](buffering.md#forking).
* The String `false` now turns an option such as `sync` off, for example `?sync=false` in a URI. It used to turn it on.
* The user and password in a `redis://` URI are now sent to the server, so they must be correct.

See the [changelog](../CHANGELOG.md#200) for the other changes, and for how to keep the old behavior where that is possible.

## Version 1.1+

MRI Ruby < 3.3 and Rails < 8.0 are no longer supported, since they have been EOL'ed. If you are on Ruby 3.2 or Rails 7.2, you will need to use 1.0.x.

## Version 0.27+

MRI Ruby < 3.2 is no longer supported, since it has been EOL'ed. If you are on an older version of Ruby, you will need to use 0.26 or below.

## Version 0.25+

Rails 3.2, MRI Ruby < 2.2, and JRuby 1.7 are no longer supported, since they have been
EOL'ed. If you are on an older version of Ruby, you will need to use 0.24 or below.

## Version 0.5+

* The `source` event key has been replaced with `host` to better match the latest logstash.
* The `(host, port, type)` constructor has been deprecated in favor of an options hash constructor.

## Version 0.4+

`LogStash::Event` uses the v1 format starting version 1.2+. If you're using the v1, you'll need to install
LogStashLogger version 0.4+. This is not backwards compatible with the old `LogStash::Event` v1.1.5, which uses
the v0 format.

## Version 0.3+

Earlier versions of this gem (<= 0.2.1) only implemented a TCP connection.
Newer versions (>= 0.3) also implement UDP, and use that as the new default.
Please be aware if you are using the default constructor and still require TCP, you should add an additional argument:

```ruby
# Now defaults to UDP instead of TCP
logger = LogStashLogger.new('localhost', 5228)
# Explicitly specify TCP instead of UDP
logger = LogStashLogger.new('localhost', 5228, :tcp)
```
