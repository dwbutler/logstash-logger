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
          expect(::Redis).to have_received(:new).with(client_options.merge(url: nil, ssl: true, driver: :ruby))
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
            expect(::Redis).to have_received(:new).with(client_options.merge(url: nil, ssl: true, driver: :ruby))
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
