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

    context "with credentials in a URI" do
      def client_options(uri, opts = {})
        options = nil
        allow(Redis).to receive(:new).and_wrap_original do |new_client, given|
          options = given
          new_client.call(given)
        end
        connect(opts.merge(uri: uri))
        options
      end

      it "includes the user and password" do
        expect(client_options("redis://user:made-up@localhost:6379/2"))
          .to eq(host: 'localhost', port: 6379, db: 2, username: 'user', password: 'made-up')
      end

      it "decodes percent-encoded characters and keeps a plus sign" do
        expect(client_options("redis://us%40er:a%40b%2Fc%25d%3Ae+f%2B@localhost"))
          .to include(username: 'us@er', password: 'a@b/c%d:e+f+')
      end

      it "includes no username when the user is empty" do
        expect(client_options("redis://:made-up@localhost:6379"))
          .to eq(host: 'localhost', port: 6379, password: 'made-up')
      end

      it "includes no password when it is empty or missing" do
        expect(client_options("redis://user:@localhost:6379")).to eq(host: 'localhost', port: 6379, username: 'user')
        expect(client_options("redis://user@localhost:6379")).to eq(host: 'localhost', port: 6379, username: 'user')
      end

      it "wins over the username and password options, like the rest of the URI" do
        expect(client_options("redis://user:made-up@localhost", username: 'other', password: 'other'))
          .to include(username: 'user', password: 'made-up')
      end

      it "keeps the username and password options that the URI does not set" do
        expect(client_options("redis://localhost", username: 'other', password: 'other'))
          .to include(username: 'other', password: 'other')
        expect(client_options("redis://:made-up@localhost", username: 'other', password: 'other'))
          .to include(username: 'other', password: 'made-up')
      end

      it "lets the query win, as it does for the rest of the URI" do
        expect(client_options("redis://user:made-up@localhost?username=other&password=an%40other"))
          .to include(username: 'other', password: 'an@other')
      end

      %i[multi_delegator balancer].each do |type|
        it "includes them for an output of a #{type}" do
          device = LogStashLogger::Device.new(type: type, outputs: [{ uri: "redis://user:made-up@localhost:6379" }])
          device.devices.first.connect
          expect(Redis).to have_received(:new)
            .with({ host: 'localhost', port: 6379, username: 'user', password: 'made-up' })
        end
      end

      it "does not show the password when the device is inspected" do
        device = LogStashLogger::Device.new(uri: "redis://user:made-up@localhost")
        expect(device.inspect).to eq('#<LogStashLogger::Device::Redis list="logstash">')
      end

      it "does not show the password for an invalid option" do
        expect { connect(uri: "redis://user:made-up@localhost?bogus=1", error_logger: logger) }
          .to raise_error(ArgumentError) { |e| expect(e.full_message).not_to include('made-up') }
      end
    end

    context "with a url the client rejects" do
      ["redis://user:made up@localhost", "redis://user:made-up@localhost:port"].each do |url|
        it "does not repeat #{url.inspect} in the error" do
          expect { connect(url: url, error_logger: logger) }.to raise_error(URI::InvalidURIError) { |e|
            expect(e.message).to start_with("url is not a valid URL")
            expect(e.cause).to be_nil
          }
        end
      end

      ["http://user:made-up@localhost", "redis://localhost/made-up"].each do |url|
        it "does not repeat #{url.inspect} in the error" do
          expect { connect(url: url, error_logger: logger) }.to raise_error(ArgumentError) { |e|
            expect(e.message).to include("url").or include("uri scheme")
            expect(e.full_message).not_to include("made-up")
          }
        end
      end

      it "still names an option the client does not know" do
        expect { connect(url: "redis://localhost", bogus: 1, error_logger: logger) }.to raise_error(ArgumentError, /bogus/)
      end
    end

    context "with numeric options given as Strings" do
      # A stub, because not every client version knows every option
      before { allow(Redis).to receive(:new).and_return(redis) }

      { timeout: 5.0, connect_timeout: 5.0, read_timeout: 5.0, write_timeout: 5.0, idle_timeout: 5.0,
        reconnect_delay: 5.0, reconnect_delay_max: 5.0,
        reconnect_attempts: 5, db: 5, protocol: 5, tcp_keepalive: 5 }.each do |option, number|
        it "converts #{option}" do
          connect(uri: "redis://localhost?#{option}=5")
          expect(Redis).to have_received(:new).with({ host: 'localhost', port: nil, option => eql(number) })
        end

        it "leaves a number in #{option} as it is" do
          connect(host: HOST, option => 7)
          expect(Redis).to have_received(:new).with({ host: HOST, option => eql(7) })
        end

        ['many', '', '5s'].each do |value|
          it "rejects #{value.inspect} for #{option}" do
            expect { LogStashLogger::Device.new(uri: "redis://localhost?#{option}=#{value}") }
              .to raise_error(ArgumentError, /\A#{option} must be a .*number.*: #{value.inspect}\z/)
          end
        end
      end

      it "accepts fractions of a second" do
        connect(uri: "redis://localhost?timeout=0.5")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: nil, timeout: 0.5 })
      end

      it "rejects a fraction for a whole number" do
        expect { connect(uri: "redis://localhost?reconnect_attempts=1.5") }
          .to raise_error(ArgumentError, 'reconnect_attempts must be a whole number: "1.5"')
      end

      it "reads whole numbers as decimal" do
        connect(uri: "redis://localhost?db=010")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: nil, db: 10 })
      end

      ["redis://localhost/2?db=many", "redis://localhost/2?db=", "redis://localhost/2?db=5"].each do |uri|
        it "uses the database in the path of #{uri}" do
          connect(uri: uri)
          expect(Redis).to have_received(:new).with({ host: 'localhost', port: nil, db: 2 })
        end
      end

      ["", "/", "//", "/abc"].each do |path|
        it "uses the other db if the path is #{path.inspect}" do
          expected = { host: 'localhost', port: nil, db: 5 }
          connect(uri: "redis://localhost#{path}?db=5")
          connect(uri: "redis://localhost#{path}", db: 5)
          expect(Redis).to have_received(:new).with(expected).twice

          stub_const('JOpenSSL::VERSION', '0.19.0')
          connect(uri: "rediss://localhost#{path}?db=5")
          expect(Redis).to have_received(:new).with(hash_including(expected.merge(ssl: true)))
        end

        it "rejects an invalid db if the path is #{path.inspect}" do
          expect { connect(uri: "redis://localhost#{path}?db=many") }
            .to raise_error(ArgumentError, 'db must be a whole number: "many"')
        end
      end

      ["/", "//", "/abc"].each do |path|
        it "uses database 0 if the path is #{path.inspect} and there is no other db" do
          connect(uri: "redis://localhost#{path}")
          connect(uri: "redis://localhost#{path}", db: nil)
          expect(Redis).to have_received(:new).with({ host: 'localhost', port: nil, db: 0 }).twice
        end
      end

      it "uses the number that the path starts with" do
        connect(uri: "redis://localhost/2abc?db=5")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: nil, db: 2 })
      end

      it "leaves nil and a list of delays as they are" do
        connect(host: HOST, timeout: nil, reconnect_attempts: [0, 0.5])
        expect(Redis).to have_received(:new).with({ host: HOST, timeout: nil, reconnect_attempts: [0, 0.5] })
      end
    end

    # What ssl_enable adds to the options of client 5 or later
    let(:tls_params) do
      { ssl: true, ssl_params: { verify_mode: OpenSSL::SSL::VERIFY_PEER }, driver: :ruby }
    end

    context "with ssl_enable" do
      before { stub_const('JOpenSSL::VERSION', '0.19.0') }

      it "translates true to the client's ssl option" do
        connect(host: HOST, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params })
      end

      it "enables TLS for a redis:// url" do
        device = LogStashLogger::Device.new(type: :redis, url: 'redis://localhost:6379', ssl_enable: true)
        expect(device.connect.connection[:id]).to start_with('rediss://')
      end

      it "adds to ssl_params without changing the Hash it was given" do
        ssl_params = { ca_file: '/path/to/ca.pem' }.freeze
        connect(host: HOST, ssl_enable: true, ssl_params: ssl_params)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params, ssl_params: tls_params[:ssl_params].merge(ssl_params) })
      end

      it "keeps a verify_mode set by the user" do
        ssl_params = { verify_mode: OpenSSL::SSL::VERIFY_NONE }
        connect(host: HOST, ssl_enable: true, ssl_params: ssl_params)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params, ssl_params: ssl_params })
      end

      it "translates it in a URI" do
        connect(uri: "redis://localhost:6379?ssl_enable=true")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, **tls_params })
      end

      it "treats a URI value other than false as true" do
        connect(uri: "redis://localhost:6379?ssl_enable")
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, **tls_params })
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

      it "lets ssl: false win" do
        connect(host: HOST, ssl: false, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, ssl: false })
      end

      it "treats ssl: nil as not set" do
        connect(host: HOST, ssl: nil, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params })
      end

      %i[multi_delegator balancer].each do |type|
        it "translates it at the top level of a #{type}" do
          device = LogStashLogger::Device.new(type: type, ssl_enable: true, outputs: [{ type: :redis, host: HOST }])
          device.devices.first.connect
          expect(Redis).to have_received(:new).with({ host: HOST, **tls_params })
        end
      end

      it "translates it at the top level of a multi_logger" do
        multi_logger = LogStashLogger.new(
          type: :multi_logger, ssl_enable: true, outputs: [{ type: :redis, host: HOST }]
        )
        multi_logger.loggers.first.device.connect
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params })
      end
    end

    context "with a rediss:// URI" do
      before { stub_const('JOpenSSL::VERSION', '0.19.0') }

      let(:tls_options) { { host: 'localhost', port: 6380, url: nil, **tls_params } }

      it "enables TLS the way ssl_enable does" do
        connect(uri: "rediss://user:made-up@localhost:6380/2?timeout=5")
        expect(Redis).to have_received(:new)
          .with(tls_options.merge(username: 'user', password: 'made-up', db: 2, timeout: 5.0))
      end

      %w[
        ssl_enable=false ssl_enable=FALSE ssl_enable= ssl=false ssl= ssl=false&ssl_enable=false %20ssl%20=false
        type=redis type=tcp url=redis://localhost:6379 url=unix:///tmp/redis.sock
      ].each do |query|
        it "keeps TLS on with #{query} in the query" do
          connect(uri: "rediss://localhost:6380?#{query}")
          expect(Redis).to have_received(:new).with(tls_options)
        end
      end

      it "wins over the ssl, ssl_enable and url options, like the rest of the URI" do
        connect(uri: "rediss://localhost:6380", ssl: false, ssl_enable: false, url: 'redis://localhost:6379')
        expect(Redis).to have_received(:new).with(tls_options)
      end

      it "raises for a driver that ssl_enable does not support" do
        expect { connect(uri: "rediss://localhost:6380?driver=other", error_logger: logger) }
          .to raise_error(ArgumentError, "ssl_enable supports only the ruby driver of the Redis client, not other")
      end

      it "requires the same jruby-openssl version as ssl_enable" do
        stub_const('RUBY_ENGINE', 'jruby')
        stub_const('JOpenSSL::VERSION', '0.18.0')
        expect { connect(uri: "rediss://localhost:6380") }.to raise_error(ArgumentError, /requires jruby-openssl/)
      end
    end

    context "with ssl given as a String" do
      before { stub_const('JOpenSSL::VERSION', '0.19.0') }

      %w[false FALSE].each do |value|
        it "treats #{value.inspect} as false" do
          connect(uri: "redis://localhost:6379?ssl=#{value}&ssl_enable=true")
          expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, ssl: false })
        end
      end

      ['true', ''].each do |value|
        it "treats #{value.inspect} like ssl_enable" do
          connect(uri: "redis://localhost:6379?ssl=#{value}&ssl_enable=false")
          expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, **tls_params })
        end
      end

      it "uses the URI's value and not a default of the options Hash" do
        opts = Hash.new { |_, key| false if key == :ssl }
        LogStashLogger::Device.new(opts.merge!(uri: "redis://localhost:6379?ssl=true")).connect
        expect(Redis).to have_received(:new).with({ host: 'localhost', port: 6379, **tls_params })
      end
    end

    context "with ssl_enable and a driver" do
      before { stub_const('JOpenSSL::VERSION', '0.19.0') }

      it "accepts the ruby driver" do
        connect(host: HOST, ssl_enable: true, driver: 'ruby')
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params, driver: 'ruby' })
      end

      it "raises for another driver" do
        expect { connect(host: HOST, ssl_enable: true, driver: :other) }
          .to raise_error(ArgumentError, "ssl_enable supports only the ruby driver of the Redis client, not other")
      end

      it "does not choose a driver with a client before 5" do
        stub_const('Redis::VERSION', '4.8.1')
        connect(host: HOST, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params.except(:driver) })
      end

      it "gives the same options when ssl is true as well" do
        connect(host: HOST, ssl: true, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params })
      end

      it "raises for the hiredis driver when ssl is true as well" do
        expect { connect(host: HOST, ssl: true, ssl_enable: true, driver: :hiredis) }
          .to raise_error(ArgumentError, "ssl_enable supports only the ruby driver of the Redis client, not hiredis")
      end
    end

    context "with ssl_enable on JRuby" do
      before { stub_const('RUBY_ENGINE', 'jruby') }

      it "accepts jruby-openssl 0.19.0" do
        stub_const('JOpenSSL::VERSION', '0.19.0')
        connect(host: HOST, ssl_enable: true)
        expect(Redis).to have_received(:new).with({ host: HOST, **tls_params })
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
