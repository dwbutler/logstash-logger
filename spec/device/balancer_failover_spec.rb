require 'logstash-logger'
require 'timeout'
require_relative '../support/http_collector'
require_relative '../support/line_collector'
require_relative '../support/recording_device'

describe LogStashLogger::Device::Balancer, 'with an output that is down' do
  let(:errors) { StringIO.new }
  let(:options) { { buffer_max_interval: 3600 } }

  # No spec may hang on an output that is down
  around { |example| Timeout.timeout(30) { example.run } }
  after { balancer.close(flush: false) }

  def held(device)
    state = device.instance_variable_get(:@buffer_state)
    state[:pending_items].values.flatten.map { |record| record.to_s.chomp }
  end

  def log(range)
    range.map { |i| "record-#{i}" }.each { |record| balancer.write("#{record}\n") }
  end

  def choose(device)
    allow(balancer.devices).to receive(:sample) { device }
  end

  [true, false].each do |sync|
    context "on real sockets with sync: #{sync}" do
      let(:live) { LineCollector.new }
      let(:other) { LineCollector.new(start: false) }
      let(:balancer) do
        LogStashLogger::Device.new(
          type: :balancer, sync: sync, buffer_max_items: 10, buffer_flush_at_exit: false,
          error_logger: ::Logger.new(errors), **options,
          outputs: [other, live].map { |collector| { type: :tcp, host: '127.0.0.1', port: collector.port } }
        )
      end
      let(:other_device) { balancer.devices.first }
      let(:accepted_before_failure) { sync ? 1 : 10 }

      after { [live, other].each { |collector| collector.stop rescue nil } }

      it 'sends the records to the output that works' do
        records = log(1..200)
        balancer.flush(force: true)

        waiting = held(other_device)
        expect(waiting.size).to eq(accepted_before_failure)
        wait_until { live.lines.size >= 200 - waiting.size }
        expect(live.lines + waiting).to match_array(records)
        expect(errors.string).not_to match(/Buffer Full|Dropped/)
      end

      it 'does so from several threads, and accounts for every record' do
        8.times.map { |t| Thread.new { log((t * 100)...(t * 100 + 50)) } }.each(&:join)
        balancer.flush(force: true)

        # With a buffer this small, the threads can fill the working output's
        # too while it sends
        waiting = held(other_device)
        dropped = errors.string.scan(/Dropped (\d+) records/).flatten.sum(&:to_i) +
          balancer.devices.sum { |device| device.instance_variable_get(:@buffer_state)[:dropped_count] }
        wait_until { live.lines.size >= 400 - waiting.size - dropped }
        received = live.lines + waiting
        expect(received).to eq(received.uniq)
        expect(received.size + dropped).to eq(400)
      end

      context 'with room for every record' do
        let(:options) { { buffer_max_interval: 3600, buffer_max_items: 1000 } }

        it 'loses none from several threads' do
          records = 8.times.map { |t| Thread.new { log((t * 100)...(t * 100 + 50)) } }.flat_map(&:value)
          balancer.flush(force: true)

          waiting = held(other_device)
          wait_until { live.lines.size >= 400 - waiting.size }
          expect(live.lines + waiting).to match_array(records)
        end
      end

      context 'when it comes back' do
        let(:options) { { buffer_max_interval: 0.2 } }

        it 'sends the waiting records to it, and new ones' do
          records = log(1..50)
          balancer.flush(force: true)
          expect(other_device).to be_buffer_failing

          other.start
          wait_until { !other_device.buffer_failing? }
          records += log(51..100)
          balancer.flush(force: true)

          wait_until { (live.lines + other.lines).size >= 100 }
          expect(live.lines + other.lines).to match_array(records)
          expect(other.lines).to include(match(/record-(5[1-9]|[6-9]\d|100)\z/))
        end

        it 'notices an output that dies later' do
          other.start
          records = log(1..40)
          balancer.flush(force: true)
          wait_until { (live.lines + other.lines).size >= 40 }
          expect(live.lines + other.lines).to match_array(records)
          expect(other.lines).not_to be_empty

          # The system accepts some data for a connection that has just ended
          other.stop
          wait_until do
            balancer.write("unnoticed\n")
            balancer.flush(force: true)
            other_device.buffer_failing?
          end
          records += log(41..80)
          balancer.flush(force: true)
          wait_until { (live.lines + other.lines - ['unnoticed']).size >= 80 }
          expect(live.lines + other.lines - ['unnoticed']).to match_array(records)

          other.start
          wait_until { !other_device.buffer_failing? }
          records += log(81..120)
          balancer.flush(force: true)
          wait_until { (live.lines + other.lines - ['unnoticed']).size >= 120 }
          expect(live.lines + other.lines - ['unnoticed']).to match_array(records)
          expect(other.lines).to include(match(/record-(8[1-9]|9\d|1\d\d)\z/))
        end
      end

      it 'fills the buffers and reports the drops when every output is down' do
        live.stop
        records = log(1..50)
        expect(balancer.devices.map { |device| held(device).size }).to eq([10, 10])
        expect(errors.string.scan('Buffer Full').size).to be_between(1, 2)

        [live, other].each(&:start)
        balancer.flush(force: true)
        wait_until { (live.lines + other.lines).size >= 20 }
        expect(live.lines + other.lines).to match_array(records.first(20))
        expect(errors.string.scan(/Dropped (\d+) records/).flatten.sum(&:to_i)).to eq(30)
      end

      it 'works in a forked process' do
        skip 'fork is not available' unless Process.respond_to?(:fork) && RUBY_ENGINE == 'ruby'

        parent = log(1..50)
        balancer.flush(force: true)
        waiting = held(other_device)
        reader, writer = IO.pipe
        pid = fork do
          log(51..100)
          balancer.flush(force: true)
          writer.write(Marshal.dump(held(other_device)))
          writer.close
          balancer.close(flush: false)
        ensure
          exit!(0)
        end
        writer.close
        child_waiting = Marshal.load(reader.read)
        Process.wait(pid)

        expect(held(other_device)).to eq(waiting)
        expect(child_waiting.size).to eq(accepted_before_failure)
        wait_until { live.lines.size >= 100 - (waiting + child_waiting).size }
        expect(live.lines + waiting + child_waiting)
          .to match_array(parent + (51..100).map { |i| "record-#{i}" })
      end

      it 'switches between HTTP outputs' do
        live_http = HTTPCollector.new
        down = LineCollector.new(start: false)
        http = LogStashLogger::Device.new(
          type: :balancer, sync: sync, buffer_max_items: 10, buffer_max_interval: 0.2,
          buffer_flush_at_exit: false, error_logger: ::Logger.new(errors),
          outputs: [down.port, live_http.port].map { |port| { type: :http, url: "http://127.0.0.1:#{port}/" } }
        )
        received = lambda do |collector, count|
          messages = []
          while messages.size < count && (request = collector.request)
            messages.concat(request.messages)
          end
          messages
        end

        40.times { |i| http.write(%({"message":#{i}})) }
        http.flush(force: true)
        waiting = held(http.devices.first).map { |record| JSON.parse(record)['message'] }
        expect(waiting.size).to be_between(1, accepted_before_failure)
        expect(received.call(live_http, 40 - waiting.size) + waiting).to match_array(0...40)

        back = HTTPCollector.new(port: down.port)
        expect(received.call(back, waiting.size)).to match_array(waiting)
        wait_until { !http.devices.first.buffer_failing? }
        allow(http.devices).to receive(:sample) { http.devices.first }
        http.write('{"message":"new"}')
        http.flush(force: true)
        expect(received.call(back, 1)).to eq(['new'])
      ensure
        http&.close(flush: false)
        [live_http, back].compact.each(&:close)
      end
    end
  end

  # Outputs in memory, for states that are hard to reach with a socket
  context 'when testing it' do
    let(:sync) { true }
    let(:down) { new_output(fail_connect: true) }
    let(:live) { new_output }
    let(:balancer) do
      described_class.new(outputs: [], error_logger: ::Logger.new(errors)).tap do |balancer|
        balancer.devices.push(down, live)
      end
    end

    def new_output(fail_connect: false, **opts)
      RecordingDevice.new(sync: sync, **options, **opts).tap { |device| device.fail_connect = fail_connect }
    end

    # The first record finds out that the output is down
    def notice_failure
      choose(down)
      balancer.write('first')
      expect(down).to be_buffer_failing
    end

    it 'does not make log calls wait for an output that does not answer' do
      notice_failure
      gate = Queue.new
      connecting = Queue.new
      allow(down).to receive(:connect) { connecting << true; gate.pop; raise Errno::ETIMEDOUT }
      test = Thread.new { down.buffer_flush(force: true) }
      connecting.pop

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      4.times.map { |t| Thread.new { 10.times { |i| balancer.write("#{t}-#{i}") } } }.each(&:join)
      balancer.devices.each(&:buffer_failing?)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2

      gate << true
      test.join
      live.flush(force: true)
      expect(live.lines.size).to eq(40)
      expect(down.connects).to eq(1)
    end

    it 'never tests it in a log call while another output works' do
      notice_failure
      gate = Queue.new
      live.gate = -> { gate.pop }
      sender = Thread.new { live.write('sending') }
      wait_until { live.state[:outgoing_count] == 1 }
      60.times { |i| balancer.write("record-#{i}") }

      # The working output's buffer was full, so the rest waits in the other one
      expect(live.state[:pending_count]).to eq(49)
      expect(held(down)).to eq(['first'] + (49..59).map { |i| "record-#{i}" })
      expect(down.connects).to eq(1)
      expect(live.error_log.string + down.error_log.string).not_to match(/Buffer Full|Dropped/)
    ensure
      gate.close
      sender.join
    end

    context 'with a short buffer_max_interval' do
      let(:options) { { buffer_max_interval: 0.1 } }

      def expect_recovery
        down.fail_connect = false
        wait_until { !down.buffer_failing? }
        expect(down).not_to be_buffer_failing
        balancer.write('after')
        balancer.flush(force: true)
        expect(down.lines).to include('after')
      end

      it 'uses it again after a close' do
        notice_failure
        balancer.close
        expect(down.timer).to be_nil

        balancer.write('reopened')
        expect(live.lines).to eq(['reopened'])
        expect_recovery
        expect(down.lines).to eq(%w[first after])
      end

      it 'uses it again after a failure that ended the timer' do
        notice_failure
        allow(down).to receive(:connect).and_raise(LoadError)
        down.timer.report_on_exception = false
        wait_until { !down.timer.alive? }
        allow(down).to receive(:connect).and_call_original

        balancer.write('second')
        expect_recovery
      end

      it 'uses it again when a full buffer started the failed flush' do
        down.sync = false
        config = down.instance_variable_get(:@buffer_config)
        config[:autoflush] = false
        config[:max_items] = 3
        choose(down)
        5.times { |i| balancer.write(i.to_s) }
        expect_recovery
        expect(live.lines + down.lines).to match_array(%w[0 1 2 3 4 after])
      end

      it 'uses it again when the failed records were dropped' do
        notice_failure
        down.send(:reset_buffer)
        expect(held(down)).to be_empty

        balancer.write('test')
        expect_recovery
        expect(down.lines).to eq(%w[test after])
      end
    end

    context 'with drop_messages_on_flush_error' do
      let(:options) { { buffer_max_interval: 3600, drop_messages_on_flush_error: true } }

      it 'gives it one record for each test, also from several threads' do
        notice_failure
        2.times do |round|
          expect(held(down)).to be_empty
          4.times.map { |t| Thread.new { 10.times { |i| balancer.write("#{round}-#{t}-#{i}") } } }.each(&:join)
          expect(held(down).size).to eq(1)
          expect(down.connects).to eq(round + 1) # the log calls did not send it
          down.buffer_flush(force: true) # what the timer does
        end

        live.flush(force: true)
        expect(live.lines.size).to eq(78)
      end
    end

    it 'waits once per buffer_max_interval after a slow failure' do
      attempts = 0
      allow(down).to receive(:connect) { attempts += 1; sleep 0.3; raise Errno::ETIMEDOUT }
      live.fail_connect = true
      choose(down)
      10.times { balancer.write('record') }
      expect(attempts).to eq(1)
    end

    it 'starts afresh in a forked process' do
      notice_failure
      child_pid = Process.pid + 1
      allow(Process).to receive(:pid) { child_pid }
      down.fail_connect = false

      balancer.write('child')
      expect(down.lines).to eq(['child'])
      expect(down.timer).to be_alive
    end

    it 'starts afresh after a reset' do
      notice_failure
      balancer.reset
      expect(down).not_to be_buffer_failing
    end

    it 'does not send a record twice when an error follows its acceptance' do
      down.fail_connect = false
      allow(down).to receive(:buffer_send_offered).and_raise(IOError, 'closed stream')
      choose(down)
      balancer.write('once')

      expect(held(down)).to eq(['once'])
      expect(live.lines).to be_empty
      expect(errors.string).to include('closed stream')
    end

    context 'when every buffer is full' do
      let(:options) { { buffer_max_interval: 3600, buffer_max_items: 1 } }

      before do
        live.fail_connect = true
        2.times { |i| balancer.write("held-#{i}") }
      end

      it 'reports a dropped record once' do
        balancer.write('dropped')
        expect((down.error_log.string + live.error_log.string).scan('Buffer Full').size).to eq(1)
        expect([down, live].sum { |device| device.state[:dropped_count] }).to eq(1)
      end

      context 'with drop_messages_on_full_buffer: false' do
        let(:options) { { buffer_max_interval: 3600, buffer_max_items: 1, drop_messages_on_full_buffer: false } }

        it 'waits for whichever output gets room first' do
          [down, live].each do |device|
            other = ([down, live] - [device]).first
            choose(other)
            writer = Thread.new { balancer.write("waited for #{device.object_id}") }
            expect(writer.join(0.3)).to be_nil

            device.fail_connect = false
            device.buffer_flush(force: true)
            expect(writer.join(5)).to eq(writer)
            device.buffer_flush(force: true)
            expect(device.lines).to include("waited for #{device.object_id}")

            device.fail_connect = true
            device.reconnect rescue nil
            device.write('held again')
          end
        end

        it 'does not try a failing output itself while it waits' do
          # The last failure is long ago, so a log call may flush again
          down.state[:last_flush_error] -= 7200
          events = Queue.new
          gate = Queue.new
          allow(down).to receive(:connect) { events << :connecting; gate.pop; raise Errno::ETIMEDOUT }
          allow(down).to receive(:buffer_wait_for_room).and_wrap_original do |original|
            original.call
            events << :waited
          end
          choose(down)
          writer = Thread.new { balancer.write('waited') }
          expect(events.pop).to eq(:waited)

          live.fail_connect = false
          live.buffer_flush(force: true)
          expect(writer.join(5)).to eq(writer)
          expect(live.lines).to include('waited')
        ensure
          writer.kill.join
        end

        it 'flushes a full output that is not failing' do
          [down, live].each do |device|
            device.fail_connect = false
            device.reset
            device.offer('unsent') # saves the record without sending it
          end
          choose(down)
          balancer.write('waited')

          expect(down.lines).to eq(%w[unsent waited])
        end

        context 'with a short buffer_max_interval' do
          let(:options) { { buffer_max_interval: 0.1, buffer_max_items: 1, drop_messages_on_full_buffer: false } }

          it 'starts dead timers again, and ends when one output recovers' do
            [down, live].each { |device| device.timer.kill.join }
            writer = Thread.new { balancer.write('waited') }
            wait_until { [down, live].all? { |device| device.timer.alive? } }
            expect([down, live].map(&:timer)).to all(be_alive)
            expect(writer.join(0.3)).to be_nil

            live.fail_connect = false
            expect(writer.join(5)).to eq(writer)
            wait_until { live.lines.include?('waited') }
            expect(live.lines).to include('waited')
            expect(down).to be_buffer_failing
          end
        end
      end
    end

    it 'calls a custom output that has only write' do
      custom = Class.new do
        attr_accessor :down
        def lines = (@lines ||= [])

        def write(message)
          raise IOError, 'custom output down' if down
          lines << message
        end
      end.new
      balancer.devices.replace([custom, live])
      choose(custom)
      balancer.write('one')
      custom.down = true
      balancer.write('two')

      expect(custom.lines).to eq(['one'])
      expect(live.lines).to eq(['two'])
      expect(errors.string).to include('custom output down')
    ensure
      balancer.devices.replace([down, live])
    end

    it 'calls the write method of an output that has its own' do
      custom = Class.new(RecordingDevice) { def write(message) = super("custom #{message}") }.new(sync: true)
      balancer.devices.replace([custom])
      balancer.write('one')
      expect(custom.lines).to eq(['custom one'])
    end
  end
end
