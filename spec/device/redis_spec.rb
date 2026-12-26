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

    context "with ssl_enable" do
      before { stub_const('JOpenSSL::VERSION', '0.19.0') }

      it "translates true to the client's ssl option" do
        connect(host: HOST, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: true, driver: :ruby })
      end

      it "enables TLS for a redis:// url" do
        device = LogStashLogger::Device.new(type: :redis, url: 'redis://localhost:6379', ssl_enable: true)
        expect(device.connect.connection[:id]).to start_with('rediss://')
      end

      it "translates it in a URI" do
        connect(uri: "redis://localhost:6379?ssl_enable=true")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, ssl: true, driver: :ruby })
      end

      it "treats a URI value other than false as true" do
        connect(uri: "redis://localhost:6379?ssl_enable")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, ssl: true, driver: :ruby })
      end

      %w[false FALSE].each do |value|
        it "treats #{value} in a URI as false" do
          connect(uri: "redis://localhost:6379?ssl_enable=#{value}")
          expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379 })
        end
      end

      [false, nil, 'false'].each do |value|
        it "keeps TLS on for a rediss:// url when it is #{value.inspect}" do
          device = LogStashLogger::Device.new(type: :redis, url: 'rediss://localhost:6379', ssl_enable: value)
          expect(device.connect.connection[:id]).to start_with('rediss://')
          expect(Redis).to have_received(:new).with({ url: 'rediss://localhost:6379' })
        end

        it "keeps ssl: true when it is #{value.inspect}" do
          connect(host: HOST, ssl: true, ssl_enable: value)
          expect(Redis).to have_received(:new).with({ host: HOST, ssl: true })
        end
      end

      it "lets an explicit ssl option win" do
        connect(host: HOST, ssl: false, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: false })
      end

      it "treats ssl: nil as not set" do
        connect(host: HOST, ssl: nil, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: true, driver: :ruby })
      end

      %i[multi_delegator balancer].each do |type|
        it "translates it at the top level of a #{type}" do
          device = LogStashLogger::Device.new(type: type, ssl_enable: true, outputs: [{ type: :redis, host: HOST }])
          device.devices.first.connect
          expect(Redis).to have_received(:new).with({ host: HOST, ssl: true, driver: :ruby })
        end
      end

      it "translates it at the top level of a multi_logger" do
        multi_logger = LogStashLogger.new(
          type: :multi_logger, ssl_enable: true, outputs: [{ type: :redis, host: HOST }]
        )
        multi_logger.loggers.first.device.connect
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: true, driver: :ruby })
      end
    end

    context "with ssl_enable and a driver" do
      before { stub_const('JOpenSSL::VERSION', '0.19.0') }

      it "accepts the ruby driver" do
        connect(host: HOST, ssl_enable: true, driver: 'ruby')
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: true, driver: 'ruby' })
      end

      it "raises for another driver" do
        expect { connect(host: HOST, ssl_enable: true, driver: :other) }
          .to raise_error(ArgumentError, "ssl_enable supports only the ruby driver of the Redis client, not other")
      end

      it "does not choose a driver when ssl is set" do
        connect(host: HOST, ssl: true, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: true })
      end
    end

    context "with ssl_enable on JRuby" do
      before { stub_const('RUBY_ENGINE', 'jruby') }

      it "accepts jruby-openssl 0.19.0" do
        stub_const('JOpenSSL::VERSION', '0.19.0')
        connect(host: HOST, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: true, driver: :ruby })
      end

      it "raises for an older jruby-openssl" do
        stub_const('JOpenSSL::VERSION', '0.18.0')
        expect { connect(host: HOST, ssl_enable: true) }
          .to raise_error(ArgumentError, /requires jruby-openssl 0\.19\.0 or later, not 0\.18\.0/)
      end
    end

    # Options of the TCP output, which the client does not know
    { ssl_certificate: '/path/to/ca.crt', ssl_context: Object.new, verify_hostname: false }.each do |option, value|
      it "still raises for #{option}" do
        stub_const('JOpenSSL::VERSION', '0.19.0')
        expect { connect(host: HOST, ssl_enable: true, option => value) }.to raise_error(ArgumentError, /:#{option}/)
      end
    end

    it "leaves an option it does not know for the client to check" do
      allow(Redis).to receive(:new).and_return(redis)
      connect(some_future_option: 1)
      expect(Redis).to have_received(:new).with({ some_future_option: 1 })
    end
  end

end
