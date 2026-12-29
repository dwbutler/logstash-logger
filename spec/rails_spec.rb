require 'rails'
require 'action_controller/railtie'
require 'rack/mock'
require 'logstash-logger'
require 'logstash-logger/railtie'
require 'rails/rack/silence_request'
require 'redis'
require 'delegate'
require_relative 'support/http_collector'

module Test
  # Runs a block of the current example around the rest of the middleware
  class Middleware
    class << self
      attr_accessor :around
    end

    def initialize(app, name)
      @app = app
      @name = name
    end

    def call(env)
      self.class.around ? self.class.around.call(@name, -> { @app.call(env) }) : @app.call(env)
    end
  end

  class Application < ::Rails::Application
    config.eager_load = false

    config.logstash.port = PORT
    config.log_level = :info

    # For the requests under "config.log_tags"
    config.log_tags = [:request_id, ->(_request) { "two" }, "three"]
    config.middleware.insert_before(Rails::Rack::Logger, Middleware, "outer middleware")
    config.middleware.use(Middleware, "inner middleware")
    config.secret_key_base = "x" * 64
    config.hosts.clear
    config.action_dispatch.show_exceptions = :none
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

    describe "config.log_tags" do
      let(:tags) { %w[request-1 two three] }
      let(:other_io) { StringIO.new }

      around do |example|
        previous = Rails.logger, ActiveSupport::LogSubscriber.logger
        example.run
      ensure
        Rails.logger, ActiveSupport::LogSubscriber.logger = previous
        Thread.current[:logstash_logger_tags] = nil
      end

      # A real request, through all of the Rails middleware
      def request(*loggers, id: "request-1", &action)
        Rails.logger = ActiveSupport::LogSubscriber.logger = ActiveSupport::BroadcastLogger.new(*loggers)
        action ||= -> { Rails.logger.info("in the request") }
        app.routes.draw { get "/tags", to: ->(_env) { action.call; [200, {}, []] } }
        Rack::MockRequest.new(app).get("/tags", "HTTP_X_REQUEST_ID" => id)
      end

      def new_logger(**options)
        LogStashLogger.new(type: :io, io: io, **options)
      end

      # The first word of each message, with its tags
      def logged_tags(output = io)
        output.string.lines.map { |line| JSON.parse(line) }.map { |event| [event["message"][/\w+/], event["tags"]] }
      end

      def tags_left
        Thread.current[:logstash_logger_tags].to_a
      end

      # An app may format records with something that knows nothing about tags
      def plain_formatters
        { "Logger::Formatter" => ::Logger::Formatter.new, "a lambda" => ->(*, msg) { "#{msg}\n" },
          "a custom class" => Class.new { def call(*, msg) = "#{msg}\n" }.new }
      end

      it "tags every record of a request, and none after it" do
        logger = new_logger
        request(logger)
        logger.info("after")

        expect(logged_tags).to eq([["Started", tags], ["in", tags], ["after", nil]])
        expect(tags_left).to be_empty
      end

      %i[multi_logger multi_delegator balancer].each do |type|
        it "adds each tag once with a #{type}" do
          seen = []
          customize = ->(_event) { seen << tags_left.dup }
          request(LogStashLogger.new(type: type, customize_event: customize, outputs: [{ type: :io, io: io }, { type: :io, io: other_io }]))

          records = logged_tags + logged_tags(other_io)
          expect(records.size).to eq(type == :balancer ? 2 : 4)
          expect(records.map(&:last)).to all(eq(tags))
          expect(seen).to all(eq(tags))
          expect(tags_left).to be_empty
        end
      end

      # Rails then removes two tags, one for each logger, instead of three
      it "leaves no tags for the next request when the broadcast has two loggers with tags" do
        others = [LogStashLogger.new(type: :io, io: other_io), ActiveSupport::TaggedLogging.new(::Logger.new(other_io))]
        others.each do |other|
          [io, other_io].each { |output| output.reopen(+"") }
          loggers = [new_logger, other]
          request(*loggers)
          expect(tags_left).to be_empty
          request(*loggers, id: "request-2")

          expect(logged_tags).to eq(%w[request-1 request-2].flat_map { |id| [["Started", [id, "two", "three"]], ["in", [id, "two", "three"]]] })
          expect(other_io.string.lines.last).to include("request-2").and include("in the request")
        end
      end

      # Rails takes the number of loggers in its BroadcastLogger for the number of
      # tags to remove, so too many or too few would be removed.
      describe "tags outside of the request" do
        let(:probe) { LogStashLogger.new(type: :io, io: StringIO.new) }
        let(:seen) { {} }

        after { Test::Middleware.around = nil }

        # Notes every tag on the thread: a record would not show one that is there twice
        def note(name)
          seen[name] = tags_left.dup
        end

        # Both middleware have a tagged block. The outer one also notes the tags
        # when the body is closed: after Rails removed the request's tags, and
        # before the executor completes the request.
        def tag_in_middleware
          Test::Middleware.around = lambda do |name, app|
            response = probe.tagged(name) do
              app.call.tap { note("#{name} after the app") }
            rescue
              note("#{name} rescue")
              raise
            end
            next response unless name == "outer middleware"
            [*response.first(2), Rack::BodyProxy.new(response.last) { note("body closed") }]
          end
        end

        def with_request_tags(count)
          stack = app.config.log_tags
          previous = stack.dup
          stack.replace(previous.first(count))
          yield
        ensure
          stack.replace(previous)
        end

        def new_loggers(types)
          types.map { |type| LogStashLogger.new(type: type, io: io, outputs: Array.new(2) { { type: :io, io: io } }) }
        end

        around_request = %w[outer around]
        broadcasts = {
          "one logger" => %i[io], "two loggers" => %i[io io], "three loggers" => %i[io io io],
          "a multi_logger" => %i[multi_logger], "a multi_logger and a logger" => %i[multi_logger io]
        }
        broadcasts.each do |name, types|
          [1, 2, 3].each do |count|
            it "are kept with #{name} and #{count} request tag(s)" do
              tag_in_middleware
              with_request_tags(count) do
                probe.tagged(*around_request) do
                  request(*new_loggers(types)) { Rails.logger.info("in the request"); note("in the request") }
                  note("after the request")
                end
              end
              note("outside")

              outer = [*around_request, "outer middleware"]
              request_tags = [*outer, *tags.first(count)]
              expect(seen).to eq(
                "in the request" => [*request_tags, "inner middleware"], "inner middleware after the app" => [*request_tags, "inner middleware"],
                "outer middleware after the app" => request_tags, "body closed" => around_request,
                "after the request" => around_request, "outside" => []
              )
              expect(logged_tags.last).to eq(["in", [*request_tags, "inner middleware"]])
            end

            it "are kept with #{name} and #{count} request tag(s) when the request raises" do
              tag_in_middleware
              with_request_tags(count) do
                probe.tagged(*around_request) do
                  expect { request(*new_loggers(types)) { raise "failed" } }.to raise_error("failed")
                  note("after the request")
                end
              end

              outer = [*around_request, "outer middleware"]
              expect(seen).to eq("inner middleware rescue" => [*outer, *tags.first(count), "inner middleware"],
                                 "outer middleware rescue" => outer, "after the request" => around_request)
            end
          end
        end
      end

      # ActiveSupport's logger leaves out more tags than ours does
      describe "blank tags" do
        let(:rails_logger) { ActiveSupport::TaggedLogging.new(::Logger.new(other_io)) }

        # Adds and removes tags as Rails does for a request, without the flush at
        # the end, which clears all tags of an ActiveSupport logger
        def push_and_pop(group, *tags)
          group.push_tags(*tags).size.tap do |count|
            group.info("in")
            group.pop_tags(count) if count > 0
          end
        end

        {
          "false" => false, "spaces" => " \t\n", "a no-break space" => "\u00a0", "nil" => nil, "an empty Array" => []
        }.each do |name, blank|
          %w[BroadcastLogger MultiLogger].each do |type|
            it "leaves out #{name} in every logger of a #{type}, so that the outer tags are kept" do
              logger = new_logger
              loggers = [logger, rails_logger]
              Rails.logger = type == "MultiLogger" ? LogStashLogger::MultiLogger.new(loggers) : ActiveSupport::BroadcastLogger.new(*loggers)

              logger.tagged("outer") do
                rails_logger.tagged("outer") do
                  app.executor.wrap { expect(push_and_pop(Rails.logger, "request-id", blank)).to eq(1) }
                  Rails.logger.info("after")
                end
              end

              expect(logged_tags).to eq([["in", %w[outer request-id]], ["after", ["outer"]]])
              expect(other_io.string).to eq("[outer] [request-id] in\n[outer] after\n")
            end
          end
        end

        it "adds a tag with invalid bytes, which ActiveSupport cannot check" do
          app.config.log_tags << "\xff"
          expect(request(new_logger, new_logger).status).to eq(200)

          expect(logged_tags).to eq([["Started", [*tags, "\uFFFD"]], ["in", [*tags, "\uFFFD"]]].flat_map { |record| [record] * 2 })
          expect(tags_left).to be_empty
        ensure
          app.config.log_tags.pop
        end
      end

      # The counting must not break a request that works without this gem
      describe "with unusual loggers" do
        # Has tags like Rails' loggers do, but only the methods that a
        # BroadcastLogger needs, so no formatter
        let(:foreign_class) do
          Class.new do
            attr_reader :tags, :tags_at_info

            def initialize(&result)
              @tags = []
              @result = result || ->(_logger, pushed) { pushed }
            end

            def push_tags(*pushed)
              @tags.concat(pushed)
              @result.call(self, pushed)
            end

            def info(*) = @tags_at_info = @tags.dup
            def level = 0
            %i[debug? info? warn? error? fatal?].each { |name| define_method(name) { true } }
            %i[debug warn error fatal unknown add << level= formatter=].each { |name| define_method(name) { |*| true } }
          end
        end
        let(:foreign_with_pop) { Class.new(foreign_class) { def pop_tags(count = 1) = @tags.pop(count) } }

        def expect_right_tags(*loggers, foreign: loggers.last)
          loggers.first.tagged("outer") do
            expect(request(*loggers).status).to eq(200)
            expect(tags_left).to eq(["outer"])
          end
          expect(logged_tags).to eq([["Started", ["outer", *tags]], ["in", ["outer", *tags]]])
          expect(foreign.tags_at_info).to eq(tags)
        end

        {
          "the added tags" => nil, "nil" => ->(*) { nil }, "itself" => ->(logger, _) { logger },
          "a number" => ->(_, pushed) { pushed.size }, "all of its tags" => ->(logger, _) { logger.tags + ["older"] * 5 }
        }.each do |name, result|
          it "works next to a logger without a formatter whose push_tags returns #{name}" do
            foreign = foreign_with_pop.new(&result)
            expect_right_tags(new_logger, foreign)

            expect(foreign.tags).to be_empty
          end
        end

        it "works next to a logger without pop_tags" do
          expect_right_tags(new_logger, foreign_class.new)
        end

        it "works with such a logger in a multi_logger" do
          foreign = foreign_with_pop.new { nil }
          multi_logger = LogStashLogger::MultiLogger.new([new_logger, foreign])
          expect_right_tags(multi_logger, foreign: foreign)
        end

        it "adds the tags to a logger with tags of its own that uses our formatter" do
          ours = new_logger
          foreign = foreign_with_pop.new
          foreign.define_singleton_method(:formatter) { ours.formatter }
          expect_right_tags(ours, foreign)
        end

        it "adds the tags to each of two formatters whose current_tags is not an Array" do
          formatters = Array.new(2) do
            Class.new(foreign_with_pop) { def call(*, message) = "#{message} #{tags}\n"; def current_tags = nil }.new
          end
          loggers = formatters.map { |formatter| new_logger.tap { |logger| logger.formatter = formatter } }
          expect(request(*loggers).status).to eq(200)

          expect(io.string.lines.last(2)).to eq(["in the request #{tags}\n"] * 2)
        end

        it "leaves a frozen BroadcastLogger as it is" do
          allow(ActiveSupport::BroadcastLogger).to receive(:new).and_wrap_original { |new, *loggers| new.call(*loggers).freeze }
          expect(request(new_logger, new_logger).status).to eq(200)
          expect(tags_left).to be_empty
        end

        it "leaves the push_tags that an app gave its BroadcastLogger" do
          own = Module.new do
            def push_tags(*tags) = broadcasts.map { |logger| logger.push_tags("own", *tags) }.first
          end
          allow(ActiveSupport::BroadcastLogger).to receive(:new).and_wrap_original { |new, *loggers| new.call(*loggers).extend(own) }
          request(new_logger)

          expect(logged_tags.last).to eq(["in", ["own", *tags]])
          expect(tags_left).to be_empty
        end

        it "works with a Rails.logger that only delegates to a BroadcastLogger" do
          allow(ActiveSupport::BroadcastLogger).to receive(:new).and_wrap_original { |new, *loggers| SimpleDelegator.new(new.call(*loggers)) }
          expect(request(new_logger, new_logger).status).to eq(200)
          expect(tags_left).to be_empty
        end
      end

      it "leaves no tags for the next request when the app pushes tags of its own" do
        2.times { request(new_logger) { Rails.logger.push_tags("left") } }

        expect(logged_tags).to eq([["Started", tags]] * 2)
        expect(tags_left).to be_empty
      end

      it "keeps the tags of a block around the request" do
        logger = new_logger
        logger.tagged("outer") do
          request(logger)
          logger.info("after")
        end

        expect(logged_tags).to eq([["Started", ["outer", *tags]], ["in", ["outer", *tags]], ["after", ["outer"]]])
      end

      it "leaves no tags after a request that raises" do
        logger = new_logger
        expect { request(logger) { raise "failed" } }.to raise_error("failed")

        expect(logged_tags.first).to eq(["Started", tags])
        expect(tags_left).to be_empty
      end

      [{}, { force: true }].each do |options|
        it "keeps the tags after a flush(#{options.map { |k, v| "#{k}: #{v}" }.join}) in the middle of a request" do
          request(new_logger) do
            Rails.logger.flush(**options)
            Rails.logger.info("flushed")
          end

          expect(logged_tags).to eq([["Started", tags], ["flushed", tags]])
          expect(tags_left).to be_empty
        end
      end

      it "works without tags when the formatter has no tag methods" do
        plain_formatters.each do |name, formatter|
          [new_logger, LogStashLogger.new(type: :multi_logger, outputs: [{ type: :io, io: io }])].each do |logger|
            io.truncate(0)
            io.rewind
            (logger.respond_to?(:loggers) ? logger.loggers.first : logger).formatter = formatter

            expect(request(logger).status).to eq(200), name
            expect(io.string).to include("in the request"), name
            expect(tags_left).to be_empty, name
          end
        end
      end

      it "tags records of a formatter with ActiveSupport's tag methods, and of the other outputs" do
        logger = LogStashLogger.new(type: :multi_logger, outputs: [
          { type: :io, io: other_io, formatter: ::Logger::Formatter }, { type: :io, io: io }
        ])
        logger.loggers.first.formatter.extend(ActiveSupport::TaggedLogging::Formatter)
        request(logger)
        logger.info("after")

        expect(other_io.string.lines.map { |line| line[/-- : (.*)/, 1] })
          .to match([/\A\[request-1\] \[two\] \[three\] Started/, "[request-1] [two] [three] in the request", "after"])
        expect(logged_tags).to eq([["Started", tags], ["in", tags], ["after", nil]])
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
