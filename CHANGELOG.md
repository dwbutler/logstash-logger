## 2.0.2

### Security
- With version 4.1.4 or older of the `redis` gem, the Redis output accepted an untrusted server certificate, such as a self-signed one, when TLS was turned on with `ssl_enable: true`, a `rediss://` URI or `ssl=true` in a URI, and no `ssl_params` were set. With versions 4.0.2 to 4.1.4 it also accepted a certificate for another host name. Anyone able to intercept the connection could read or alter the log stream, and read the Redis password. The certificate and hostname are now verified with these versions too. Version 4.2.0 and later of the `redis` gem already did this. [GHSA-c2rr-phvq-qrx5](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-c2rr-phvq-qrx5)

### Breaking Changes
- With version 4.1.4 or older of the `redis` gem, the Redis output no longer connects to a server whose certificate is not trusted or is for another host name. The error is reported to `error_logger`, which is `$stderr` by default. For a self-signed certificate or a private CA, set `ssl_params: { ca_file: '/path/to/ca.pem' }` to a file with that certificate. See [TLS with Redis](docs/ssl.md#tls-with-redis). [GHSA-c2rr-phvq-qrx5](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-c2rr-phvq-qrx5)
- `ssl=true` in a Redis URI now means the same as `ssl_enable=true`. With client 5 or later it uses the client's `ruby` driver, so it cannot be combined with `driver: :hiredis`. On JRuby with client 5 or later it requires jruby-openssl 0.19.0 or later, which is included in JRuby 10.1. `ssl: true` together with `ssl_enable: true` now has the same requirements.

## 2.0.1

### Bug Fixes
- The gem loads on Ruby 4.0 in apps that use Bundler without Rails or another gem that brings in `logger`. Before, `require 'logstash-logger'` failed with `cannot load such file -- logger (LoadError)`, because Ruby 4.0 no longer includes `logger` as a default gem. It is now a dependency of this gem, so if you added `gem 'logger'` to your Gemfile only to work around this, you can remove it. [#232](https://github.com/dwbutler/logstash-logger/pull/232)

## 2.0.0

This release is about not losing logs and not blocking the application: a slow or unreachable collector, a full buffer, a forked process or one failing output now does much less damage. Read Breaking Changes before upgrading if you log JSON strings or Hashes with their own `severity` or `@timestamp`, set options in a URI, use the Redis or HTTP output, a `balancer` or a `multi_logger`, call `Process.daemon`, or silence `Rails.logger`. The full-buffer changes affect every network output, and the new timeouts affect TCP and Unix sockets.

### Breaking Changes
- `severity`, `@timestamp` and `@version` in a logged JSON string or Hash no longer replace the logger's own values. They are moved under `message_fields`. This affects formatters such as lograge and yarder that write their own `@timestamp`. For the old behavior, set `config.trust_message_fields = true` in `LogStashLogger.configure`. `LogStash::Event` messages keep their own values. [#200](https://github.com/dwbutler/logstash-logger/pull/200)
- `customize_event` blocks see every top-level field under a String key. Read `event['user']`, not `event[:user]`, even if the field was logged with a Symbol key. A single `tags` value, such as `"tags":"api"`, becomes an Array. [#200](https://github.com/dwbutler/logstash-logger/pull/200)
- TCP and Unix socket outputs give up instead of waiting without limit. TCP has a `connect_timeout` of 5 seconds, which includes the TLS handshake, and both have a `write_timeout` of 5 seconds. The records stay in the buffer and are retried. Set either option to `nil` for the old behavior. [#202](https://github.com/dwbutler/logstash-logger/pull/202) [#203](https://github.com/dwbutler/logstash-logger/pull/203) [#204](https://github.com/dwbutler/logstash-logger/pull/204) [#205](https://github.com/dwbutler/logstash-logger/pull/205)
- The flush at exit or `close` waits at most 10 seconds for a flush that is already running, then gives up and logs how many records were not sent. Raise `final_flush_timeout` if your collector is slow, or set it to `nil` to wait forever as before. [#206](https://github.com/dwbutler/logstash-logger/pull/206)
- Exiting or calling `close` can take up to 1 second longer for each TCP output, with or without TLS, if the collector is behind or does not end its side of the connection. If a TLS 1.3 collector has not finished setting up the connection, the wait can last up to `write_timeout`, or 5 seconds if that is `nil`. The wait keeps the last records from being lost. No option turns it off, but a `write_timeout` below 1 second shortens it. See [Timeouts](docs/outputs.md#timeouts). [#230](https://github.com/dwbutler/logstash-logger/pull/230)
- When the buffer is full, only the new record is dropped. Before, everything already in the buffer was discarded to make room, so after an outage you now receive the oldest records instead of the newest. To wait for room instead of dropping, set `drop_messages_on_full_buffer: false`, as before. [#193](https://github.com/dwbutler/logstash-logger/pull/193)
- The log call that fills the buffer now flushes it, and waits while it does. With an unreachable collector that can take as long as `connect_timeout`, at most once per `buffer_max_interval`. Before, only the background thread flushed. No option restores that, but a higher `buffer_max_items` makes it rarer. [#192](https://github.com/dwbutler/logstash-logger/pull/192)
- `close` stops the background flush thread, so records it could not send are no longer retried in the background. They are sent after the next log call, by `logger.flush(force: true)`, or at exit. The logger can still be used after `close`. [#196](https://github.com/dwbutler/logstash-logger/pull/196)
- A forked process starts with an empty buffer and opens its own connection. Records buffered before the fork are sent only by the parent. If the parent ends without running its exit hooks, as with `Process.daemon` or `exit!`, they are lost: call `logger.close` just before forking. [#207](https://github.com/dwbutler/logstash-logger/pull/207) [#208](https://github.com/dwbutler/logstash-logger/pull/208)
- Options that cannot work raise an `ArgumentError` when the logger is created. Before, the logger started and then lost records, or ignored the option:
  - `buffer_max_items` or `buffer_max_interval` that is not a number, including `buffer_max_items=75abc` in a URI, which used to mean 75. [#217](https://github.com/dwbutler/logstash-logger/pull/217) [#218](https://github.com/dwbutler/logstash-logger/pull/218)
  - `connect_timeout`, `write_timeout` or `final_flush_timeout` that is zero, negative or blank on an output that uses it. Use `nil` for no limit. [#202](https://github.com/dwbutler/logstash-logger/pull/202) [#203](https://github.com/dwbutler/logstash-logger/pull/203) [#204](https://github.com/dwbutler/logstash-logger/pull/204) [#206](https://github.com/dwbutler/logstash-logger/pull/206)
  - Redis client options such as `timeout`, `db` and `reconnect_attempts` given as a String that is not a number. [#222](https://github.com/dwbutler/logstash-logger/pull/222)
  - A `multi_logger` output with no `type`, `uri` or `port`. [#223](https://github.com/dwbutler/logstash-logger/pull/223)
- The String `false`, in any letter case, now turns off `sync`, `buffer_flush_at_exit`, `drop_messages_on_flush_error` and `drop_messages_on_full_buffer`, for example with `?sync=false` in a URI or `sync: ENV['X']`. Before, it turned them on. Any other String still turns them on. [#229](https://github.com/dwbutler/logstash-logger/pull/229)
- `file` outputs have `sync` on by default, like Ruby's own `Logger`, so each record is written to the file immediately. This costs one write per record. Set `sync: false` for the old behavior. Rails apps already had it on, through `config.autoflush_log`. [#228](https://github.com/dwbutler/logstash-logger/pull/228)
- The HTTP output reports connection errors, such as a refused connection or an untrusted certificate, to `error_logger`, which is `$stderr` by default. It logs one message per failed attempt. Before, it retried without a message. [#229](https://github.com/dwbutler/logstash-logger/pull/229)
- An HTTP output with both an `http://` `uri` and a `url` now sends records to the `uri`. Before, it used the `url`. Remove the one you don't want. [#225](https://github.com/dwbutler/logstash-logger/pull/225)
- `type` and `url` in the query of an `http://` URI are now sent to the collector like any other parameter. Before, they changed the output type and the URL. Set them as options instead. [#225](https://github.com/dwbutler/logstash-logger/pull/225)
- The user and password in a `redis://` URI are now sent to the server, and win over the `username` and `password` options. Before, they were ignored. If the server does not accept them, it now refuses every record: correct them or remove them from the URI. [#222](https://github.com/dwbutler/logstash-logger/pull/222)
- `ssl_enable: true` on a Redis output now connects over TLS and verifies the server certificate. With redis client 4 it had no effect, so a logger that sets it for a server without TLS can no longer connect: remove the option. [#220](https://github.com/dwbutler/logstash-logger/pull/220)
- `ssl=false` in a Redis URI now turns TLS off. Before, any value turned it on. [#222](https://github.com/dwbutler/logstash-logger/pull/222)
- `balancer` outputs now use the top-level options, such as `sync`, `error_logger` and the buffer options. In Rails this makes them synchronous, because `config.autoflush_log` is on by default. Set `sync: false` on each output to keep them buffered. [#199](https://github.com/dwbutler/logstash-logger/pull/199)
- `multi_logger` outputs now use the top-level `formatter` and `customize_event`. For the old behavior, set `formatter: :json_lines` and `customize_event: nil` on the output. [#199](https://github.com/dwbutler/logstash-logger/pull/199)
- An error in one output of a `multi_delegator` or `balancer` goes to `error_logger` instead of being raised. [#199](https://github.com/dwbutler/logstash-logger/pull/199)
- A UDP record too large for one datagram is replaced by a small record tagged `_logstashlogger_record_too_large`, which gives the original size. Before, it was dropped, so your collector may now receive records it has not seen before. [#198](https://github.com/dwbutler/logstash-logger/pull/198)
- `Rails.logger.silence`, `config.silence_healthcheck_path` and `benchmark(silence: true)` now silence LogStashLogger too, including every output of a `multi_logger`. Those records used to be sent. To keep them, remove the silencing. [#189](https://github.com/dwbutler/logstash-logger/pull/189) [#211](https://github.com/dwbutler/logstash-logger/pull/211)
- `LogStashLogger::Device.parse_uri_config` returns `buffer_max_items` as a String, like every other query option, and includes `username` and `password` for a Redis URI. `Device.cast_uri_value` is removed. [#218](https://github.com/dwbutler/logstash-logger/pull/218) [#222](https://github.com/dwbutler/logstash-logger/pull/222)

### Features
- `logger.flush(force: true)` sends all buffered records now and keeps the logger open. Plain `logger.flush` still sends only when a batch is due. See [Flushing a logger](docs/buffering.md#flushing-a-logger). [#224](https://github.com/dwbutler/logstash-logger/pull/224)
- `headers` option for the HTTP device, to send custom headers such as `Authorization`. [#213](https://github.com/dwbutler/logstash-logger/pull/213) Thanks to [collimarco](https://github.com/collimarco).
- `http://` and `https://` URIs select the HTTP output, and `rediss://` URIs select the Redis output over TLS. See [URI Configuration](docs/usage.md#uri-configuration). [#222](https://github.com/dwbutler/logstash-logger/pull/222) [#225](https://github.com/dwbutler/logstash-logger/pull/225)
- In Rails, `config.logstash` can be an Array, which makes a `multi_logger` with one output per entry. [#225](https://github.com/dwbutler/logstash-logger/pull/225)
- `ssl_enable` works on the Redis output with every client version. With client 5 or later it requires the client's `ruby` driver, and on JRuby also jruby-openssl 0.19.0 or later. See [TLS with Redis](docs/ssl.md#tls-with-redis). [#220](https://github.com/dwbutler/logstash-logger/pull/220)
- `max_datagram_size` option for the UDP output, for hosts or collectors with a limit below 65,507 bytes. [#198](https://github.com/dwbutler/logstash-logger/pull/198)
- Forked workers no longer need to call `reset`. TCP, UDP, Unix socket, Redis, Kafka, Kinesis and Firehose outputs each open their own connection, and records are not sent twice. Kinesis and Firehose need an `aws-sdk-core` version other than 3.194.2 to 3.196.0. See [Forking](docs/buffering.md#forking). [#207](https://github.com/dwbutler/logstash-logger/pull/207) [#208](https://github.com/dwbutler/logstash-logger/pull/208) [#209](https://github.com/dwbutler/logstash-logger/pull/209) [#210](https://github.com/dwbutler/logstash-logger/pull/210)
- `buffer_max_items` and `buffer_max_interval` accept Strings, such as values from `ENV` or a URI. A blank value means the default. [#214](https://github.com/dwbutler/logstash-logger/pull/214) [#217](https://github.com/dwbutler/logstash-logger/pull/217) [#218](https://github.com/dwbutler/logstash-logger/pull/218) Thanks to [basil-k-aji-dev](https://github.com/basil-k-aji-dev) for `buffer_max_interval` in a URI (#214).

### Bug Fixes
- Records sent over TLS 1.3 just before an exit or `close` are no longer lost if the collector has not read them yet. The same goes for plain TCP if the collector sends something back. [#230](https://github.com/dwbutler/logstash-logger/pull/230)
- When the collector does not answer, log calls and `logger.flush`, which Rails calls after every request, no longer wait for it each time. After a failed attempt that took 0.25 seconds or more, such as a timeout, they do not try again for `buffer_max_interval` seconds, and the records stay in the buffer. Quick failures, such as a refused connection, are retried at once as before. `flush(force: true)`, `close`, the flush at exit and the background thread always try. See [Slow or unresponsive collectors](docs/buffering.md#slow-or-unresponsive-collectors). [#231](https://github.com/dwbutler/logstash-logger/pull/231)
- A full buffer is reported once, followed by the number of records dropped, instead of on every log call. [#194](https://github.com/dwbutler/logstash-logger/pull/194)
- Resetting the buffer during a flush no longer breaks its count of queued records. [#191](https://github.com/dwbutler/logstash-logger/pull/191)
- Closed loggers no longer leak a thread, and loggers no longer in use can be garbage-collected. [#196](https://github.com/dwbutler/logstash-logger/pull/196) [#197](https://github.com/dwbutler/logstash-logger/pull/197)
- `reset` reopens a file output instead of closing it for good, and leaves an IO you passed in open. A closed file output reopens on the next write. [#199](https://github.com/dwbutler/logstash-logger/pull/199) [#160](https://github.com/dwbutler/logstash-logger/issues/160)
- When one output of a `multi_delegator` fails, the others still receive the record. A `balancer` sends the record to another output instead. [#199](https://github.com/dwbutler/logstash-logger/pull/199)
- A `multi_logger` output configured only by a `uri` sends its records instead of silently dropping them. [#223](https://github.com/dwbutler/logstash-logger/pull/223)
- The Redis output connects with client 5 or later when buffer options, `error_logger` or a numeric option in the URI, such as `timeout=5`, are set. [#219](https://github.com/dwbutler/logstash-logger/pull/219) [#222](https://github.com/dwbutler/logstash-logger/pull/222)
- An invalid `uri`, or an invalid `url` on the HTTP or Redis output, raises an error that names the option. [#222](https://github.com/dwbutler/logstash-logger/pull/222) [#229](https://github.com/dwbutler/logstash-logger/pull/229)
- `inspect` on a Redis, HTTP, Kafka, Kinesis or Firehose output returns a short summary, such as the list, host, topic or stream. [#222](https://github.com/dwbutler/logstash-logger/pull/222) [#229](https://github.com/dwbutler/logstash-logger/pull/229)
- `logger.flush` works on a `file` output with `shift_age`, `shift_size` or `shift_period_suffix`. It raised `NoMethodError`, so a Rails app with a rotating log file answered every request with a 500 error. [#228](https://github.com/dwbutler/logstash-logger/pull/228)
- A `file` output no longer writes records again after a fork, unless `sync` is off. [#228](https://github.com/dwbutler/logstash-logger/pull/228)
- `Rails.logger.reset` works with a `multi_logger`. [#211](https://github.com/dwbutler/logstash-logger/pull/211)
- A nested `silence` no longer ends the outer one. [#189](https://github.com/dwbutler/logstash-logger/pull/189)
- Invalid bytes in any field are replaced, instead of the whole record being replaced by a placeholder. [#200](https://github.com/dwbutler/logstash-logger/pull/200)
- A Hash with a Symbol key for a field the logger also sets, such as `:host` or `:severity`, no longer produces the same field twice or fails to format. [#200](https://github.com/dwbutler/logstash-logger/pull/200)
- Logging a Hash inside `tagged` no longer changes its `tags` Array. [#200](https://github.com/dwbutler/logstash-logger/pull/200)
- `max_message_size` no longer makes a record fail when its `message` is not a String. [#216](https://github.com/dwbutler/logstash-logger/pull/216) Thanks to [basil-k-aji-dev](https://github.com/basil-k-aji-dev).
- `LogStashLogger.new` no longer modifies the options Hash passed to it. [#215](https://github.com/dwbutler/logstash-logger/pull/215) Thanks to [basil-k-aji-dev](https://github.com/basil-k-aji-dev).

### Other
- Correct the default of `config.autoflush_log` in the Rails docs: it is on in every environment. [#229](https://github.com/dwbutler/logstash-logger/pull/229)
- Add end-to-end tests with a real Rails app and forked workers. They are not part of the gem. [#227](https://github.com/dwbutler/logstash-logger/pull/227)
- CI runs on every pull request. [#188](https://github.com/dwbutler/logstash-logger/pull/188)
- Fix random CI failures. [#201](https://github.com/dwbutler/logstash-logger/pull/201) [#221](https://github.com/dwbutler/logstash-logger/pull/221)
- Internal preparation for the buffer changes. [#190](https://github.com/dwbutler/logstash-logger/pull/190) [#195](https://github.com/dwbutler/logstash-logger/pull/195)

## 1.1.0

### Security
- The TCP output with `ssl_enable: true` and no `ssl_context` accepted any server certificate, so anyone able to intercept the connection could read or alter the log stream. It now verifies the certificate and hostname. [GHSA-p7gr-ppfj-g45v](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-p7gr-ppfj-g45v)
- Logged content could break record framing: inject a line break into the `cee_syslog` header, or trigger an unframed `Failed to format log event` string that merged with the next record. [GHSA-88vf-w58m-gv7h](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-88vf-w58m-gv7h)
- One record that Kafka, Kinesis, Firehose or an HTTP collector always rejects could make the output hold back, duplicate or discard the other records buffered with it. [GHSA-qcm4-6phg-mhpf](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-qcm4-6phg-mhpf)

### Breaking Changes
- Drop support for Ruby 3.2 and Rails 7.2, which are end of life. [#185](https://github.com/dwbutler/logstash-logger/pull/185)
- `ssl_enable: true` without an `ssl_context` now verifies the server certificate against the system trust store. For a self-signed or private-CA server, pass its certificate as `ssl_certificate`. Turning verification off requires an explicit `VERIFY_NONE` context. See [SSL Configuration](docs/ssl.md). [GHSA-p7gr-ppfj-g45v](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-p7gr-ppfj-g45v)
- `ssl_certificate` is now the certificate trusted for the server, as documented, and is checked when the logger is created. [GHSA-p7gr-ppfj-g45v](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-p7gr-ppfj-g45v)
- The `cee_syslog` header always uses this machine's hostname. A `host` set in logged content or in `customize_event` appears only in the JSON body. [GHSA-88vf-w58m-gv7h](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-88vf-w58m-gv7h)

### Features
- `format: :ndjson` option for the HTTP device, to send newline-delimited JSON instead of a JSON array, and a `content_type` option. [#182](https://github.com/dwbutler/logstash-logger/pull/182) [#180](https://github.com/dwbutler/logstash-logger/issues/180)
- `max_record_bytes` option to drop any formatted record over a size limit, for every buffered output. Off by default. [GHSA-qcm4-6phg-mhpf](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-qcm4-6phg-mhpf)
- `aws_max_record_bytes` option for Kinesis streams configured for records larger than 1 MiB. [GHSA-qcm4-6phg-mhpf](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-qcm4-6phg-mhpf)
- The TCP output sends SNI for TLS connections to DNS hostnames. [GHSA-p7gr-ppfj-g45v](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-p7gr-ppfj-g45v)

### Bug Fixes
- HTTP device raises on non-2xx responses, so failed uploads are retried instead of silently dropped. [#184](https://github.com/dwbutler/logstash-logger/pull/184) [#181](https://github.com/dwbutler/logstash-logger/issues/181)
- HTTP device drops only the records a collector rejects with 400, 413, 415 or 422. Other error statuses are retried. [GHSA-qcm4-6phg-mhpf](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-qcm4-6phg-mhpf)
- Kinesis and Firehose enforce the service's record and request limits, retry failed requests instead of treating them as delivered, and requeue throttled records without losing the batch. Kinesis `InternalFailure` records are retried. [GHSA-qcm4-6phg-mhpf](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-qcm4-6phg-mhpf)
- Kafka drops only records the broker always rejects, instead of retrying the whole batch until the buffer fills. [GHSA-qcm4-6phg-mhpf](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-qcm4-6phg-mhpf)
- The TCP output closes the underlying TCP socket when a TLS connection is closed or fails to set up. [GHSA-p7gr-ppfj-g45v](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-p7gr-ppfj-g45v)
- A record that cannot be formatted is replaced by a placeholder event tagged `_logstashlogger_format_failure`, framed like any other record. [GHSA-88vf-w58m-gv7h](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-88vf-w58m-gv7h)
- An `@timestamp` in logged content that is not a valid time no longer fails the record. [GHSA-88vf-w58m-gv7h](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-88vf-w58m-gv7h)
- The `cee_syslog` formatter no longer shares the program name between concurrent log calls. [GHSA-88vf-w58m-gv7h](https://github.com/dwbutler/logstash-logger/security/advisories/GHSA-88vf-w58m-gv7h)

### Other
- CI covers Ruby 3.3, 3.4, 4.0 and JRuby 10 with Rails 8.0 and 8.1, and uploads coverage to Codecov. [#183](https://github.com/dwbutler/logstash-logger/pull/183) [#185](https://github.com/dwbutler/logstash-logger/pull/185)
- Fix an order-dependent Kafka spec. [#186](https://github.com/dwbutler/logstash-logger/pull/186)

## 1.0.0

### Breaking Changes
- Remove deprecated features (deprecated constructor, Poseidon Kafka implementation). [#177](https://github.com/dwbutler/logstash-logger/pull/177)
- Drops support for older Ruby/Rails versions. Configures modern Ruby and Rails. [#176](https://github.com/dwbutler/logstash-logger/pull/176)

### Features
- New Kafka device implementation using `ruby-kafka` gem, replacing deprecated Poseidon. Includes topic validation, buffer group configuration, and improved error handling. [#175](https://github.com/dwbutler/logstash-logger/pull/175)
- Add buffered HTTP device to write to Logstash HTTP input. [#163](https://github.com/dwbutler/logstash-logger/pull/163) [#135](https://github.com/dwbutler/logstash-logger/issues/135)
- Support for `shift_age` and `shift_size` options in File device. [#164](https://github.com/dwbutler/logstash-logger/issues/164)
- Configure `buffer_max_items` for Connectable devices using URI query string options. [#176](https://github.com/dwbutler/logstash-logger/pull/176)
- Wrap hostname into a hash to ensure compatibility with Elastic >= 8. [#172](https://github.com/dwbutler/logstash-logger/pull/172)
- Put `@timestamp` first in JSON output. [#174](https://github.com/dwbutler/logstash-logger/pull/174) [#168](https://github.com/dwbutler/logstash-logger/issues/168)
- Instantiate custom formatter classes with `customize_event` keyword arg. [#155](https://github.com/dwbutler/logstash-logger/pull/155)
- Allow `.reset` on MultiLogger. [#153](https://github.com/dwbutler/logstash-logger/pull/153) [#151](https://github.com/dwbutler/logstash-logger/issues/151)

### Bug Fixes
- Fix JRuby compatibility issues. [#179](https://github.com/dwbutler/logstash-logger/pull/179)
- Handle non-string tags in tagged logging. [#173](https://github.com/dwbutler/logstash-logger/pull/173)
- Allow passing integers as tags to `TaggedLogging::Formatter`. [#152](https://github.com/dwbutler/logstash-logger/pull/152)
- Fix alias in MultiLogger. [#161](https://github.com/dwbutler/logstash-logger/pull/161)
- Gracefully handle JSON `Encoding::UndefinedConversionError`. [#165](https://github.com/dwbutler/logstash-logger/pull/165) [#158](https://github.com/dwbutler/logstash-logger/issues/158)
- Fix argument error for unknown keyword `:sync` with Redis connection. [#171](https://github.com/dwbutler/logstash-logger/pull/171)

### Other
- Move documentation from README to `docs/` directory. [#178](https://github.com/dwbutler/logstash-logger/pull/178)
- Migrate CI to GitHub Actions.

## 0.26.1

 - Fix: Support for SSL with the TCP device without an SSL context in Ruby
   2.4+. [#144](https://github.com/dwbutler/logstash-logger/issues/144)

## 0.26.0

- Allow user configuration of the logger class. [#129](https://github.com/dwbutler/logstash-logger/pull/129)
- Fix: Allow type to be a string for multi_logger and syslog. [#131](https://github.com/dwbutler/logstash-logger/pull/131)
- Fix: Cancelled events are being logged. [#133](https://github.com/dwbutler/logstash-logger/issues/133)
- Fix: Expose method to reset logger state. [#138](https://github.com/dwbutler/logstash-logger/pull/138)
- Use specific AWS SDK gems. [#136](https://github.com/dwbutler/logstash-logger/pull/136)
- Adds support for using the default AWS credential provider chain. [#141](https://github.com/dwbutler/logstash-logger/pull/141)

## 0.25.1

- Skip message truncating when there is no message field. [#130](https://github.com/dwbutler/logstash-logger/pull/130)

## 0.25.0

- Drops support for Rails 3.2, MRI Ruby < 2.2, and JRuby 1.7, since these have been EOL'ed.
- Adds support for customizing events on a per-logger level. [#113](https://github.com/dwbutler/logstash-logger/pull/113)

## 0.24.1

- Fixes logging of a hash with symbol keys. [#116](https://github.com/dwbutler/logstash-logger/pull/116)

## 0.24.0

- Adds support for AWS Firehose. [#121](https://github.com/dwbutler/logstash-logger/pull/121)

## 0.23.0

- Adds support for SSL host verification to the TCP device. [#114](https://github.com/dwbutler/logstash-logger/pull/114)
- Fixes `NoMethodError` when `nil` tags are used in tagged logging. [#123](https://github.com/dwbutler/logstash-logger/issues/123)

## 0.22.1

- Fixes compatibility with ActiveJob. [#112](https://github.com/dwbutler/logstash-logger/issues/112)

## 0.22.0

- Adds support for writing to Amazon Kinesis. [#111](https://github.com/dwbutler/logstash-logger/pull/111)

## 0.21.0

- Support for merging top level configuration in MultiLogger and
  MultiDelegator. [#108](https://github.com/dwbutler/logstash-logger/pull/108)

## 0.20.1

- Fixes missing require for URI [#107](https://github.com/dwbutler/logstash-logger/pull/107)

## 0.20.0

- Adds support for logging debug/error information for the connectable device's buffer. [#102](https://github.com/dwbutler/logstash-logger/pull/102)

## 0.19.2

- Fixes mutex and memory leak issues when resetting buffer.
[#97](https://github.com/dwbutler/logstash-logger/issues/97)
[#98](https://github.com/dwbutler/logstash-logger/issues/98)
[#99](https://github.com/dwbutler/logstash-logger/issues/99)

## 0.19.1

- Fixes compatibility with `ActiveRecord::SessionStore`. [#96](https://github.com/dwbutler/logstash-logger/pull/96)

## 0.19.0

- Flush buffered messages when exiting. [#92](https://github.com/dwbutler/logstash-logger/pull/92)

## 0.18.1

- Fixes usage of ActiveSupport without Rails. [#90](https://github.com/dwbutler/logstash-logger/pull/90)

## 0.18.0

This release removes the dependency on `stud` and vendors in a forked version
of `Stud::Buffer`. This improves the buffering behavior of LogStashLogger by
flushing all log messages in a background thread by default. This eliminates
blocking behavior and exceptions bubbling up to the main process.

- Fixes `Attempt to unlock a mutex which is not locked (ThreadError)`.
  [#88](https://github.com/dwbutler/logstash-logger/issues/88)

## 0.17.0
- Support for logger silencing. [#87](https://github.com/dwbutler/logstash-logger/pull/87)
- Fixes Rails 5 support. [#86](https://github.com/dwbutler/logstash-logger/issues/86)
- Fixes support for tagged logging in MultiLogger.

## 0.16.0

This release is focused on improving the reliability of LogStashLogger.
Connectable log devices are now less likely to block or
raise an exception, which avoids impacting the operation of the program. There was
also a fix to avoid leaking connections.

- Allow log messages to be dropped. [#81](https://github.com/dwbutler/logstash-logger/pull/81)
- Provide `max_message_size` option. [#80](https://github.com/dwbutler/logstash-logger/pull/80)
- Unify error logging. [#82](https://github.com/dwbutler/logstash-logger/pull/82)
- Drop message when there is an unrecoverable error. [#83](https://github.com/dwbutler/logstash-logger/pull/83)
- Safely close connection when reconnecting. [#84](https://github.com/dwbutler/logstash-logger/pull/84)

## 0.15.2
- Fixes Windows support. [#64](https://github.com/dwbutler/logstash-logger/issues/64)

## 0.15.1
- Fixes MultiLogger overriding each logger with the default formatter. [#61](https://github.com/dwbutler/logstash-logger/issues/61)

## 0.15.0
- Adds buffering and automatic retry support for all connectable outputs. [#35](https://github.com/dwbutler/logstash-logger/pull/35)

## 0.14.1
- Fixes MultiLogger tagged logging in Rails. [#60](https://github.com/dwbutler/logstash-logger/pull/60)

## 0.14.0
- Support for Syslog output. [#59](https://github.com/dwbutler/logstash-logger/pull/59)

## 0.13.0
- Support for sending messages to multiple loggers. Each one can have a different formatter. [#58](https://github.com/dwbutler/logstash-logger/pull/58)
- Fixes tagged logging support when using a custom formatter.

## 0.12.0
- Support for other formatters, including custom formatters. [#56](https://github.com/dwbutler/logstash-logger/pull/56)
- Support for CEE output.

## 0.11.0
- Support for balancer log device. [#55](https://github.com/dwbutler/logstash-logger/pull/55)

## 0.10.3
- Merge URI and non-URI configuration. [#54](https://github.com/dwbutler/logstash-logger/pull/54) 

## 0.10.2
- Fix for Custom Events can't access tags from Tagged Logging. [#48](https://github.com/dwbutler/logstash-logger/issues/48)

## 0.10.1
- Fix for Redis URI parsing issue. [#41](https://github.com/dwbutler/logstash-logger/issues/41)

## 0.10.0
- Support for logging to Kafka. [#37](https://github.com/dwbutler/logstash-logger/issues/37)

## 0.9.0
- Support for customizing the fields on all logged messages via configuration. [#32](https://github.com/dwbutler/logstash-logger/pull/32)

## 0.8.0
- Support for logging to stderr. [#24](https://github.com/dwbutler/logstash-logger/pull/25)
- Support multiple log outputs. [#28](https://github.com/dwbutler/logstash-logger/pull/28)

## 0.7.0
- Support for logging to a generic IO object.
- Support for overriding IO in stdout logger. [#20](https://github.com/dwbutler/logstash-logger/pull/20)
- Support for configuring logger with a URI. [#22](https://github.com/dwbutler/logstash-logger/pull/22)
- Support logging any object. [#23](https://github.com/dwbutler/logstash-logger/issues/23)

## 0.6.2
- Allow type to be specified as a string. [#19](https://github.com/dwbutler/logstash-logger/pull/19)

## 0.6.1
- Don't mutate options passed to LogStashLogger. [#18](https://github.com/dwbutler/logstash-logger/pull/18)

## 0.6.0
- Support for logging to a file.
- Support for logging to a Redis list.
- Support for logging to a local Unix socket.
- Railtie supports file logger, using default log path and `config.autoflush_log` configuration.
- All `LogStashLogger` types now support a `sync` option, which controls if each message is automatically flushed.

## 0.5.0
- Support for tagged logging. The interface was extracted from `ActiveSupport::TaggedLogging`
and outputs to the `tags` key.
- The `(host, port, type)` constructor has been deprecated in favor of an options hash constructor.
- Support for using SSL for TCP connections.
- Support for configuring logger to write to STDOUT.
- Support for Rails configuration.
- Fixed output to STDOUT in Rails console (Rails 4+).
- `host` is no longer required for TCP/UDP. It will default to `0.0.0.0`, the same default port that logstash listens on.
- Changed event key `source` to `host` to match what the latest logstash expects.
- Output event timestamp consistently even if `Time#to_json` is overridden.
- Major refactoring which will lead the way to support other log types.

## 0.4.1
- Fixed support for `LogStash::Event` v1 format when logging a hash. Extra data
now goes to the top level instead of into the `@fields` key.

## 0.4.0
- Support for new `LogStash::Event` v1 format. v0 is supported in 0.3+.

## 0.3.0
- Added support for logging to a UDP listener.

## 0.2.1
- Fixed to use Logstash's default time format for timestamps.

## 0.2.0
- Better use of Ruby Logger's built-in LogDevice.

## 0.1.0
- Initial release. Support for logging to a TCP listener.
