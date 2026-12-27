require 'json'
require 'net/http'
require 'rbconfig'
require_relative 'waiting'

module E2E
  # A record the app says it logged
  Logged = Struct.new(:id, :pid, :digest)

  # Runs the app in app/ in processes of its own, and talks to it.
  class AppProcess
    APP = File.expand_path('../app', __dir__)
    BOOTED = /Worker \d+ \(PID: (\d+)\) booted in [\d.]+s, phase: (\d+)/

    attr_reader :pid, :workers

    def initialize(dir, logstash:, mode: 'preload', workers: 3, boot_records: 5, autoflush: false)
      @log = File.join(dir, 'app.log')
      @ledger = File.join(dir, 'ledger')
      @daemon_pid = File.join(dir, 'daemon.pid')
      @workers = workers
      @env = {
        'E2E_DIR' => dir, 'E2E_LEDGER' => @ledger, 'E2E_DAEMON_PID' => @daemon_pid,
        'E2E_LOGSTASH' => JSON.generate(logstash), 'E2E_PUMA_MODE' => mode,
        'E2E_WORKERS' => workers.to_s, 'E2E_BOOT_RECORDS' => boot_records.to_s, 'E2E_AUTOFLUSH' => autoflush.to_s,
        'RAILS_ENV' => 'production', 'REDIS_URL' => nil, 'PUMA_CLI_ARGS' => nil
      }
    end

    def start_puma
      spawn_app('-S', 'puma', '-C', "#{APP}/puma.rb", "#{APP}/config.ru")
      E2E.wait_until('all workers have booted') { check_running && booted(phase: 0).size == workers }
      @port = Integer(log[/Listening on http:\/\/127\.0\.0\.1:(\d+)/, 1])
    end

    # Returns when the daemon has ended too
    def run_daemon
      spawn_app("#{APP}/daemon.rb")
      wait_for_exit
      daemon = E2E.wait_until('the daemon has started') { File.exist?(@daemon_pid) && File.read(@daemon_pid)[/\d+/] }
      E2E.wait_until('the daemon has exited') { !alive?(daemon.to_i) }
    end

    # Pids of the workers that have booted, all or those of one phase
    def booted(phase: nil)
      log.scan(BOOTED).filter_map { |pid, in_phase| pid.to_i if phase.nil? || in_phase.to_i == phase }
    end

    # One request, which logs one record. Returns the pid of the worker, or nil
    # if +may_drop+ and Puma closed the connection without an answer. A Puma
    # worker that stops does that to a connection it has not read from yet, so
    # this can happen during a restart. The app never sees such a request.
    # With +force_flush+, the app calls logger.flush(force: true) before it answers.
    def request(bytes: 200, limit: LIMIT, may_drop: false, force_flush: false)
      http = Net::HTTP.new('127.0.0.1', @port)
      http.open_timeout = http.read_timeout = limit
      http.max_retries = 0
      response = http.post('/records', "bytes=#{bytes}#{'&force_flush=1' if force_flush}")
      raise Failure, "A request got status #{response.code}" unless response.code == '200'
      JSON.parse(response.body)['pid']
    rescue SystemCallError, IOError, Timeout::Error => e
      return if may_drop && [EOFError, Errno::ECONNRESET, Errno::EPIPE].include?(e.class)
      raise Failure, "A request got no answer (limit: #{limit} seconds): #{e.class} #{e.message}"
    end

    # Sends requests from several threads: at least +count+, and then for as
    # long as the block returns false. The block gets the pids that answered.
    def requests(count, threads: 8, time_limit: LIMIT, **options, &enough)
      pids = []
      lock = Mutex.new
      deadline = E2E.now + time_limit
      step = caller_locations.find { |location| location.path.end_with?('scenarios.rb') }
      done = -> { lock.synchronize { pids.size >= count && (enough.nil? || enough.call(pids.uniq)) } }
      Array.new(threads) do
        Thread.new do
          Thread.current.report_on_exception = false # join raises it
          until done.call
            raise Failure, still_waiting(step, pids.tally, time_limit) if E2E.now > deadline
            pid = request(**options)
            lock.synchronize { pids << pid } if pid
          end
        end
      end.each(&:join)
    end

    # Requests for as long as a restart takes, until the block returns true. Two
    # threads that pause, because workers cannot boot if requests take all of
    # the processor.
    def requests_during_restart(&finished)
      requests(100, threads: 2, time_limit: 3 * LIMIT, may_drop: true) do
        sleep 0.02
        finished.call
      end
    end

    def signal(name, pid = @pid)
      Process.kill(name, pid)
    end

    # Stops the app as an init system would. Returns how long that took.
    def stop(limit: LIMIT)
      started = E2E.now
      signal(:TERM)
      status = wait_for_exit(limit: limit)
      unless status.success? || status.termsig == Signal.list['TERM']
        raise Failure, "The app ended with #{status}"
      end
      E2E.now - started
    end

    def wait_for_exit(limit: LIMIT)
      E2E.wait_until('the app has exited', limit: limit) { exited? }
      @status
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end

    def log
      File.exist?(@log) ? File.read(@log) : ''
    end

    # Pids that reported a problem with the output: each line of the error
    # logger has the pid of its process.
    def pids_reporting(pattern)
      log.scan(/#(\d+)\] +(?:ERROR|WARN) -- : (.*)/).filter_map { |pid, message| pid.to_i if message.match?(pattern) }.uniq
    end

    # What the app has logged so far
    def logged
      return [] unless File.exist?(@ledger)
      File.readlines(@ledger).map { |line| Logged.new(*JSON.parse(line).values_at('id', 'pid', 'digest')) }
    end

    # For cleaning up: ends whatever is left, workers included
    def kill
      if @pid
        kill_quietly(-@pid) # the process group
        exited? || Process.wait(@pid)
      end
      kill_quietly(File.read(@daemon_pid).to_i) if File.size?(@daemon_pid)
    end

    private

    def still_waiting(step, answers, time_limit)
      by_worker = booted.map { |pid| "worker #{pid} answered #{answers.fetch(pid, 0)}" }.join(', ')
      "Sent #{answers.values.sum} requests in #{time_limit} seconds, still waiting at #{step}: #{by_worker}"
    end

    def spawn_app(*arguments)
      @pid = Process.spawn(@env, RbConfig.ruby, *arguments, pgroup: true, in: File::NULL, %i[out err] => [@log, 'a'])
    end

    def exited?
      @status ||= Process.wait2(@pid, Process::WNOHANG)&.last
    end

    def check_running
      raise Failure, "The app ended while starting: #{@status}" if exited?
      true
    end

    def kill_quietly(pid)
      Process.kill(:KILL, pid)
    rescue Errno::ESRCH, Errno::EPERM # macOS answers EPERM for a group of zombies
      nil
    end
  end
end
