require 'logstash-logger'
require 'active_support'
require 'socket'
require 'stringio'
require 'tempfile'

describe LogStashLogger::MultiLogger do
  include_context 'device'

  # Create a MultiLogger writing to both STDOUT and a StringIO
  subject { multi_logger }

  it { is_expected.to be_a LogStashLogger::MultiLogger }

  it "has multiple loggers" do
    expect(subject.loggers.count).to eq(2)
  end

  it "has one logger per output" do
    expect(subject.loggers[0].device).to be_a LogStashLogger::Device::Stdout
    expect(subject.loggers[1].device).to be_a LogStashLogger::Device::IO
  end

  it "allows a different formatter for each logger" do
    expect(subject.loggers[0].formatter.class).to eq ::Logger::Formatter
    expect(subject.loggers[1].formatter.class).to eq LogStashLogger::Formatter::JsonLines
  end

  it "logs to all loggers" do
    subject.loggers.each do |logger|
      expect(logger).to receive(:info).with("test")
    end

    subject.info("test")
  end

  it "supports silenced logging" do
    subject.loggers.each do |logger|
      expect(logger).to receive(:silence).and_call_original
      expect(logger.device).to receive(:write).once
    end

    subject.silence(::Logger::WARN) do |logger|
      expect(logger).to eq(subject)
      logger.info 'info'
      logger.warn 'warning'
    end
  end

  it "is silenced through ActiveSupport::BroadcastLogger" do
    ios = [StringIO.new, StringIO.new]
    multi = LogStashLogger.new(type: :multi_logger, outputs: ios.map { |io| { type: :io, io: io } })
    broadcast = ActiveSupport::BroadcastLogger.new(multi)

    broadcast.silence do
      broadcast.info("silenced info")
      broadcast.error("kept error")
    end
    broadcast.info("after silence")

    ios.each do |io|
      expect(io.string).not_to include("silenced")
      expect(io.string).to include("kept error", "after silence")
    end
  end

  it "supports tagged logging" do
    subject.loggers.each do |logger|
      expect(logger).to receive(:tagged).with('tag').and_call_original
      expect(logger.device).to receive(:write) do |event_string|
        event = JSON.parse(event_string)
        expect(event['tags']).to match_array(['tag'])
      end
    end

    subject.tagged('tag') do |logger|
      logger.info 'test'
    end
  end

  it "can call .reset on each logger" do
    subject.loggers.each do |logger|
      expect(logger).to receive(:reset).and_call_original
    end

    subject.reset
  end

  it "can be reset through ActiveSupport::BroadcastLogger" do
    subject.loggers.each do |logger|
      expect(logger).to receive(:reset)
    end

    ActiveSupport::BroadcastLogger.new(subject).reset
  end

  it "delegates #log to loggers" do
    subject.loggers.each do |logger|
      expect(logger).to receive(:add).with(::Logger::DEBUG, "test", nil)
    end

    subject.log(::Logger::DEBUG, "test")
  end

  describe "output type" do
    let(:server) { TCPServer.new('127.0.0.1', 0) }
    let(:server_uri) { "tcp://127.0.0.1:#{server.addr[1]}" }

    after { server.close }

    def received_message
      expect(IO.select([server], nil, nil, 5)).to be_truthy, "nothing connected to the output's URI"
      client = server.accept
      JSON.parse(client.gets)['message']
    ensure
      client.close if client
    end

    it "comes from the URI of an output without its own type" do
      multi = LogStashLogger.new(
        type: :multi_logger,
        sync: true,
        outputs: [{ uri: server_uri }, { type: :file, path: file.path }]
      )

      multi.info("to both")

      expect(JSON.parse(File.read(file.path))['message']).to eq("to both")
      expect(received_message).to eq("to both")
    end

    it "comes from the URI in a nested multi_logger" do
      multi = LogStashLogger.new(
        type: :multi_logger,
        sync: true,
        outputs: [{ type: :multi_logger, outputs: [{ uri: server_uri }, { type: :io, io: io }] }]
      )

      multi.info("nested")

      expect(JSON.parse(io.string)['message']).to eq("nested")
      expect(received_message).to eq("nested")
    end

    it "is UDP for an output with neither a type nor a URI" do
      multi = LogStashLogger.new(type: :multi_logger, outputs: [{ port: port }])
      expect(multi.loggers[0].device).to be_a LogStashLogger::Device::UDP

      expect { LogStashLogger.new(type: :multi_logger, outputs: [{}]) }
        .to raise_error(ArgumentError, "Port is required")
    end

    it "does not modify the options hash" do
      opts = { type: :multi_logger, outputs: [{ uri: file_uri }] }
      expect { LogStashLogger.new(opts) }
        .not_to change { opts.merge(outputs: opts[:outputs].map(&:dup)) }
    end
  end
end
