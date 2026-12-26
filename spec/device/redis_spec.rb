require 'logstash-logger'
require 'redis'

describe LogStashLogger::Device::Redis do
  include_context 'device'

  let(:redis) { double("Redis") }

  before(:each) do
    allow(Redis).to receive(:new) { redis }
    allow(redis).to receive(:connect)
  end

  it "writes to a Redis list" do
    expect(redis).to receive(:rpush)
    redis_device.write "foo"
  end

  it "defaults the Redis list to 'logstash'" do
    expect(redis_device.list).to eq('logstash')
  end

  describe "initializer" do
    let(:redis_options) { { host: HOST, port: 6379 } }
    subject { LogStashLogger::Device::Redis.new(redis_options).connect }

    context "path is not blank" do
      before do
        redis_options[:path] = "/0"
      end

      it "sets the db" do
        expect(Redis).to receive(:new).with(hash_including(db: 0))
        subject
      end

    end

    context "path is blank" do
      before do
        redis_options[:path] = ""
      end

      it "does not set the db" do
        expect(Redis).to receive(:new).with(hash_excluding(:db))
        subject
      end
    end

  end

  # Runs the client's own argument check, which needs no server. Client
  # versions 5 and later raise on a keyword they don't know.
  describe "options passed to the client" do
    let(:logger) { Logger.new(File::NULL) }

    before { allow(Redis).to receive(:new).and_call_original }

    def connect(opts)
      LogStashLogger::Device.new({ type: :redis }.merge(opts)).connect
    end

    {
      sync: true,
      error_logger: Logger.new(File::NULL),
      buffer_max_items: 10,
      buffer_max_interval: 1,
      buffer_logger: Logger.new(File::NULL),
      drop_messages_on_flush_error: true,
      drop_messages_on_full_buffer: false,
      buffer_flush_at_exit: false,
      max_record_bytes: 1000,
      list: 'logs',
      formatter: :json,
      customize_event: ->(event) { event },
      logger_class: Logger
    }.each do |option, value|
      it "does not include #{option}" do
        connect(host: HOST, option => value)
        expect(Redis).to have_received(:new).with({ host: HOST })
      end
    end

    it "does not include buffer options from a URI" do
      connect(uri: "redis://localhost:6379/2?buffer_max_items=10&buffer_max_interval=1")
      expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, db: 2 })
    end

    %i[multi_delegator balancer].each do |type|
      it "does not include top-level options of a #{type}" do
        device = LogStashLogger::Device.new(
          type: type, error_logger: logger, buffer_max_items: 10, outputs: [{ type: :redis, host: HOST }]
        )
        device.devices.first.connect
        expect(Redis).to have_received(:new).with({ host: HOST })
      end
    end

    it "does not include top-level options of a multi_logger" do
      multi_logger = LogStashLogger.new(
        type: :multi_logger, error_logger: logger, buffer_max_items: 10, outputs: [{ type: :redis, host: HOST }]
      )
      multi_logger.loggers.first.device.connect
      expect(Redis).to have_received(:new).with({ host: HOST })
    end

    it "still applies the options to the device" do
      device = LogStashLogger::Device.new(
        type: :redis, error_logger: logger, buffer_logger: logger, buffer_max_items: 10, buffer_max_interval: 1
      )
      expect(device.error_logger).to be(logger)
      expect(device.buffer_logger).to be(logger)
      expect(device.instance_variable_get(:@buffer_config)).to include(max_items: 10, max_interval: 1)
    end

    it "includes the client's own options" do
      client_options = {
        url: 'redis://localhost:6379', db: 3, username: 'user', password: 'secret', timeout: 2,
        connect_timeout: 1, ssl: true, ssl_params: { verify_mode: 0 }, reconnect_attempts: 2, id: 'app'
      }
      connect(client_options.merge(buffer_max_items: 10))
      expect(Redis).to have_received(:new).with(client_options)
    end

    it "leaves an option it does not know for the client to check" do
      allow(Redis).to receive(:new).and_return(redis)
      connect(some_future_option: 1)
      expect(Redis).to have_received(:new).with({ some_future_option: 1 })
    end
  end

end
