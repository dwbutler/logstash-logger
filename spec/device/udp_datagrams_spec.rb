require 'logstash-logger'
require 'io/wait'
require 'json'
require 'rails'
require 'logstash-logger/railtie'
require 'rbconfig'
require 'socket'

# A collector reads one record per datagram, so these count real datagrams.
describe LogStashLogger::Device::UDP, 'datagrams' do
  let(:error_log) { StringIO.new }
  let(:collector) { UDPSocket.new.tap { |socket| socket.bind('127.0.0.1', 0) } }
  let(:port) { collector.addr[1] }
  let(:options) do
    { type: :udp, host: '127.0.0.1', port: port, buffer_max_interval: 3600, error_logger: ::Logger.new(error_log) }
  end

  after { collector.close }

  # The datagrams that arrive until there are count records, or none come for
  # a while. Then waits a moment for datagrams that should not be there.
  def datagrams(count)
    received = []
    while collector.wait_readable(received.sum { |datagram| datagram.count("\n") } < count ? 2 : 0.1)
      received << collector.recvfrom(70_000).first
    end
    received
  end

  # Fails to parse if a datagram holds more or less than one record
  def messages(datagrams)
    datagrams.map { |datagram| JSON.parse(datagram)['message'] }
  end

  def expect_one_datagram_each(expected)
    received = datagrams(expected.size)
    expect(received.map { |datagram| datagram.count("\n") }).to eq([1] * expected.size)
    expect(messages(received)).to eq(expected)
  end

  { 'false' => { sync: false }, 'true' => { sync: true }, 'unset' => {} }.each do |name, sync|
    context "with sync #{name}" do
      { 'buffered' => 10, 'not buffered' => 1 }.each do |buffering, max_items|
        it "sends one record per datagram, #{buffering}" do
          logger = LogStashLogger.new(**options, **sync, buffer_max_items: max_items)
          expected = Array.new(30) { |i| "record #{i}" }
          expected.each { |message| logger.info(message) }
          expect_one_datagram_each(expected)
        end
      end

      it "sends one record per datagram when writing to the connection directly" do
        device = LogStashLogger::Device.new(**options, **sync)
        3.times { |i| device.write_one(%Q({"message":"direct #{i}"}\n)) }
        expect_one_datagram_each(['direct 0', 'direct 1', 'direct 2'])
      end

      it "sends one record per datagram after a reconnect" do
        logger = LogStashLogger.new(**options, **sync, buffer_max_items: 3)
        logger.device.reconnect
        3.times { |i| logger.info("record #{i}") }
        expect_one_datagram_each(['record 0', 'record 1', 'record 2'])
      end

      it "sends what the buffer holds on a forced flush and on close" do
        logger = LogStashLogger.new(**options, **sync)
        2.times { |i| logger.info("flushed #{i}") }
        logger.flush(force: true)
        expect_one_datagram_each(['flushed 0', 'flushed 1'])
        2.times { |i| logger.info("closed #{i}") }
        logger.close
        expect_one_datagram_each(['closed 0', 'closed 1'])
      end

      it "reports a record that cannot be sent, keeps it and sends it later" do
        logger = LogStashLogger.new(**options, **sync, buffer_max_items: 1)
        # Makes the system refuse the next send on this connection
        logger.device.to_io.shutdown(::Socket::SHUT_WR)
        expect { logger.info('kept') }.not_to raise_error
        expect(error_log.string).to match(/EPIPE|IOError/)
        expect(collector.wait_readable(0.1)).to be_nil

        logger.flush(force: true)
        expect_one_datagram_each(['kept'])
      end
    end
  end

  it "keeps records in the gem's buffer until a batch is due" do
    logger = LogStashLogger.new(**options, sync: false, buffer_max_items: 3)
    2.times { |i| logger.info("record #{i}") }
    logger.flush
    expect(collector.wait_readable(0.2)).to be_nil
    logger.info('record 2')
    expect_one_datagram_each(['record 0', 'record 1', 'record 2'])
  end

  it "still sends one record per datagram after sync is set on the device" do
    logger = LogStashLogger.new(**options, sync: true)
    logger.info('before')
    logger.device.sync = false
    expect(logger.device.sync).to be(false)
    logger.device.reconnect
    2.times { |i| logger.info("after #{i}") }
    expect_one_datagram_each(['before', 'after 0', 'after 1'])
  end

  it "sends one record per datagram in Rails with autoflush_log off" do
    config = ActiveSupport::OrderedOptions.new.merge(autoflush_log: false)
    app = Struct.new(:config).new(config)
    logger_options = LogStashLogger.sanitize_logger_options(app, options.merge(buffer_max_items: 3))
    expect(logger_options.sync).to be(false)
    logger = LogStashLogger.new(**logger_options)
    3.times { |i| logger.info("record #{i}") }
    expect_one_datagram_each(['record 0', 'record 1', 'record 2'])
  end

  it "sends one truncated record per datagram with max_message_size" do
    LogStashLogger.configure { |config| config.max_message_size = 10 }
    logger = LogStashLogger.new(**options, sync: false, buffer_max_items: 3)
    3.times { |i| logger.info("#{i}#{'x' * 100}") }
    received = messages(datagrams(3))
    expect(received.map { |message| message[0] }).to eq(%w[0 1 2])
    expect(received.map(&:bytesize)).to all(be <= 10)
  end

  it "sends the records logged just before the process exits" do
    script = <<~'RUBY'
      require 'logstash-logger'
      logger = LogStashLogger.new(type: :udp, host: '127.0.0.1', port: Integer(ARGV[0]), sync: false,
                                  buffer_max_interval: 3600)
      3.times { |i| logger.info("record #{i}") }
    RUBY
    lib = File.expand_path('../../lib', __dir__)
    expect(system(RbConfig.ruby, '-I', lib, '-e', script, port.to_s)).to be(true)
    expect_one_datagram_each(['record 0', 'record 1', 'record 2'])
  end
end
