require 'logstash-logger'
require 'active_support'

describe LogStashLogger do
  include_context 'logger'

  describe "silenced logging" do

    it "yields the logger" do
      logger.silence do |yielded|
        expect(yielded).to eq(logger)
      end
    end

    it "silences any message below ERROR level by default" do
      logger.silence do
        expect(logger.device).to receive(:write).once
        logger.info("info")
        logger.warn("warning")
        logger.error("error")
      end
    end

    it "takes a custom log level to silence to" do
      logger.silence(::Logger::WARN) do
        expect(logger.device).to receive(:write).once
        logger.info("info")
        logger.warn("warning")
      end
    end

    it "restores the outer level when a nested silence ends" do
      written = []
      allow(logger.device).to receive(:write) { |record| written << record[/"message":"([^"]*)"/, 1] }

      logger.silence(::Logger::ERROR) do
        logger.silence(::Logger::WARN) do
          logger.info("inner info")      # below WARN: silenced
          logger.warn("inner warning")   # written
        end
        logger.warn("outer warning")     # below ERROR again: silenced
        logger.error("outer error")      # written
      end
      logger.info("after both")          # back to the configured level: written

      expect(written).to eq(["inner warning", "outer error", "after both"])
      expect(logger.level).to eq(::Logger::DEBUG)
    end
  end

  describe "silencing through ActiveSupport::BroadcastLogger" do
    let(:io) { StringIO.new }
    let(:io_logger) { LogStashLogger.new(type: :io, io: io) }
    let(:broadcast) { ActiveSupport::BroadcastLogger.new(io_logger) }

    it "does not write records below the temporary level" do
      broadcast.silence do
        broadcast.info("silenced info")
        broadcast.warn("silenced warning")
        broadcast.error("kept error")
      end

      expect(io.string).not_to include("silenced")
      expect(io.string).to include("kept error")
    end

    it "writes records at the configured level after the block" do
      broadcast.silence { }
      broadcast.info("after silence")

      expect(io.string).to include("after silence")
    end
  end

  describe "#add without a severity" do
    let(:io) { StringIO.new }
    let(:io_logger) { LogStashLogger.new(type: :io, io: io) }
    let(:multi_logger) { LogStashLogger.new(type: :multi_logger, outputs: [{ type: :io, io: io }]) }

    it "logs with severity UNKNOWN, as Ruby's Logger does" do
      [io_logger, multi_logger].each do |logger|
        logger.level = ::Logger::FATAL
        logger.add(nil, "message")
        logger.log(nil, "message")
      end

      events = io.string.lines.map { |line| JSON.parse(line).slice("message", "severity") }
      expect(events).to eq([{ "message" => "message", "severity" => "ANY" }] * 4)
    end
  end

  describe "#local_level=" do
    it "accepts an Integer, a Symbol or nil" do
      logger.local_level = ::Logger::WARN
      expect(logger.level).to eq(::Logger::WARN)

      logger.local_level = :error
      expect(logger.local_level).to eq(::Logger::ERROR)

      logger.local_level = nil
      expect(logger.local_level).to be_nil
      expect(logger.level).to eq(::Logger::DEBUG)
    end

    it "rejects other values" do
      expect { logger.local_level = "error" }.to raise_error(ArgumentError)
    end
  end
end
