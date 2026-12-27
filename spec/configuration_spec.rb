require 'logstash-logger'

describe LogStashLogger do
  describe "#configure" do
    it 'auto initializes' do
      config = LogStashLogger.configure
      expect(config).to be_a LogStashLogger::Configuration
      expect(LogStashLogger.configuration).to eq(config)
    end

    it 'keeps the settings of earlier blocks' do
      LogStashLogger.configure { |config| config.customize_event { |event| event['app'] = 'shop' } }
      LogStashLogger.configure { |config| config.max_message_size = 5 }
      LogStashLogger.configure { |config| config.trust_message_fields = true }

      io = StringIO.new
      LogStashLogger.new(type: :io, io: io).info('message' => 'a long message', 'severity' => 'NOTICE')
      expect(JSON.parse(io.string)).to include('app' => 'shop', 'message' => 'a lon', 'severity' => 'NOTICE')
    end

    it 'keeps the error logger, so every logger reports to the same one' do
      error_logger = LogStashLogger.configuration.default_error_logger
      LogStashLogger.configure { |config| config.max_message_size = 5 }
      expect(LogStashLogger.configuration.default_error_logger).to equal(error_logger)
    end

    it 'replaces a setting that is set again' do
      LogStashLogger.configure { |config| config.max_message_size = 5 }
      LogStashLogger.configure { |config| config.max_message_size = nil }
      expect(LogStashLogger.configuration.max_message_size).to be_nil
    end

    it 'returns the same configuration with and without a block' do
      config = LogStashLogger.configuration
      expect(LogStashLogger.configure { |c| c.max_message_size = 5 }).to equal(config)
      expect(LogStashLogger.configure).to equal(config)
      expect(config.max_message_size).to eq(5)
    end

    describe LogStashLogger::Configuration do
      describe "#customize_event" do
        it 'allows each LogStash::Event to be customized' do
          config = LogStashLogger.configure do |config|
            config.customize_event do |event|
              event["test1"] = "response1"
            end
          end

          event = LogStash::Event.new({})
          config.customize_event_block.call(event)
          expect(event["test1"]).to eq("response1")
        end
      end
    end
  end
end
