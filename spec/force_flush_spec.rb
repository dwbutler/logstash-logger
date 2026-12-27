require 'logstash-logger'
require 'active_support'
require 'active_support/tagged_logging'
require 'io/wait'
require 'socket'
require 'stringio'
require 'tempfile'
require_relative 'support/recording_device'
require_relative 'support/tls_helper'

describe 'flush(force: true)' do
  def logger_for(device)
    ::Logger.new(device, formatter: ->(_severity, _time, _progname, message) { message }).tap do |logger|
      logger.instance_variable_set(:@device, device)
      LogStashLogger.extend_logger(logger)
    end
  end

  let(:device) { RecordingDevice.new(buffer_max_interval: 3600) }
  let(:logger) { logger_for(device) }

  describe 'on a buffered output' do
    it 'sends a batch that is not due, and keeps the timer and the connection' do
      logger.info('first')
      timer = device.timer

      expect(logger.flush(force: true)).to be(true)
      expect(device.lines).to eq(['first'])

      logger.info('second')
      logger.flush(force: true)
      expect(device.lines).to eq(%w[first second])
      expect(device.connects).to eq(1)
      expect(device.timer).to equal(timer).and be_alive
    end

    it 'does the same on the device, and never sends the option as a record' do
      device.write('record')
      device.flush(force: true)

      expect(device.lines).to eq(['record'])
    end

    it 'leaves a batch that is not due in the buffer without force' do
      logger.info('record')

      expect(logger.flush).to be(true)
      expect(logger.flush(force: false)).to be(true)
      device.flush(force: false)
      expect(device.lines).to be_empty
      expect(device.state[:pending_count]).to eq(1)
    end

    it 'rejects an unknown option instead of sending it' do
      expect { device.flush(forced: true) }.to raise_error(ArgumentError)
      expect(device.lines).to be_empty
    end

    it 'keeps the records and reports the error when sending fails' do
      device.fail_connect = true
      logger.info('record')

      expect(logger.flush(force: true)).to be(true)
      expect(device.error_log.string).to include('Errno::ECONNREFUSED')
      expect(device.state[:pending_count]).to eq(1)

      device.fail_connect = false
      logger.flush(force: true)
      expect(device.lines).to eq(['record'])
    end

    it 'still accepts batches from the buffer, with Hashes as records and as group' do
      batches = []
      allow(device).to receive(:write_batch) { |messages, group| batches << [messages, group] }
      group = { force: true }
      device.buffer_receive({ force: true }, group)
      device.buffer_flush(force: true)
      device.buffer_receive({ force: true })
      device.flush(force: true)

      expect(batches.map(&:first)).to eq([[{ force: true }], [{ force: true }]])
      expect(batches.first.last).to eq(group)
    end
  end

  describe 'while another flush is running' do
    let(:release) { Queue.new }

    def start_stuck_flush(device)
      blocked = Queue.new
      device.gate = -> { blocked << true; release.pop }
      device.write('running')
      @flusher = Thread.new { device.buffer_flush(force: true) }
      blocked.pop
      device.write('waiting')
    end

    after do
      release << true
      @flusher.join(5)
    end

    it 'waits for it, then sends what is left' do
      start_stuck_flush(device)
      forced = Thread.new { logger.flush(force: true) }
      expect(forced.join(0.2)).to be_nil

      device.gate = nil
      release << true
      expect(forced.join(5)).to be_truthy
      expect(device.lines).to eq(%w[running waiting])
    end

    it 'gives up after final_flush_timeout' do
      device = RecordingDevice.new(buffer_max_interval: 3600, final_flush_timeout: 0.2)
      start_stuck_flush(device)
      forced = Thread.new { logger_for(device).flush(force: true) }

      expect(forced.join(3)).to be_truthy
      expect(forced.value).to be(true)
      expect(device.error_log.string).to include('gave up after 0.2 seconds', '2 records were not sent')
    end

    it 'does not wait without force' do
      start_stuck_flush(device)
      plain = Thread.new { logger.flush }

      expect(plain.join(1)).to be_truthy
    end
  end

  describe 'on a socket that holds written records in Ruby (sync: false)' do
    def options(type, port)
      { type: type, host: '127.0.0.1', port: port, sync: false, buffer_max_interval: 3600,
        buffer_flush_at_exit: false, error_logger: ::Logger.new(IO::NULL) }
    end

    it 'sends them over UDP, also when an earlier flush wrote them' do
      server = UDPSocket.new
      server.bind('127.0.0.1', 0)
      logger = LogStashLogger.new(**options(:udp, server.addr[1]))
      logger.info('record')
      logger.device.buffer_flush(force: true)
      logger.flush(force: true)

      expect(server.wait_readable(5)).to be_truthy
      expect(server.recvfrom(65_535).first).to include('"message":"record"')
    ensure
      logger&.close
      server&.close
    end

    it 'sends them over TLS without a write_timeout' do
      cert, key = TLSHelper.self_signed
      cert_file = TLSHelper.cert_file(cert)
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      server = OpenSSL::SSL::SSLServer.new(TCPServer.new('127.0.0.1', 0), context)
      received = Queue.new
      reader = Thread.new { received << server.accept.gets }
      logger = LogStashLogger.new(
        **options(:tcp, server.to_io.addr[1]), ssl_certificate: cert_file.path, write_timeout: nil
      )
      logger.info('record')
      logger.flush(force: true)

      expect(received.pop(timeout: 5)).to include('"message":"record"')
    ensure
      reader&.kill
      logger&.close
      server&.close
      cert_file&.close!
    end

    it 'reports a connection that fails meanwhile' do
      device.write('record')
      device.flush(force: true)
      allow(device.io).to receive(:flush).and_raise(Errno::EPIPE)

      expect { device.flush(force: true) }.not_to raise_error
      expect(device.error_log.string).to include('Errno::EPIPE')
      expect(device).not_to be_connected
    end
  end

  describe 'on an output that is not buffered' do
    [{}, { shift_age: 'daily' }].each do |rotation|
      it "writes out a file with sync: false (#{rotation.empty? ? 'no rotation' : rotation})" do
        file = Tempfile.new('force_flush')
        logger = LogStashLogger.new(type: :file, path: file.path, sync: false, **rotation)
        logger.info('record')

        expect(logger.flush(force: true)).to be(true)
        expect(File.read(file.path)).to include('"message":"record"')
      ensure
        logger&.close
      end
    end

    it 'flushes stdout, stderr and io, and leaves them open' do
      io = StringIO.new
      { stdout: $stdout, stderr: $stderr, io: io }.each do |type, target|
        logger = LogStashLogger.new(type: type, **(type == :io ? { io: io } : {}))
        expect(target).to receive(:flush).and_call_original

        expect(logger.flush(force: true)).to be(true)
        expect(target).not_to be_closed
      end
    end
  end

  describe 'on several outputs' do
    let(:failing_io) { StringIO.new.tap { |io| allow(io).to receive(:flush).and_raise(Errno::ENOSPC) } }
    let(:error_io) { StringIO.new }
    let(:server) { TCPServer.new('127.0.0.1', 0) }

    after { server.close }

    %i[multi_delegator balancer multi_logger].each do |type|
      it "reaches every output of a #{type}, past one that fails" do
        logger = LogStashLogger.new(
          type: type, error_logger: ::Logger.new(error_io), buffer_max_interval: 3600,
          outputs: [
            { type: :io, io: failing_io },
            { type: :tcp, host: '127.0.0.1', port: server.addr[1] }
          ]
        )
        devices = type == :multi_logger ? logger.loggers.map(&:device) : logger.device.devices
        allow(devices).to receive(:sample) { devices.last }
        logger.info('record')

        expect(logger.flush(force: true)).to be_truthy
        expect(server.wait_readable(5)).to be_truthy
        expect(server.accept.gets).to include('"message":"record"')
        expect(error_io.string.scan('Errno::ENOSPC').size).to eq(1)
      ensure
        logger&.close
      end
    end

    it 'flushes a logger in a multi_logger that does not know the option' do
      other = Class.new(::Logger) { def flush; @flushed = true; end; attr_reader :flushed }.new(nil)
      logger.info('record')
      LogStashLogger::MultiLogger.new([other, logger]).flush(force: true)

      expect(other.flushed).to be(true)
      expect(device.lines).to eq(['record'])
    end

    it 'passes no option on from a multi_logger without force' do
      other = Class.new(::Logger) { def flush; raise IOError, 'plain'; end }.new(nil)
      multi = LogStashLogger::MultiLogger.new([logger, other])
      logger.info('record')

      expect { multi.flush }.to raise_error(IOError, 'plain')
      expect(device.lines).to be_empty
    end
  end

  describe 'through a wrapper' do
    it 'works in ActiveSupport::BroadcastLogger, for one logger and for several' do
      multi = LogStashLogger::MultiLogger.new([logger])
      other_device = RecordingDevice.new(buffer_max_interval: 3600)
      broadcast = ActiveSupport::BroadcastLogger.new(multi)
      broadcast.info('one')
      broadcast.flush(force: true)
      expect(device.lines).to eq(['one'])

      broadcast.broadcast_to(logger_for(other_device))
      broadcast.info('two')
      broadcast.flush(force: true)
      expect(device.lines).to eq(%w[one two])
      expect(other_device.lines).to eq(['two'])
    end

    it 'works in ActiveSupport::TaggedLogging' do
      tagged = ActiveSupport::TaggedLogging.new(LogStashLogger.new(type: :io, io: StringIO.new))
      expect(tagged.device).to receive(:flush).with(force: true).and_call_original

      expect(tagged.flush(force: true)).to be(true)
    end

    it "passes the option through LogStashLogger's own tagged logging" do
      parent = Class.new do
        attr_reader :options
        def formatter; @formatter ||= Object.new.extend(LogStashLogger::TaggedLogging::Formatter); end
        def flush(**options); @options = options; end
      end
      tagged = Class.new(parent) { include LogStashLogger::TaggedLogging }.new
      tagged.flush(force: true)
      expect(tagged.options).to eq(force: true)
      tagged.flush
      expect(tagged.options).to eq({})
    end
  end
end
