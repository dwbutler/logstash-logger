# End-to-end tests

These run the gem in a real Rails app, under Puma with several worker processes, and check that every record the app logs arrives where it should: once, and undamaged. The specs in `spec/` mostly replace processes and connections with stubs; here the forks, signals, connections and exits are real.

## Running

From the root of the repository:

```sh
bundle exec rake e2e                          # everything
bundle exec rake 'e2e[outage]'                # one scenario, for each kind of output
bundle exec rake 'e2e[outage:tcp,stop:redis]' # some of them
```

The task installs the gems in `e2e/Gemfile` if needed. It ends with a summary, and with a non-zero exit code if a scenario failed. For a failed scenario it prints the missing, repeated and damaged records and the end of the app's log.

`e2e/run.rb` does the same without rake: `ruby e2e/run.rb outage:tcp`. `ruby e2e/run.rb --list` shows all scenarios and what each one proves.

The tests need Ruby (MRI, because they fork), on Linux or macOS. The Redis scenarios start a `redis-server` of their own and are reported as skipped if it is not installed. Everything listens on 127.0.0.1 only. Certificates and passwords are made for each run, and the files are in a temporary directory that is deleted afterwards.

## How it works

- `app/` is the app: `app.rb` is the whole Rails app, `puma.rb` the Puma configuration and `daemon.rb` a process that uses `Process.daemon`. Before the app logs a record, it writes the record's ID, process ID and checksum to a file, the ledger.
- `support/collectors.rb` has the collectors that take the place of Logstash: TCP, TLS and HTTP in plain Ruby, a real `redis-server`, and a file.
- `support/app.rb` starts and stops the app and sends requests to it.
- `support/comparison.rb` compares the ledger with what a collector received.
- `scenarios.rb` has the scenarios.

The app turns off `config.autoflush_log`, which Rails sets to `true`, because buffering is what most scenarios are about. The `autoflush` scenario tests with it on.

## Adding a scenario

Add it to `scenarios.rb`. It runs once for each output listed:

```ruby
Scenario.define 'my-scenario', 'What it proves, in one line', outputs: %w[tcp redis] do
  start_collector
  start_app(logstash: { buffer_max_interval: 5 }) # any config.logstash option
  request_every_worker(100)                       # at least 100 requests, each logs one record
  wait_for_records                                # optional: until all have arrived
  app.stop                                        # SIGTERM, and wait for the exit
  compare                                         # every record once and intact, or the scenario fails
end
```

The methods you can use are in `support/scenario.rb` and, for `app`, in `support/app.rb`. Some rules that keep the tests reliable:

- Never sleep to wait for something. Use `wait_until` with a condition.
- If the docs allow records to be lost or repeated in your scenario, pass exactly those to `compare` as `may_miss` and `may_repeat`, and say in a comment where the docs allow it.
- Check that the scenario can fail, for example by running it against an old version of the gem.

## Testing a built gem

By default the app uses the checkout. To test a built gem, such as the one for a release, install it and give its version:

```sh
gem build logstash-logger.gemspec
gem install ./logstash-logger-2.0.0.gem
LOGSTASH_LOGGER_VERSION=2.0.0 bundle exec rake e2e
```

A version that is not installed comes from rubygems.org. The first line of the output shows which version ran and from where; for an installed gem that is a directory of installed gems, not the checkout.
