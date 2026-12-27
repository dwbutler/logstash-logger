require 'logstash-logger'
require 'io/wait'
require 'json'
require 'logger'
require 'rbconfig'
require 'socket'
require 'tempfile'
require 'timeout'
require_relative '../support/tls_helper'

# How the TCP output ends a connection: what was written must reach a collector
# that is behind, and one that never answers must not hold up the process.
describe LogStashLogger::Device::TCP, 'ending the connection' do
  before(:all) do
    @cert, @key = TLSHelper.self_signed
    @cert_file = TLSHelper.cert_file(@cert)
  end

  after(:all) { @cert_file.close! }

  # Small, so that most of the records are still with the sender when it ends
  let(:server) do
    TCPServer.new('127.0.0.1', 0).tap { |socket| socket.setsockopt(:SOCKET, :RCVBUF, 8192) }
  end
  let(:port) { server.addr[1] }

  after do
    server.close
    @connection&.close
  end

  def accept(kind)
    socket = server.accept
    @connection = kind == :tls ? tls_accept(socket) : socket
  end

  def tls_accept(socket)
    context = OpenSSL::SSL::SSLContext.new
    context.add_certificate(@cert, @key)
    context.min_version = :TLS1_3
    OpenSSL::SSL::SSLSocket.new(socket, context).tap do |ssl|
      ssl.sync_close = true
      ssl.accept
    end
  end

  # Runs the script in a new Ruby process, whose arguments are the port and the
  # options of the logger. The block talks to it. The limit is generous because
  # JRuby starts slowly.
  def run_ruby(script, kind, limit: 60, **options)
    options = { type: :tcp, host: '127.0.0.1', port: port, buffer_max_interval: 3600 }.merge(options)
    options[:ssl_certificate] = @cert_file.path if kind == :tls
    Tempfile.create('child-stderr') do |stderr|
      command = [RbConfig.ruby, '-I', File.expand_path('../../lib', __dir__), '-e', script, JSON.generate(options)]
      IO.popen(command, 'r+', err: stderr.path) do |child|
        Timeout.timeout(limit) { yield child }
      rescue StandardError
        Process.kill(:KILL, child.pid)
        raise
      end
      expect($?).to be_success, "child: #{$?.inspect}, stderr:\n#{File.read(stderr.path)}"
    end
  end

  # The numbers of the records, and how the connection ended
  def read_records(connection)
    numbers = []
    Timeout.timeout(10) do
      while (line = connection.gets)
        numbers << JSON.parse(line)['message'].to_i
      end
    end
    [numbers, :end_of_data]
  rescue SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
    [numbers, e.class]
  end

  describe 'to a collector that starts reading after the sender has gone' do
    sender = <<~'RUBY'
      require 'logstash-logger'
      require 'json'
      logger = LogStashLogger.new(**JSON.parse(ARGV[0], symbolize_names: true))
      logger.info('0')
      logger.device.buffer_flush(force: true)
      # What the collector sends has arrived, and nothing has read it
      IO.select([logger.device.io.to_io])
      ending = $stdin.gets.chomp
      (1...30).each { |i| logger.info("#{i} #{'x' * 2000}") }
      logger.close if ending == 'close'
    RUBY

    {
      'an exit' => ['exit', {}],
      'a close' => ['close', {}],
      'an exit in sync mode without the flush at exit' => ['exit', { sync: true, buffer_flush_at_exit: false }]
    }.each do |description, (ending, options)|
      it "loses nothing over TLS 1.3 on #{description}" do
        run_ruby(sender, :tls, **options) do |child|
          connection = accept(:tls) # which sends the session tickets
          child.puts ending
          child.read # until the process has ended
          expect(read_records(connection)).to eq([(0...30).to_a, :end_of_data])
        end
      end

      it "loses nothing over plain TCP on #{description}, when the collector has sent something" do
        run_ruby(sender, :tcp, **options) do |child|
          connection = accept(:tcp)
          connection.write("welcome\n")
          child.puts ending
          child.read
          expect(read_records(connection)).to eq([(0...30).to_a, :end_of_data])
        end
      end
    end
  end

  it 'leaves the TLS session of the parent alone when a forked process closes the logger or exits' do
    skip 'cannot fork' unless Process.respond_to?(:fork)
    script = <<~'RUBY'
      require 'logstash-logger'
      require 'json'
      logger = LogStashLogger.new(**JSON.parse(ARGV[0], symbolize_names: true), sync: true)
      logger.info('0')
      $stdin.gets
      Process.wait(fork { logger.close })
      Process.wait(fork { })
      logger.info('1')
    RUBY

    run_ruby(script, :tls) do |child|
      connection = accept(:tls)
      child.puts 'go'
      expect(read_records(connection)).to eq([[0, 1], :end_of_data])
      connection.close
      child.read
    end
    expect(server.accept_nonblock(exception: false)).to eq(:wait_readable) # no second connection
  end

  describe 'limits' do
    let(:errors) { StringIO.new }

    def device(kind, **opts)
      opts[:ssl_certificate] = @cert_file.path if kind == :tls
      LogStashLogger::Device.new({ type: :tcp, host: '127.0.0.1', port: port, buffer_max_interval: 3600,
        buffer_flush_at_exit: false, error_logger: ::Logger.new(errors) }.merge(opts))
    end

    # A device with a connection that the collector has accepted
    def connected_device(kind, **opts)
      device(kind, **opts).tap do |dev|
        acceptor = Thread.new { accept(kind) }
        dev.connect
        acceptor.join
      end
    end

    # A wait can end slightly early by this clock, so lower limits allow for 0.1
    def seconds
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    %i[tls tcp].each do |kind|
      it "waits FINISH_TIMEOUT for a #{kind} collector that never reads" do
        dev = connected_device(kind)
        dev.write("record\n")
        expect(seconds { dev.close }).to be_between(described_class::FINISH_TIMEOUT - 0.1, described_class::FINISH_TIMEOUT + 2)
        expect(dev).not_to be_connected
      end

      it "does not wait longer than a shorter write_timeout (#{kind})" do
        dev = connected_device(kind, write_timeout: 0.1)
        dev.write("record\n")
        expect(seconds { dev.close }).to be < described_class::FINISH_TIMEOUT
      end

      it "does not wait once the #{kind} collector has ended the connection too" do
        dev = connected_device(kind)
        dev.write("record\n")
        reader = Thread.new { @connection.read.tap { @connection.close } }
        expect(seconds { dev.close }).to be < described_class::FINISH_TIMEOUT
        expect(reader.value).to eq("record\n")
      end
    end

    # A device connected to a collector that has answered the handshake but not
    # finished it, so it has not sent its session tickets
    def half_connected_device(**opts)
      dev = device(:tls, **opts)
      connecting = Thread.new { dev.connect }
      context = OpenSSL::SSL::SSLContext.new
      context.add_certificate(@cert, @key)
      @connection = OpenSSL::SSL::SSLSocket.new(server.accept, context)
      @connection.sync_close = true
      @connection.to_io.wait_readable(5)
      @connection.accept_nonblock(exception: false)
      connecting.join
      dev
    end

    it 'waits longer than FINISH_TIMEOUT for session tickets that have not arrived' do
      stub_const("#{described_class}::FINISH_TIMEOUT", 0.1)
      dev = half_connected_device
      dev.write(%({"message":"0"}\n))
      closing = Thread.new { dev.close }
      expect(closing.join(0.5)).to be_nil
      @connection.accept
      expect(read_records(@connection)).to eq([[0], :end_of_data])
      @connection.close
      expect(closing.join(5)).to be(closing)
    end

    it 'does not wait longer than write_timeout for session tickets' do
      dev = half_connected_device(write_timeout: 1.5)
      dev.write("record\n")
      expect(seconds { dev.close }).to be_between(1.4, 3)
    end

    it 'stops waiting for a collector that never stops sending' do
      dev = connected_device(:tcp)
      sender = Thread.new do
        loop { @connection.write('x' * 1000) }
      rescue SystemCallError
        nil
      end
      expect(seconds { dev.close }).to be < described_class::FINISH_TIMEOUT + 2
      sender.join
    end

    it 'closes the connection at once when the final flush gave up on a stuck write' do
      dev = connected_device(:tls, write_timeout: 60, final_flush_timeout: 0.1)
      dev.write("#{'x' * (8 * 1024 * 1024)}\n")
      stuck = Thread.new { dev.buffer_flush(force: true) }
      Thread.pass until stuck.stop?
      expect(dev).not_to receive(:finish_connection)
      dev.close
      expect(errors.string).to include('final flush gave up')
      expect(dev).not_to be_connected
      stuck.kill.join
    end

    it 'drops the connection at once after an error' do
      dev = connected_device(:tls, write_timeout: 0.1)
      expect(dev).not_to receive(:finish_connection)
      expect { dev.write_one("#{'x' * (8 * 1024 * 1024)}\n") }.to raise_error(IO::TimeoutError)
      expect(dev).not_to be_connected
    end
  end
end
