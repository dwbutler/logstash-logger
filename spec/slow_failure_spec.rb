require 'logstash-logger'
require 'aws-sdk-firehose'
require 'aws-sdk-kinesis'
require 'net/http'
require 'redis'
require 'ruby-kafka'
require 'socket'
require_relative 'support/recording_device'

# How long threads that log, or call plain flush, wait for a collector that
# does not answer: at most once per buffer_max_interval.
describe 'Failed flushes' do
  # Moves the clock that measures attempts and hold-offs, so nothing has to sleep
  def advance_clock(seconds)
    @clock_offset += seconds
  end

  # The buffer counts from the last successful flush, on the wall clock
  def make_batch_due(device)
    device.instance_variable_get(:@buffer_state)[:last_flush] -= 7200
  end

  # What a Rails request does: a log call, then logger.flush. The batch is due.
  def request(device, record = "record\n")
    device.write(record)
    make_batch_due(device)
    device.flush
  end

  before do
    @clock_offset = 0
    allow(Process).to receive(:clock_gettime).and_wrap_original do |original, *args|
      original.call(*args) + @clock_offset
    end
  end

  # A device whose sends fail the way +failure+ says, and that notes which
  # thread made each attempt
  let(:device_class) do
    Class.new(RecordingDevice) do
      attr_accessor :failure
      def attempts = (@attempts ||= Queue.new)

      def write_batch(messages, group = nil)
        attempts << Thread.current
        failure&.call
        super
      end
    end
  end

  let(:slow_failure) { -> { advance_clock(1); raise IO::TimeoutError, 'timed out' } }
  let(:fast_failure) { -> { raise Errno::EPIPE } }

  def new_device(**opts)
    device_class.new({ buffer_max_interval: 3600 }.merge(opts))
  end

  # The device has a slow failure behind it and one record in its buffer
  def device_holding_off(**opts)
    new_device(**opts).tap do |device|
      device.failure = slow_failure
      request(device, 'held')
    end
  end

  [true, false].each do |sync|
    context "with sync: #{sync}" do
      describe 'on a real socket' do
        let(:errors) { StringIO.new }
        let!(:server) { TCPServer.new('127.0.0.1', 0) } # nobody accepts, so nothing is read or answered

        after { server.close }

        define_method(:socket_device) do |**opts|
          LogStashLogger::Device.new(
            type: :tcp, host: '127.0.0.1', port: server.addr[1], sync: sync, buffer_max_interval: 3600,
            buffer_flush_at_exit: false, error_logger: ::Logger.new(errors), **opts
          )
        end

        def expect_one_timeout(device, record = "record\n")
          attempts = 0
          allow(device).to receive(:write_batch).and_wrap_original do |original, *args|
            attempts += 1
            original.call(*args)
          end
          4.times { request(device, record) }
          expect(attempts).to eq(1)
          expect(errors.string).to match(/timed out/i)
        ensure
          device.close(flush: false)
        end

        it 'waits once for a connect that times out' do
          allow(TCPSocket).to receive(:new) { advance_clock(5); raise Errno::ETIMEDOUT }
          expect_one_timeout(socket_device)
        end

        it 'waits once for a TLS handshake that is never answered' do
          expect_one_timeout(socket_device(ssl_enable: true, connect_timeout: 0.5))
        end

        it 'waits once for a write that times out' do
          expect_one_timeout(socket_device(write_timeout: 0.5), 'x' * (8 * 1024 * 1024))
        end
      end

      [true, false].each do |drop|
        context "with drop_messages_on_flush_error: #{drop}" do
          {
            udp: { host: '127.0.0.1', port: 9 },
            unix: { path: '/nonexistent/logstash.sock' },
            redis: {},
            http: { url: 'http://127.0.0.1:9/' },
            kafka: { topic: 'logs', brokers: 'localhost:9092' },
            kinesis: { aws_region: 'us-east-1' },
            firehose: { aws_region: 'us-east-1' }
          }.each do |type, opts|
            it "waits once on a #{type} output" do
              attempts = 0
              fail_slowly = lambda do |*|
                attempts += 1
                advance_clock(1)
                raise Errno::ETIMEDOUT
              end
              allow(UDPSocket).to receive(:new, &fail_slowly)
              allow(UNIXSocket).to receive(:new, &fail_slowly)
              allow(Net::HTTP).to receive(:start, &fail_slowly)
              allow(Redis).to receive(:new, &fail_slowly)
              allow(Kafka).to receive(:new, &fail_slowly)
              if %i[kinesis firehose].include?(type) # which put the records back themselves
                client = double(type)
                allow(client).to receive(:put_records, &fail_slowly)
                allow(client).to receive(:put_record_batch, &fail_slowly)
                allow(Aws::Kinesis::Client).to receive(:new).and_return(client)
                allow(Aws::Firehose::Client).to receive(:new).and_return(client)
              end

              device = LogStashLogger::Device.new(
                type: type, sync: sync, drop_messages_on_flush_error: drop, buffer_max_interval: 3600,
                buffer_flush_at_exit: false, error_logger: ::Logger.new(IO::NULL), **opts
              )
              4.times { request(device) }

              expect(attempts).to eq(1)
            end
          end

          it 'waits once when each record fills the buffer' do
            device = device_holding_off(sync: sync, drop_messages_on_flush_error: drop, buffer_max_items: 1)
            3.times { request(device) }

            expect(device.attempts.size).to eq(1)
          end
        end
      end

      it 'tries again after buffer_max_interval' do
        device = device_holding_off(sync: sync)
        advance_clock(3599.5)
        request(device)
        expect(device.attempts.size).to eq(1)

        advance_clock(1)
        request(device)
        expect(device.attempts.size).to eq(2)
      end

      it 'lets only one of several threads wait' do
        device = new_device(sync: sync)
        waiting = Queue.new
        release = Queue.new
        device.failure = -> { waiting << true; release.pop; slow_failure.call }
        first = Thread.new { request(device) }
        waiting.pop
        others = Array.new(5) { Thread.new { request(device) } }
        expect(others.map { |thread| thread.join(5) }).to all(be_truthy)
        device.failure = slow_failure
        release << true
        first.join(5)
        request(device)

        expect(device.attempts.size).to eq(1)
      end

      # Rack::Timeout and Timeout.timeout do this to a request
      it 'counts an attempt that a timeout around the caller ended' do
        interrupt = Class.new(Exception)
        device = new_device(sync: sync)
        device.failure = -> { advance_clock(1); raise interrupt }
        expect { request(device) }.to raise_error(interrupt)
        3.times { request(device) }

        expect(device.attempts.size).to eq(1)
      end

      it 'sends at once again after a successful flush' do
        device = device_holding_off(sync: sync)
        device.failure = nil
        device.flush(force: true)
        expect(device.lines).to eq(['held'])

        request(device, 'next')
        expect(device.lines).to eq(%w[held next])
      end

      it 'sends at once after a reset' do
        device = device_holding_off(sync: sync)
        device.failure = nil
        device.reset
        request(device, 'next')

        expect(device.lines).to eq(['next'])
      end

      it 'sends at once in a forked process' do
        device = device_holding_off(sync: sync)
        device.failure = nil
        child_pid = Process.pid + 1
        allow(Process).to receive(:pid) { child_pid }
        request(device, 'child')

        expect(device.lines).to eq(['child'])
      end

      {
        'flush(force: true)' => ->(device) { device.flush(force: true) },
        'close' => ->(device) { device.close },
        'the flush at exit' => ->(device) { device.buffer_finish_at_exit }
      }.each do |name, call|
        it "does not keep #{name} from trying at once" do
          device = device_holding_off(sync: sync, buffer_flush_at_exit: true)
          device.failure = nil
          call.call(device)

          expect(device.lines).to eq(['held'])
        ensure
          LogStashLogger::Buffer::AT_EXIT_REGISTRY.delete(device) if device
        end
      end

      it 'does not keep the background thread from trying' do
        # This clock moves only on a failure, so the hold-off never ends by itself
        allow(Process).to receive(:clock_gettime) { @clock_offset }
        device = new_device(sync: sync, buffer_max_interval: 0.05)
        device.failure = slow_failure
        request(device, 'held')
        device.failure = nil
        wait_until { device.lines.any? }

        expect(device.lines).to eq(['held'])
      end

      describe 'that return at once' do
        it 'lose and delay nothing after one dropped connection' do
          device = new_device(sync: sync)
          failures = 1
          device.failure = -> { fast_failure.call if (failures -= 1) >= 0 }
          records = Array.new(120) { |i| "r#{i}" }
          records.each { |record| request(device, record) }

          expect(device.lines).to eq(records)
        end

        it 'lose and delay nothing after a quick restart' do
          device = new_device(sync: sync)
          records = Array.new(120) { |i| "r#{i}" }
          records.first(10).each { |record| request(device, record) }
          device.failure = fast_failure
          records[10, 30].each { |record| request(device, record) }
          device.failure = nil
          records.last(80).each { |record| request(device, record) }

          expect(device.lines).to eq(records)
        end

        it 'lose and delay nothing when a real collector was down' do
          server = TCPServer.new('127.0.0.1', 0)
          port = server.addr[1]
          server.close
          device = LogStashLogger::Device.new(
            type: :tcp, host: '127.0.0.1', port: port, sync: sync, buffer_max_interval: 3600,
            buffer_flush_at_exit: false, error_logger: ::Logger.new(IO::NULL)
          )
          records = Array.new(120) { |i| "r#{i}\n" }
          records.first(30).each { |record| request(device, record) }
          server = TCPServer.new('127.0.0.1', port)
          received = Thread.new { server.accept.each_line.to_a }
          records.last(90).each { |record| request(device, record) }
          device.close(flush: false) # so only the requests can have sent them

          expect(received.join(5)&.value).to eq(records)
        ensure
          received&.kill
          server&.close
        end

        it 'end a hold-off, because the collector answers again' do
          device = device_holding_off(sync: sync)
          device.failure = fast_failure
          device.flush(force: true)
          device.failure = nil
          request(device, 'next')

          expect(device.lines).to eq(%w[held next])
        end
      end
    end
  end
end
