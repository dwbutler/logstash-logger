require 'logstash-logger'
require 'io/wait'
require 'json'
require 'rbconfig'
require 'socket'
require 'tempfile'
require 'weakref'
require 'java' if RUBY_ENGINE == 'jruby'
require_relative 'support/recording_device'

describe LogStashLogger::Buffer do
  describe 'accounting when the buffer is reset during a flush' do
    it 'keeps outgoing_count at zero after the in-flight flush finishes' do
      device = RecordingDevice.new(buffer_max_interval: 3600)
      release = Queue.new
      blocked = Queue.new
      device.gate = -> { blocked << true; release.pop }
      3.times { |i| device.write("r#{i}") }

      flusher = Thread.new { device.buffer_flush(force: true) }
      blocked.pop
      device.reset
      device.gate = nil
      release << true
      flusher.join(5)

      expect(device.state[:outgoing_count]).to eq(0)
      expect(device.state[:pending_count]).to eq(0)
    end
  end

  describe 'a final flush that waits behind another flush' do
    it 'flushes records written after a reset while it waited' do
      device = RecordingDevice.new(buffer_max_interval: 3600)
      release = Queue.new
      blocked = Queue.new
      device.gate = -> { blocked << true; release.pop }
      device.write('first')
      flusher = Thread.new { device.buffer_flush(force: true) }
      blocked.pop

      final = Thread.new { device.buffer_flush(final: true) }
      wait_until { final.status == 'sleep' }
      device.reset
      device.write('after reset')
      device.gate = nil
      release << true
      flusher.join(5)
      final.join(5)

      expect(device.lines).to eq(['first', 'after reset'])
    end
  end

  describe 'drop_messages_on_flush_error' do
    it 'keeps the timer running after a failed timed flush' do
      device = RecordingDevice.new(buffer_max_interval: 0.1, drop_messages_on_flush_error: true)
      device.fail_connect = true
      state_before = device.state
      device.write('dropped')
      # The failed flush resets the buffer (dropping 'dropped'); wait for that
      # reset so the next record is not written into the state being discarded.
      wait_until { !device.state.equal?(state_before) }
      timer = device.timer

      device.fail_connect = false
      device.write('delivered')
      # The record is written before the flush updates its counts
      wait_until { device.lines.include?('delivered') && device.state[:outgoing_count] == 0 }

      expect(timer).to be_alive
      expect(device.state[:outgoing_count]).to eq(0)
      expect(device.lines).to eq(['delivered'])
    end
  end
end

# Puts every record back to retry, as the AWS outputs do when throttled.
class RequeueingDevice < RecordingDevice
  attr_reader :attempts

  def write_batch(messages, group = nil)
    @attempts = (@attempts || 0) + 1
    buffer_requeue(messages, group)
  end
end

# Puts back the records of one group, as an output does for a throttled request.
class GroupRequeueingDevice < RecordingDevice
  def write_batch(messages, group = nil)
    return buffer_requeue(messages, group) if group == 'throttled'
    super
  end
end

describe LogStashLogger::Buffer, 'when the buffer is full' do
  it 'keeps a requeue in one group as a failure when a later group succeeds' do
    device = GroupRequeueingDevice.new(buffer_max_interval: 3600)
    device.buffer_receive('a', 'throttled')
    device.buffer_receive('b', 'ok')
    device.buffer_flush(force: true)

    expect(device.state[:last_flush_error]).not_to be_nil
  end

  it 'waits buffer_max_interval between retries when the output puts records back' do
    device = RequeueingDevice.new(buffer_max_items: 1, buffer_max_interval: 0.5, drop_messages_on_full_buffer: false)
    writer = Thread.new { 2.times { |i| device.write("r#{i}") } }
    sleep 1.2
    writer.kill
    writer.join(1)

    # One attempt when the buffer fills, the timer's, and the blocked
    # writer's every buffer_max_interval; not one every 0.1 seconds.
    expect(device.attempts).to be_between(1, 6)
  end

  it 'flushes from the log call that reaches buffer_max_items' do
    device = RecordingDevice.new(buffer_max_items: 3, buffer_max_interval: 3600)
    %w[r1 r2 r3].each { |r| device.write(r) }

    expect(device.lines).to eq(%w[r1 r2 r3])
  end

  it 'flushes a burst larger than buffer_max_items instead of discarding it' do
    device = RecordingDevice.new(buffer_max_items: 50, buffer_max_interval: 3600)
    records = (1..60).map { |i| "r#{i}" }
    records.each { |r| device.write(r) }
    device.buffer_flush(force: true)

    expect(device.lines).to eq(records)
    expect(device.error_log.string).not_to include('Buffer Full')
  end

  context 'while a flush is still in progress' do
    let(:device) { RecordingDevice.new(buffer_max_items: 5, buffer_max_interval: 0.05) }
    let(:release) { Queue.new }
    let(:blocked) { Queue.new }

    before do
      device.gate = -> { blocked << true; release.pop }
      # The write that fills the buffer may flush it itself, so write from
      # another thread
      @writer = Thread.new { (1..5).each { |i| device.write("queued-#{i}") } }
      blocked.pop # a flush (the timer's or that write's) is now writing the first record
    end

    after do
      device.gate = nil
      release << true
      @writer.join(5)
    end

    it 'drops only the new records and keeps the flush running' do
      timer = device.timer
      (1..7).each { |i| device.write("overflow-#{i}") }

      expect(timer).to be_alive
      device.gate = nil
      release << true
      wait_until { device.lines.size == 5 }
      device.write('after')
      # The timer's flush can still hold the flush lock after writing its
      # last record; a final flush waits for it instead of skipping.
      device.buffer_flush(final: true)

      expect(device.lines).to eq((1..5).map { |i| "queued-#{i}" } + ['after'])
    end

    it 'reports the full buffer once, then how many records were dropped' do
      (1..7).each { |i| device.write("overflow-#{i}") }
      device.gate = nil
      release << true
      wait_until { device.lines.size == 5 }
      device.write('after')
      # The timer's flush may be the one that reports the drops, and it logs
      # after writing its last record
      wait_until { device.error_log.string.include?('Dropped 7 records') }

      expect(device.error_log.string.scan('Buffer Full').size).to eq(1)
      expect(device.error_log.string).to include('Dropped 7 records because the buffer was full')
    end
  end

  it 'reports the dropped records when a flush makes room, without another log call' do
    device = RecordingDevice.new(buffer_max_items: 1, buffer_max_interval: 3600)
    device.fail_connect = true
    device.write('kept')
    device.write('dropped')
    expect(device.error_log.string).not_to include('Dropped')

    device.fail_connect = false
    device.buffer_flush(force: true)
    expect(device.error_log.string).to include('Dropped 1 records')
  end

  it 'reports the dropped records before a reset discards the buffer' do
    device = RecordingDevice.new(buffer_max_items: 1, buffer_max_interval: 3600)
    device.fail_connect = true
    device.write('kept')
    device.write('dropped')
    device.reset

    expect(device.error_log.string).to include('Dropped 1 records')
  end

  context 'with drop_messages_on_full_buffer: false' do
    it 'waits for room and reports it once' do
      device = RecordingDevice.new(buffer_max_items: 2, buffer_max_interval: 0.05, drop_messages_on_full_buffer: false)
      release = Queue.new
      blocked = Queue.new
      device.gate = -> { blocked << true; release.pop }
      # The write that fills the buffer may flush it itself, so write from
      # another thread
      filler = Thread.new { device.write('a'); device.write('b') }
      blocked.pop

      writer = Thread.new { device.write('c') }
      sleep 0.5
      expect(writer).to be_alive
      expect(device.error_log.string.scan('Buffer Full').size).to eq(1)

      device.gate = nil
      release << true
      expect(writer.join(5)).not_to be_nil
      filler.join(5)
      wait_until { device.lines.include?('c') }
      expect(device.lines).to eq(%w[a b c])
    end
  end
end

describe 'recovering from a failed write' do
  it 'keeps buffering, and reconnects on the next flush' do
    device = RecordingDevice.new(buffer_max_interval: 0.05)
    device.fail_connect = true
    device.write('first')
    wait_until { device.connects >= 1 }
    timer = device.timer
    device.fail_connect = false
    wait_until { device.lines.include?('first') }

    expect(timer).to be_alive
    expect(device.lines).to eq(['first'])
  end

  it 'leaves #reset usable' do
    device = RecordingDevice.new(buffer_max_interval: 0.05)
    device.reset
    device.write('after reset')
    wait_until { device.lines.include?('after reset') }
    expect(device.timer).to be_alive
  end

  it 'keeps the Redis flush timer running after a transient error' do
    redis = double('redis')
    calls = 0
    allow(redis).to receive(:rpush) { calls += 1; raise ::Redis::CannotConnectError, 'down' if calls == 1 }
    allow(redis).to receive(:quit)
    allow(::Redis).to receive(:new).and_return(redis)
    device = LogStashLogger::Device.new(type: :redis, buffer_max_interval: 0.05, buffer_flush_at_exit: false,
                                        error_logger: ::Logger.new(StringIO.new))
    timer = device.instance_variable_get(:@flush_timer_thread)
    device.write('a')
    wait_until { calls >= 2 }

    expect(timer).to be_alive
    expect(calls).to be >= 2
  end

  it 'keeps the Kinesis flush timer running after a transient error' do
    client = double('kinesis')
    calls = 0
    allow(client).to receive(:put_records) do |params|
      calls += 1
      raise Seahorse::Client::NetworkingError.new(StandardError.new('reset')) if calls == 1
      Aws::Kinesis::Types::PutRecordsOutput.new(failed_record_count: 0, records: params[:records].map { Aws::Kinesis::Types::PutRecordsResultEntry.new })
    end
    allow(Aws::Kinesis::Client).to receive(:new).and_return(client)
    device = LogStashLogger::Device.new(type: :kinesis, aws_region: 'us-east-1', buffer_max_interval: 0.05,
                                        buffer_flush_at_exit: false, error_logger: ::Logger.new(StringIO.new))
    timer = device.instance_variable_get(:@flush_timer_thread)
    device.write('a')
    wait_until { calls >= 2 }

    expect(timer).to be_alive
    expect(calls).to be >= 2
  end
end

describe LogStashLogger::Device::Connectable, '#close' do
  it 'reconnects and restarts the flush timer on the next write' do
    device = RecordingDevice.new(buffer_max_interval: 3600)
    device.write('before')
    device.close
    expect(device.timer).to be_nil
    expect(device).not_to be_connected

    device.write('after')
    expect(device.timer).to be_alive
    device.buffer_flush(force: true)
    expect(device.lines).to eq(['before', 'after'])
  end

  it 'keeps the records the final flush could not send, without retrying them while closed' do
    device = RecordingDevice.new(buffer_max_interval: 3600)
    device.fail_connect = true
    device.write('left over')
    device.close

    expect(device.state[:pending_count]).to eq(1)
    expect(device.timer).to be_nil

    device.fail_connect = false
    device.buffer_flush(force: true)
    expect(device.lines).to eq(['left over'])
  end

  # A send that fails while the device is being closed puts its batch back,
  # as any failed send does. The closed device does not retry it on a timer;
  # the next flush sends it.
  it 'keeps a batch whose send fails during close for the next flush' do
    device = RecordingDevice.new(buffer_max_interval: 3600)
    send_in_progress = Queue.new
    fail_the_send = Queue.new
    # Runs inside the socket write: pause there until told to fail. Only the
    # first send fails.
    device.gate = lambda do
      device.gate = nil
      send_in_progress << true
      fail_the_send.pop
      raise IOError, 'closed stream'
    end

    device.write('a')
    flusher = Thread.new { device.buffer_flush(force: true) }
    send_in_progress.pop # 'a' has left the pending queue and is being sent
    device.close(flush: false)
    fail_the_send << true
    expect(flusher.join(5)).to be_truthy

    expect(device.state[:pending_count]).to eq(1)
    expect(device.timer).to be_nil

    device.buffer_flush(force: true)
    expect(device.lines).to eq(['a'])
  end

  # close kills the timer. A kill raises nothing the flush could rescue, unlike
  # the failed send above.
  context 'while the flush timer is sending a batch' do
    let(:sending) { Queue.new }

    # Pauses the timer inside a socket write until close kills it
    def hold_send
      sending << Thread.current
      Queue.new.pop
    end

    def close_during_send(device)
      timer = device.timer
      expect(sending.pop).to equal(timer)
      device.close(flush: false)
      expect(timer.join(5)).to be_truthy
      expect(device.timer).to be_nil
      device.gate = nil
    end

    it 'keeps the batch for the next flush' do
      device = RecordingDevice.new(buffer_max_interval: 0.05)
      device.gate = -> { hold_send }
      device.write('a')
      close_during_send(device)

      device.write('b')
      device.buffer_flush(final: true)
      expect(device.lines).to contain_exactly('a', 'b')
    end

    it 'does not stay full when the batch was buffer_max_items long' do
      device = RecordingDevice.new(buffer_max_items: 1, buffer_max_interval: 0.05)
      timer = device.timer
      # The write that fills the buffer flushes it itself. Fail that send, so
      # the timer retries the batch.
      device.gate = -> { Thread.current.equal?(timer) ? hold_send : raise(IOError, 'closed stream') }
      device.write('a')
      close_during_send(device)

      device.buffer_flush(final: true)
      device.write('b')
      device.buffer_flush(final: true)
      expect(device.lines).to eq(%w[a b])
    end

    it 'does not send the groups it already delivered again' do
      device = RecordingDevice.new(buffer_max_interval: 0.05)
      device.gate = -> { hold_send if device.lines.any? }
      # Keeps the timer from flushing until both groups are in the buffer
      device.state[:flush_mutex].synchronize do
        device.buffer_receive('a', 'delivered')
        device.buffer_receive('b', 'interrupted')
      end
      close_during_send(device)

      device.buffer_flush(final: true)
      expect(device.lines).to eq(%w[a b])
    end
  end

  it 'stops the timer and closes the connection even when the final flush raises' do
    hook_raises = Class.new(RecordingDevice) do
      def on_flush_error(_e)
        raise 'hook failed'
      end
    end
    device = hook_raises.new(buffer_max_interval: 3600)
    device.fail_connect = true
    device.write('a')

    expect { device.close }.not_to raise_error
    expect(device.state[:pending_count]).to eq(1)
    expect(device.timer).to be_nil
    expect(device).not_to be_connected
  end

  it 'stops the flush timer of every closed device' do
    devices = Array.new(10) { RecordingDevice.new(buffer_max_interval: 3600) }
    timers = devices.map(&:timer)
    devices.each(&:close)
    timers.each { |t| t.join(2) }
    expect(timers).to all(satisfy { |t| !t.alive? })
  end

  it 'starts a single timer when several threads write after close' do
    device = RecordingDevice.new(buffer_max_interval: 3600)
    device.close
    go = Queue.new
    writers = Array.new(10) { |i| Thread.new { go.pop; device.write("after-#{i}") } }
    # Counts only the threads the writers start: threads left over from
    # other examples may start threads of their own meanwhile
    started = Queue.new
    allow(Thread).to receive(:new).and_wrap_original do |original, *args, &block|
      started << true if writers.include?(Thread.current)
      original.call(*args, &block)
    end
    writers.size.times { go << true }
    writers.each(&:join)

    expect(started.size).to eq(1)
    expect(device.timer).to be_alive
  end

  it 'completes when called from inside a timed flush' do
    device = RecordingDevice.new(buffer_max_interval: 0.05)
    closed = Queue.new
    device.gate = -> { device.gate = nil; device.close(flush: false); closed << Thread.current }
    device.write('a')
    timer = closed.pop
    timer.join(2)

    expect(timer).not_to be_alive
    expect(device.timer).to be_nil
  end
end

describe LogStashLogger::Buffer, 'exit-time flush' do
  it 'keeps a closed device registered, since it can be used again' do
    device = RecordingDevice.new(buffer_flush_at_exit: true)
    expect(LogStashLogger::Buffer::AT_EXIT_REGISTRY[device]).to be(true)
    device.close
    expect(LogStashLogger::Buffer::AT_EXIT_REGISTRY[device]).to be(true)
  end

  it 'does not register a device when buffer_flush_at_exit is false' do
    device = RecordingDevice.new(buffer_flush_at_exit: false)
    expect(LogStashLogger::Buffer::AT_EXIT_REGISTRY.key?(device)).to be(false)
  end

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
    devices = Thread.new do
      Array.new(50) do
        device = RecordingDevice.new(buffer_flush_at_exit: true, buffer_max_interval: 3600)
        timer = device.timer
        device.close
        timer.join(5) # a running timer keeps its device alive
        WeakRef.new(device)
      end
    end.value

    alive = devices.size
    wait_until(timeout: 10) do
      collect_garbage
      alive = devices.count(&:weakref_alive?)
      alive < 10
    end

    # Not zero: the collector may keep a few objects longer
    expect(alive).to be < 10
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
