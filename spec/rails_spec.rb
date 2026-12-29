require 'rails/all'
require 'logstash-logger'
require 'logstash-logger/railtie'
require 'rails/rack/silence_request'
require 'redis'
require_relative 'support/http_collector'

module Test
  class Application < ::Rails::Application
    config.eager_load = false

    config.logstash.port = PORT
    config.log_level = :info
  end
end

Test::Application.initialize!

describe LogStashLogger do
  include_context 'device'

  describe "Rails integration" do
    let(:app) { Rails.application }
    let(:config) { app.config }
    subject { app.config.logger }

    before(:each) do
      app.config.logstash = ActiveSupport::OrderedOptions.new
      app.config.logger = nil
    end

    describe '#setup' do
      context "when configured with a port" do
        before(:each) do
          app.config.logstash.port = PORT
          app.config.log_level = :info
          LogStashLogger.setup(app)
        end

        it { is_expected.to be_a LogStashLogger }

        it "defaults level to config.log_level" do
          expect(subject.level).to eq(::Logger::INFO)
        end
      end

      context "when configured with a file" do
        [true, false].each do |autoflush|
          it "sets sync to #{autoflush} when autoflush_log is #{autoflush}" do
            allow(app.config).to receive(:autoflush_log).and_return(autoflush)
            app.config.logstash.type = :file
            app.config.logstash.path = file.path
            LogStashLogger.setup(app)

            expect(subject.device.to_io.sync).to be(autoflush)
          end
        end
      end

      # A type read from the environment is a String
      context "when configured with a file and no path" do
        let(:log_file) { Tempfile.new('rails-log') }

        before { allow(app.config.paths["log"]).to receive(:first).and_return(log_file.path) }

        [:file, 'file'].each do |type|
          it "uses the Rails log path for the type #{type.inspect}" do
            app.config.logstash.type = type
            LogStashLogger.setup(app)
            subject.error("from rails")

            expect(JSON.parse(File.read(log_file.path))['message']).to eq("from rails")
          end

          it "uses the Rails log path for the type #{type.inspect} in an Array" do
            app.config.logstash = [{ type: type }]
            LogStashLogger.setup(app)
            subject.error("from rails")

            expect(JSON.parse(File.read(log_file.path))['message']).to eq("from rails")
          end
        end

        it "keeps a path that is set" do
          app.config.logstash.type = 'file'
          app.config.logstash.path = file.path
          LogStashLogger.setup(app)
          subject.error("from rails")

          expect(JSON.parse(File.read(file.path))['message']).to eq("from rails")
        end
      end

      context "when configured with a URI" do
        before(:each) do
          app.config.logstash.uri = tcp_uri
          LogStashLogger.setup(app)
        end

        it "configures the logger using the URI" do
          expect(subject.device).to be_a LogStashLogger::Device::TCP
        end
      end

      context "when the URI sets buffer options" do
        before(:each) do
          app.config.logstash.uri = "#{tcp_uri}?buffer_max_items=75&buffer_max_interval=0.5"
          LogStashLogger.setup(app)
        end

        it "gives the device numbers" do
          buffer_config = subject.device.instance_variable_get(:@buffer_config)
          expect(buffer_config).to include(max_items: 75, max_interval: 0.5)
        end
      end

      context "when configured with a Redis URI" do
        let(:redis_uri) { "redis://user:made%2Fup@localhost:6379/2?timeout=5" }
        let(:client_options) do
          { host: 'localhost', port: 6379, db: 2, username: 'user', password: 'made/up', timeout: 5.0 }
        end

        before(:each) do
          allow(::Redis).to receive(:new).and_call_original
          app.config.logstash.uri = redis_uri
        end

        def setup_and_connect
          LogStashLogger.setup(app)
          redis_devices(app.config.logger).each(&:connect)
        end

        def redis_devices(logger)
          return logger.loggers.flat_map { |child| redis_devices(child) } if logger.is_a?(LogStashLogger::MultiLogger)
          logger.device.respond_to?(:devices) ? logger.device.devices : [logger.device]
        end

        let(:tls_options) do
          client_options.merge(
            url: nil, ssl: true, ssl_params: { verify_mode: OpenSSL::SSL::VERIFY_PEER }, driver: :ruby
          )
        end

        it "gives the client the URI's options" do
          setup_and_connect
          expect(::Redis).to have_received(:new).with(client_options)
        end

        it "lets the URI win over the other options" do
          app.config.logstash.password = 'other'
          setup_and_connect
          expect(::Redis).to have_received(:new).with(client_options)
        end

        it "enables TLS for a rediss:// URI" do
          stub_const('JOpenSSL::VERSION', '0.19.0')
          app.config.logstash.uri = redis_uri.sub('redis:', 'rediss:')
          setup_and_connect
          expect(::Redis).to have_received(:new).with(tls_options)
        end

        %i[multi_delegator balancer multi_logger].each do |type|
          it "gives the client the URI's options inside a #{type}" do
            app.config.logstash = ActiveSupport::OrderedOptions.new.merge!(type: type, outputs: [{ type: :redis, uri: redis_uri }])
            setup_and_connect
            expect(::Redis).to have_received(:new).with(client_options)
          end

          it "enables TLS for a rediss:// URI inside a #{type}" do
            stub_const('JOpenSSL::VERSION', '0.19.0')
            outputs = [{ type: :redis, uri: redis_uri.sub('redis:', 'rediss:') }]
            app.config.logstash = ActiveSupport::OrderedOptions.new.merge!(type: type, outputs: outputs)
            setup_and_connect
            expect(::Redis).to have_received(:new).with(tls_options)
          end
        end
      end

      context "when configured with an HTTP URI" do
        let(:collector) { HTTPCollector.new }
        let(:uri) { "http://127.0.0.1:#{collector.port}/in?token=a&buffer_max_items=75" }

        after { collector.close }

        def expect_delivery
          LogStashLogger.setup(app)
          app.config.logger.error("from rails")
          app.config.logger.close

          request = collector.request
          expect(request.messages).to eq(["from rails"])
          expect(request.target).to eq("/in?token=a")
        end

        it "delivers records to it" do
          app.config.logstash.uri = uri
          expect_delivery
          expect(subject.device.instance_variable_get(:@buffer_config)).to include(max_items: 75)
        end

        %i[multi_delegator balancer multi_logger].each do |type|
          it "delivers records to it inside a #{type}" do
            app.config.logstash = { type: type, outputs: [{ uri: uri }] }
            expect_delivery
          end
        end
      end

      context "when configuring a multi delegator" do
        before(:each) do
          app.config.logstash.type = :multi_delegator
          app.config.logstash.outputs = [
            {
              type: :udp,
              uri: udp_uri
            },
            {
              type: :file,
              path: '/tmp/foo.log'
            }
          ]
          LogStashLogger.setup(app)
        end

        it "uses a multi delegator" do
          expect(subject.device).to be_a LogStashLogger::Device::MultiDelegator
          expect(subject.device.devices.map(&:class)).to eq([
            LogStashLogger::Device::UDP,
            LogStashLogger::Device::File
          ])
        end
      end

      context "when configuring a multi logger" do
        it "takes an output's type from its URI" do
          app.config.logstash = {
            type: :multi_logger,
            outputs: [{ uri: file_uri }, { type: :io, io: io }]
          }
          LogStashLogger.setup(app)
          subject.error("from rails")

          expect(File.read(file.path)).to include("from rails")
          expect(io.string).to include("from rails")
        end
      end

      context "when configured with an Array" do
        let(:collector) { HTTPCollector.new }
        let(:log_file) { Tempfile.new('rails-log') }
        let(:other_io) { StringIO.new }

        after { collector.close }

        def setup_outputs(*outputs)
          app.config.logstash = outputs
          LogStashLogger.setup(app)
          app.config.logger
        end

        def messages(text)
          text.lines.map { |line| JSON.parse(line)['message'] }
        end

        it "sends each record to one output per entry" do
          logger = setup_outputs({ uri: "http://127.0.0.1:#{collector.port}/in" }, { type: :file, path: file.path }, { type: :io, io: io })
          expect(logger).to be_a LogStashLogger::MultiLogger
          logger.error("from rails")
          logger.close

          expect(collector.request.messages).to eq(["from rails"])
          expect(messages(File.read(file.path))).to eq(["from rails"])
          expect(messages(io.string)).to eq(["from rails"])
        end

        it "works with a single entry" do
          setup_outputs({ type: :io, io: io }).error("from rails")
          expect(messages(io.string)).to eq(["from rails"])
        end

        it "accepts OrderedOptions entries" do
          setup_outputs(ActiveSupport::OrderedOptions.new.merge!(type: :io, io: io)).error("from rails")
          expect(messages(io.string)).to eq(["from rails"])
        end

        it "gives each entry its own formatter" do
          setup_outputs({ type: :io, io: io, formatter: ->(*, msg) { "plain #{msg}" } }, { type: :io, io: other_io }).error("from rails")
          expect(io.string).to eq("plain from rails")
          expect(messages(other_io.string)).to eq(["from rails"])
        end

        it "uses the Rails log path for a file without a path" do
          allow(app.config.paths["log"]).to receive(:first).and_return(log_file.path)
          setup_outputs({ type: :file }, { type: :io, io: io }).error("from rails")
          expect(messages(File.read(log_file.path))).to eq(["from rails"])
        end

        it "applies autoflush_log to every entry, as it does to a Hash" do
          [true, false].each do |autoflush|
            allow(app.config).to receive(:autoflush_log).and_return(autoflush)
            app.config.logstash = { type: :file, path: file.path, sync: !autoflush }
            LogStashLogger.setup(app)
            expect(app.config.logger.device.sync).to eq(autoflush)

            logger = setup_outputs({ type: :file, path: file.path, sync: !autoflush }, { uri: file_uri })
            expect(logger.loggers.map { |child| child.device.sync }).to eq([autoflush, autoflush])
          end
        end

        it "uses config.log_level for every output" do
          allow(app.config).to receive(:log_level).and_return(:warn)
          logger = setup_outputs({ type: :io, io: io }, { type: :io, io: other_io })
          logger.info("too low")
          logger.warn("kept")

          expect(logger.level).to eq(::Logger::WARN)
          expect([io, other_io].map { |output| messages(output.string) }).to eq([["kept"], ["kept"]])
        end

        it "supports tagging, silencing and reset through Rails.logger's broadcast" do
          logger = setup_outputs({ type: :io, io: io }, { type: :file, path: file.path })
          broadcast = ActiveSupport::BroadcastLogger.new(logger)
          broadcast.tagged("tag") { broadcast.error("tagged") }
          broadcast.silence { broadcast.info("silenced") }
          old_file = logger.loggers.last.device.io
          broadcast.reset
          broadcast.error("after reset")

          expect(old_file).to be_closed
          [io.string, File.read(file.path)].each do |text|
            expect(messages(text)).to eq(["tagged", "after reset"])
            expect(JSON.parse(text.lines.first)["tags"]).to eq(["tag"])
          end
        end

        it "does not change the Array or its entries" do
          outputs = [{ uri: file_uri }.freeze, { type: :io, io: io }.freeze].freeze
          app.config.logstash = outputs
          LogStashLogger.setup(app)
          expect(app.config.logstash).to equal(outputs)
        end

        it "does not set up a logger when it is empty" do
          expect(setup_outputs).to be_nil
        end
      end

      context "when logstash is not configured" do
        before(:each) do
          LogStashLogger.setup(app)
        end

        it "does not configure anything" do
          expect(app.config.logger).to be_nil
        end
      end
    end

    describe "Rails::Rack::SilenceRequest" do
      let(:logstash_logger) { Rails.logger.broadcasts.find { |logger| logger.is_a?(LogStashLogger) } }
      let(:endpoint) { ->(env) { Rails.logger.info("request"); [200, {}, []] } }
      let(:middleware) { Rails::Rack::SilenceRequest.new(endpoint, path: "/up") }

      it "keeps records for the silenced path out of the LogStashLogger output" do
        expect(Rails.logger).to be_a(ActiveSupport::BroadcastLogger)
        expect(logstash_logger.device).not_to receive(:write)
        middleware.call("PATH_INFO" => "/up")
      end

      it "writes records for other paths" do
        expect(logstash_logger.device).to receive(:write).once
        middleware.call("PATH_INFO" => "/other")
      end
    end
  end
end
