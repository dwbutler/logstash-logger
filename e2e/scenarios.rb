require_relative 'support/scenario'

module E2E
  NETWORK = %w[tcp tls http redis].freeze

  Scenario.define 'traffic', 'Concurrent requests to several workers: every record once, each worker on its own connection',
    outputs: NETWORK do
    start_collector
    start_app
    request_every_worker(200)
    wait_for_records
    app.stop
    compare
  end

  Scenario.define 'autoflush', 'The same with config.autoflush_log = true, the default of Rails: every log call sends',
    outputs: NETWORK do
    start_collector
    start_app(autoflush: true)
    request_every_worker(200)
    app.stop
    compare
  end

  # The parent has a connection and records in its buffer when it forks: the
  # 20th record filled the buffer and was sent, the rest waits.
  Scenario.define 'boot', 'Records logged before the fork arrive once, from the parent, whose connection survives its workers',
    outputs: NETWORK do
    start_collector
    start_app(boot_records: 30, logstash: { buffer_max_items: 20, drop_messages_on_full_buffer: false })
    request_every_worker(20)
    wait_for_records

    # A worker ends and Puma forks another one, before which the parent logs again
    app.signal(:TERM, app.booted.first)
    wait_until('Puma has replaced the worker') { app.booted.size == app.workers + 1 }
    wait_for_records
    app.stop
    compare

    if output != 'http' # which uses a connection for each request
      parent_ids = app.logged.select { |record| record.pid == app.pid }.map(&:id)
      connections = collector.received.select { |record| parent_ids.include?(record.id) }.map(&:connection).uniq
      expect(connections.size == 1, "The parent needed #{connections.size} connections: #{connections.join(', ')}")
    end
  end

  # Nothing but the exit sends the records: the timer is an hour away
  Scenario.define 'stop', 'SIGTERM: the records still in the buffers are sent at exit', outputs: NETWORK do
    start_collector
    start_app(logstash: { buffer_max_interval: 3600 })
    request_every_worker(100)
    expect(collector.received.empty?, 'Records arrived before the app was stopped, so this proves nothing')
    app.stop
    compare
  end

  # Again nothing else sends: the timer is an hour away and the app keeps running
  Scenario.define 'force-flush', 'logger.flush(force: true): the records arrive at once, and the logger stays open and keeps working',
    outputs: NETWORK do
    start_collector
    start_app(boot_records: 0, logstash: { buffer_max_interval: 3600 })
    2.times do
      request_every_worker(50, force_flush: true)
      wait_for_records(app.logged.reject { |record| record.pid == app.pid }.map(&:id)) # the parent does not flush
    end

    request_every_worker(50)
    app.stop
    compare
    next if output == 'http' # which uses a connection for each request
    connections = collector.received.select(&:id).map(&:connection).uniq
    expect(connections.size == app.workers + 1, "#{app.workers} workers and their parent needed #{connections.size} connections")
  end

  Scenario.define 'phased-restart', 'SIGUSR1 under load: the workers are replaced one by one, nothing is lost or repeated',
    outputs: NETWORK do
    start_collector
    start_app(mode: 'phased')
    old_workers = app.booted
    request_every_worker(20)
    app.signal(:USR1)
    app.requests_during_restart do
      app.booted(phase: 1).size == app.workers && old_workers.none? { |pid| app.alive?(pid) }
    end
    app.stop
    compare
  end

  # Worker 0 is the one that forks here, while it has a connection, a flush
  # thread and records of its own requests in its buffer.
  Scenario.define 'refork', 'SIGURG under load with fork_worker: a worker that is in use forks the others, nothing is lost',
    outputs: NETWORK do
    start_collector
    start_app(mode: 'refork')
    first, *old_workers = app.booted
    request_every_worker(20)
    app.signal(:URG)
    app.requests_during_restart do
      app.booted(phase: 1).size == old_workers.size && old_workers.none? { |pid| app.alive?(pid) }
    end
    expect(app.alive?(first), 'Worker 0 was replaced, so it did not fork the others')
    app.stop
    compare
  end

  # What docs/buffering.md allows here:
  # - TCP does not acknowledge, so records sent before a worker notices that the
  #   collector is gone can be lost. HTTP and Redis do acknowledge.
  # - Records that are sent again can be repeated.
  # Every other record must arrive, and the ones from before and after the
  # outage must arrive once.
  Scenario.define 'outage', 'The collector goes down and comes back: buffered records arrive afterwards',
    outputs: NETWORK do
    start_collector
    start_app
    request_every_worker(50)
    wait_for_records
    before = logged_ids

    collector.stop
    unnoticed = []
    if %w[tcp tls].include?(output)
      app.requests(1) { (app.booted - app.pids_reporting(/./)).empty? }
      unnoticed = logged_ids - before
    end
    request_every_worker(50)
    during = logged_ids - before

    collector.start
    wait_for_records(during - unnoticed)
    request_every_worker(50)
    app.stop
    compare(may_miss: unnoticed, may_repeat: during)
  end

  # No write fails or times out here, so nothing excuses a lost record. Only for
  # the outputs that get no acknowledgement and can exit before all is read.
  Scenario.define 'late-reader', 'The collector is behind when the app exits: what was sent before the exit still arrives',
    outputs: %w[tcp tls] do
    start_collector(reading: false)
    start_app(logstash: { buffer_max_interval: 3600 })
    request_every_worker(60, bytes: 5_000)
    app.stop
    compare
  end

  # docs/outputs.md and docs/buffering.md give the limits. At exit a process can
  # wait for a running flush, then connect and write once more itself. The
  # workers stop first, then the parent.
  Scenario.define 'stalled', 'The collector accepts connections but reads nothing: requests are answered, the app exits in time',
    outputs: %w[tcp tls] do
    limits = { connect_timeout: 2, write_timeout: 2, final_flush_timeout: 3 }
    slack = 10 # for a busy machine
    start_collector(reading: false, receive_buffer: 16_384) # so that writers get stuck soon
    start_app(logstash: { buffer_max_items: 50, **limits })

    request_limit = limits[:connect_timeout] + limits[:write_timeout] + slack
    app.requests(100, bytes: 100_000, limit: request_limit) do
      (app.booted - app.pids_reporting(/timed out/)).empty?
    end
    request_every_worker(50, bytes: 100_000, limit: request_limit)

    app.stop(limit: 2 * limits.values.sum + slack)
    # Lost and repeated records are allowed here. What does arrive has to be
    # intact, except for a record that was being written at the timeout.
    compare(may_miss: logged_ids, may_repeat: logged_ids, may_cut_off: true)
  end

  # Every log call tries to send here, but after one that timed out nothing may
  # try again for an hour, so all requests that follow have to be quick. What
  # may be lost is the same as in 'outage'.
  Scenario.define 'unresponsive', 'The collector stops answering: one request per worker waits, the others are quick, the records arrive later',
    outputs: %w[tls] do
    start_collector
    start_app(autoflush: true, logstash: { buffer_max_interval: 3600, connect_timeout: 3 })
    request_every_worker(20)
    wait_for_records
    before = logged_ids

    collector.stop
    collector.start(answering: false)
    app.requests(1) { (app.booted - app.pids_reporting(/./)).empty? }
    unnoticed = logged_ids - before
    app.requests(1) { (app.booted - app.pids_reporting(/timed out/)).empty? }
    request_every_worker(100, limit: 2.5) # less than connect_timeout
    during = logged_ids - before

    collector.answer
    request_every_worker(20, force_flush: true)
    wait_for_records(logged_ids - unnoticed)
    app.stop
    compare(may_miss: unnoticed, may_repeat: during)
  end

  Scenario.define 'daemon', 'logger.close, then Process.daemon: nothing is lost or repeated', outputs: NETWORK do
    start_collector
    new_app(boot_records: 20).run_daemon
    expect(app.logged.map(&:pid).uniq.size == 2, 'Not logged by two processes')
    compare
  end

  Scenario.define 'multi-logger', 'A file and a network output: both get every record once', outputs: %w[tcp] do
    network = start_collector
    file = start_collector('file')
    start_app(logstash: { type: 'multi_logger', outputs: [file.options, network.options] })
    request_every_worker(100)
    app.stop
    compare(network)
    compare(file)
  end
end
