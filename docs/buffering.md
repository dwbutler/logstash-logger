# Buffering and Automatic Retries

For devices that establish a connection to a remote service, log messages are buffered internally
and flushed in a background thread. If there is a connection problem, the
messages are held in the buffer and automatically resent until it is successful.
Outputs that support batch writing (Redis and Kafka) will write log messages in bulk from the
buffer. This functionality is implemented using a fork of
[Stud::Buffer](https://github.com/jordansissel/ruby-stud/blob/master/lib/stud/buffer.rb).

## Configuration Options

You can configure buffering behavior by passing the following options to LogStashLogger:

* `:buffer_max_items` - Max number of items to buffer before flushing. Defaults to 50. Can be a String holding a whole number, such as a value from `ENV`.
* `:buffer_max_interval` - Max number of seconds to wait between flushes. Defaults to 5. Can be a numeric String, such as a value from `ENV`.
* `:drop_messages_on_flush_error` - Drop messages when there is a flush error. Defaults to false.
* `:drop_messages_on_full_buffer` - Drop messages when the buffer is full. Defaults to true.
* `:sync` - Flush buffer every time a message is received (blocking). Defaults to false, except for file outputs; see [Sync Mode](#sync-mode).
* `:buffer_flush_at_exit` - Flush messages when exiting the program. Defaults to true.
* `:final_flush_timeout` - How long, in seconds, the flush at exit, `close` or
  `flush(force: true)` waits for a flush that is already running, for example one stuck on an
  unresponsive collector. Defaults to 10; `nil` waits forever. When it gives up, the records still in the buffer are not sent.
  The limit also applies to a flush that is slow but still working, so at exit the records it
  has not sent by then are lost; a higher value or `nil` avoids that.
* `:buffer_logger` - Logger to write buffer debug/error messages to. Defaults to none.
* `:max_record_bytes` - Drop any single formatted record larger than this many bytes, with a warning that gives its size. Off by default.

You can turn buffering off by setting `sync = true`.

## Caveats

Please be aware of the following caveats to this behavior:

* It's possible for duplicate log messages to be sent when retrying. For outputs like Redis and
  Kafka that write in batches, the whole batch could get re-sent. If this is a problem, you
  can add a UUID field to each event to uniquely identify it. You can either do this
  in a `customize_event` block, or by using logstash's
  [UUID filter](https://www.elastic.co/guide/en/logstash/current/plugins-filters-uuid.html).
* It's still possible to lose log messages. Ruby won't detect a TCP/UDP connection problem
  immediately. In my testing, it took Ruby about 4 seconds to notice the receiving end was down
  and start raising exceptions. Since logstash listeners over TCP/UDP do not acknowledge received
  messages, it's not possible to know which log messages to re-send.
* When `sync` is turned off, Ruby may buffer data internally before writing to
  the IO device. This is why you may not see messages written immediately to a
  TCP socket, even though LogStashLogger's buffer is periodically flushed. This does not
  apply to the UDP output, see [Sync Mode](#sync-mode).

## Full Buffer

The buffer is full when it holds `buffer_max_items` messages, counting a batch that is
still being sent. When a log call finds it full, it first tries to flush the buffer
itself, unless a flush is already running or the last flush failed within the past
`buffer_max_interval` seconds. If there is still no room, the new message is discarded
by default. Messages already in the buffer are kept. A warning is written to the error
logger when the buffer first fills, and another one reports how many messages were
discarded once there is room again.

This can happen if the output source is down for too long or log messages are being
received too quickly. If your application suddenly terminates (for example, by SIGKILL
or a power outage), the whole buffer will be lost.

You can make message loss less likely by increasing `buffer_max_items`
(so that more events can be held in the buffer), and decreasing `buffer_max_interval` (to wait
less time between flushes). This will increase memory pressure on your application as log messages
accumulate in the buffer, so make sure you have allocated enough memory to your process.

If you don't want to lose messages when the buffer gets full, you can set
`drop_messages_on_full_buffer = false`. Note that if the buffer gets full, any
incoming log message will block until there is room, which could be undesirable.

## Slow or unresponsive collectors

With `sync` on, every log call sends its record. With it off, a log call sends only when it fills the buffer, and `logger.flush`, which Rails calls after every request, only when a batch is due. A thread that sends waits for the collector.

If sending fails after 0.25 seconds or more, for example because a connect or a write timed out, log calls and plain `logger.flush` keep the records in the buffer and do not try again for `buffer_max_interval` seconds. So while the collector does not answer, at most one thread in each process waits per `buffer_max_interval`, for each output. A successful flush, or a failure that takes less than 0.25 seconds, ends this early. The background thread, `logger.flush(force: true)`, `logger.close` and the flush at exit always try at once.

A failure that takes less than 0.25 seconds, such as a dropped or refused connection, is tried again by the next log call or flush that has something to send, unless the buffer is full (see [Full Buffer](#full-buffer)). A `connect_timeout` or `write_timeout` below 0.25 seconds therefore does not limit how often threads wait.

## Records that can never be delivered

Some outputs can reject a record for a reason that will not go away on retry, such as its size.
Instead of retrying the whole batch until the buffer fills, these outputs drop only the rejected
records, and log their size and the reason, never their content:

* Kafka: records the broker or client rejects with `MessageSizeTooLarge`, `RecordListTooLarge`
  or `BufferOverflow`. The rest of the batch is sent one record at a time.
* Kinesis and Firehose: records over the service's per-record limit (Kinesis 1 MiB by default,
  Firehose 1,000 KiB). Batches are split to fit each service's request limits. If your Kinesis
  stream is configured for larger records, raise the limit with `aws_max_record_bytes`, for
  example `aws_max_record_bytes: 10 * 1024 * 1024`.
* HTTP: records the collector rejects with 400, 413, 415 or 422. The rest of the batch is sent
  one record at a time. Other error statuses, such as 401, 429 or 5xx, are retried.

The UDP output replaces a record that does not fit in one datagram with a small placeholder record
that says so and gives its size, so the collector still sees it. See
[Errno::EMSGSIZE](troubleshooting.md#errnoemsgsize---message-too-long).

## Flushing a logger

On a buffered output, `logger.flush` sends the buffered records only when a batch is
due: when the buffer holds `buffer_max_items` records, or `buffer_max_interval` seconds
have passed since the last successful flush. Otherwise, while another flush is
running, or for a while after a [slow failure](#slow-or-unresponsive-collectors), it sends nothing. It returns `true` either way.

This is because Rails calls `flush` on its logger after every request. Sending each
time would make every request's thread wait for the log collector.

To send everything now, call `logger.flush(force: true)`. It works on every output, and
the logger stays open. If another flush is running, it first waits for that one, up to
`final_flush_timeout` seconds for each output.

If the records cannot be sent, the error goes to the error logger, and the records stay
in the buffer for the next flush, unless `drop_messages_on_flush_error` is set. The call
still returns `true`.

`ActiveSupport::BroadcastLogger` passes `force: true` to all of its loggers that have a
`flush` method. One that does not know the option, such as an
`ActiveSupport::TaggedLogging` logger around a plain Ruby logger, raises an
`ArgumentError`. In that case, call `flush(force: true)` on the LogStashLogger logger
itself.

## Closing a logger

`logger.close` flushes the buffer one last time, stops the background flush
thread and closes the connection. A closed logger can still be used: the next log
call reconnects and starts the flush thread again. Records the final flush could
not send stay in the buffer and are sent with the next flush; they are not
retried while the logger is closed.

The final flush waits up to `final_flush_timeout` seconds for a flush that is already
running.

On outputs that are not buffered, `close` closes the file of a `file` output, and the
next log call reopens it. It does nothing to `stdout` and `stderr`. An `io` output
closes the IO object you passed in, and records logged after that are lost.

## Forking

A forked process starts with an empty buffer and its own flush thread. Records
buffered before the fork belong to the parent, which sends them; the child never
sends them, including from its exit-time flush.
If the original process ends without running its exit hooks, as it does with
`Process.daemon` or `exit!`, those records are lost. Call `logger.close` just
before forking to send them; the new process can keep using the logger.
`logger.flush` is not enough; see [Flushing a logger](#flushing-a-logger).
`logger.flush(force: true)` sends the records, but over TLS the last ones can be
lost, because the connection is not ended properly. Use it for an `io` output,
where `close` would close the IO object you passed in.
```ruby
logger.close
Process.daemon
```

A forked process also opens its own connection the first time it logs. It never
writes to the connection it inherited and never closes it in a way the server
sees, such as ending a TLS session, so the parent's connection keeps working.
Kinesis and Firehose are the exception: emptying the AWS SDK's connection pools
ends the idle sessions the parent had open, so the parent's next request may need
one of the SDK's automatic retries on a new connection.

## Sync Mode

All logger outputs support a `sync` setting. This is analogous to the "sync mode" setting on Ruby IO
objects. When set to `true`, output is immediately flushed and is not buffered internally. Normally,
for devices that connect to a remote service, buffering is a good thing because
it improves performance and reduces the likelihood of errors affecting the program. For these devices,
`sync` defaults to `false`, and it is recommended to leave the default value.
You may want to turn sync mode on for testing, for example if you want to see
log messages immediately after they are written.

For UDP outputs, `sync` only decides whether LogStashLogger buffers records. Ruby never buffers them as well: when a record leaves LogStashLogger's buffer, it is sent at once in its own datagram, whatever `sync` is.

It is recommended to turn sync mode on for Unix socket outputs. This
ensures that log messages from different threads or processes are written correctly on separate lines.

For file outputs, `sync` defaults to `true`, for the same reason. This costs a write to the file for each record. With `sync: false`, Ruby holds records in memory and writes many at once, which is faster, but a process that is killed loses the records it holds, and a forked process writes the ones it inherited again. If you turn `sync` off, call `logger.flush` just before forking. In Rails, `config.autoflush_log` sets `sync`, and is on by default.

See [#44](https://github.com/dwbutler/logstash-logger/issues/44) for more details.
