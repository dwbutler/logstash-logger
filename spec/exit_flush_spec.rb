require 'logstash-logger'
require 'io/wait'
require 'json'
require 'rbconfig'
require 'socket'
require 'tempfile'
require 'weakref'
require 'java' if RUBY_ENGINE == 'jruby'
require_relative 'support/recording_device'

describe LogStashLogger::Buffer, 'exit-time flush' do
  # A process of its own, so the exit is real. Nothing in it flushes or closes
  # a logger, and the timers never come due.
  it 'sends the buffered records when the process ends, except for devices that opted out' do
    script = <<~'RUBY'
      require 'logstash-logger'

      # Its failure escapes buffer_flush, because the hook raises
      class RaisingDevice < LogStashLogger::Device::Connectable
        def connect
          raise IOError, 'collector down'
        end

        def on_flush_error(_error)
          warn 'raising from the exit-time flush'
          raise 'hook failed'
        end
      end

      tcp = { type: :tcp, host: '127.0.0.1', port: Integer(ARGV[0]), buffer_max_interval: 3600 }
      first = LogStashLogger.new(**tcp)
      raising = RaisingDevice.new(buffer_max_interval: 3600)
      second = LogStashLogger.new(**tcp)
      opted_out = LogStashLogger.new(**tcp, buffer_flush_at_exit: false)

      2.times { |i| first.info("first-#{i}") }
      raising.write('never sent')
      2.times { |i| second.info("second-#{i}") }
      opted_out.info('opted out')
    RUBY

    server = TCPServer.new('127.0.0.1', 0)
    status, stderr = run_ruby(script, server.addr[1].to_s)

    received = received_messages(server)
    expect(received).to match_array(%w[first-0 first-1 second-0 second-1]),
      "received #{received.inspect}, child: #{status.inspect}, stderr:\n#{stderr}"
    expect(stderr).to include('raising from the exit-time flush')
    expect(status).to be_success, "child: #{status.inspect}, stderr:\n#{stderr}"
  ensure
    server&.close
  end

  it 'lets closed devices that nothing references be garbage-collected' do
    # Built on another thread, whose stack is gone by the time of the check
    refs = Thread.new do
      devices = Array.new(50) do
        RecordingDevice.new(buffer_flush_at_exit: true, buffer_max_interval: 3600)
      end
      timers = devices.map(&:timer)
      # JRuby can keep a thread that is killed while it starts, and with it the
      # device, so let every timer reach its sleep first
      wait_until { timers.all?(&:stop?) }
      devices.each(&:close)
      timers.each { |timer| timer.join(5) } # a running timer keeps its device alive
      devices.map { |device| WeakRef.new(device) }
    end.value

    alive = refs.size
    wait_until(timeout: 10) do
      collect_garbage
      alive = refs.count(&:weakref_alive?)
      alive < 25
    end

    # Not zero: the collector may keep a few objects longer. A leak keeps all 50.
    expect(alive).to be < 25
  end

  # GC.start alone often collects nothing on JRuby, so ask the JVM itself
  def collect_garbage
    GC.start
    java.lang.System.gc if RUBY_ENGINE == 'jruby'
  end

  # Runs the script in a new Ruby process and returns its status and stderr.
  # The limit is generous because JRuby starts slowly.
  def run_ruby(script, *args, limit: 60)
    Tempfile.create('child-stderr') do |stderr|
      lib = File.expand_path('../lib', __dir__)
      pid = Process.spawn(RbConfig.ruby, '-I', lib, '-e', script, *args, err: stderr.path)
      child = Process.detach(pid)
      unless child.join(limit)
        Process.kill(:KILL, pid)
        child.join
        raise "child still running after #{limit} seconds, stderr:\n#{File.read(stderr.path)}"
      end
      [child.value, File.read(stderr.path)]
    end
  end

  # For use once the sender has exited: its connections are then all waiting
  # to be accepted, and each one ends.
  def received_messages(server)
    messages = []
    while server.wait_readable(0.5)
      connection = server.accept
      messages.concat(connection.each_line.map { |line| JSON.parse(line)['message'] })
      connection.close
    end
    messages
  end
end
