require 'tmpdir'
require 'fileutils'
require_relative 'app'
require_relative 'collectors'
require_relative 'comparison'

module E2E
  # A scenario for one kind of output. The block from scenarios.rb runs inside
  # an instance of this class, so it can use its public methods.
  class Scenario
    ALL = []

    def self.define(name, description, outputs:, &steps)
      outputs.each { |output| ALL << new("#{name}:#{output}", description, output, steps) }
    end

    attr_reader :name, :description, :app, :collector

    def initialize(name, description, output, steps)
      @name, @description, @output, @steps = name, description, output, steps
    end

    # Returns :passed, :failed or :skipped
    def run
      return :skipped if @output == 'redis' && !RedisCollector.available?

      @dir = Dir.mktmpdir('logstash-logger-e2e-')
      @collectors = []
      begin
        instance_exec(&@steps)
        :passed
      rescue StandardError => e
        report(e)
        :failed
      end
    ensure
      @app&.kill
      @collectors&.each(&:close)
      FileUtils.remove_entry(@dir) if @dir
    end

    # --- For use in scenarios ---

    # The kind of output this run is for, such as 'tcp'
    attr_reader :output

    # Starts a collector. The first one is also available as +collector+.
    def start_collector(kind = output, **options)
      COLLECTORS.fetch(kind).new(@dir, **options).tap do |new_collector|
        @collectors << new_collector
        @collector ||= new_collector
        new_collector.start
      end
    end

    # Prepares the app to log to the collector. +logstash+ has more options for
    # config.logstash. The buffer is large, so that a burst of requests does
    # not overflow it: dropping records is then allowed.
    def new_app(logstash: {}, **options)
      buffer = { buffer_max_items: 100_000, buffer_max_interval: 1 }
      @app = AppProcess.new(@dir, logstash: buffer.merge(collector&.options || {}, logstash), **options)
    end

    def start_app(**options)
      new_app(**options).start_puma
    end

    # Sends at least +count+ requests, and until every worker has answered one
    def request_every_worker(count, **options)
      app.requests(count, **options) { |pids| pids.size >= app.workers }
    end

    def wait_until(description, **options, &condition)
      E2E.wait_until(description, **options, &condition)
    end

    # Waits until the collector has these records, by default all so far
    def wait_for_records(ids = logged_ids)
      wait_until("#{ids.size} records have arrived") { (ids - collector.received.map(&:id)).empty? }
    end

    def logged_ids
      app.logged.map(&:id)
    end

    def expect(condition, message)
      raise Failure, message unless condition
    end

    # Call when the app has stopped. Takes the options of Comparison.
    def compare(with = collector, **allowed)
      with.finish
      expect(app.logged.any?, 'The app logged nothing')
      comparison = Comparison.new(app.logged, with.received, **allowed)
      expect(comparison.ok?, "What the #{COLLECTORS.key(with.class)} collector received is not what the app logged:\n#{comparison}")
    end

    private

    def report(error)
      puts "\n#{error.is_a?(Failure) ? error.message : error.full_message(highlight: false)}"
      return unless app
      # A scenario that stopped early has not compared anything yet
      if collector && !error.message.include?('is not what the app logged')
        puts 'Compared with what the app logged until then:', Comparison.new(app.logged, collector.received)
      end
      lines = app.log.lines
      puts "The app's log#{" (last 100 of #{lines.size} lines)" if lines.size > 100}:"
      puts lines.last(100).map { |line| "  | #{line[0, 500].chomp}" }
    rescue StandardError => e
      puts "Could not report more: #{e.class} #{e.message}"
    end
  end
end
