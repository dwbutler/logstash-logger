require 'logstash-logger'
require 'active_support'
require 'active_support/tagged_logging'
require 'active_support/broadcast_logger'

describe LogStashLogger do
  include_context 'logger'

  describe "tagged logging" do
    let(:message) { 'foo' }
    let(:tag) { 'bar' }

    it "puts tags into the tags array on the logstash event" do
      expect(logdev).to receive(:write) do |event_string|
        event = JSON.parse(event_string)
        expect(event['tags']).to match_array([tag])
        expect(event['message']).to eq(message)
      end

      logger.tagged(tag) do
        logger.info(message)
      end
    end

    it "doesn't put tags on the event when there are no tags" do
      expect(logdev).to receive(:write) do |event_string|
        event = JSON.parse(event_string)
        expect(event['tags']).to be_nil
        expect(event['message']).to eq(message)
      end

      logger.info(message)
    end

    context 'when tag is an integer' do
      let(:tag) { 10 }

      it "puts the integer into the tags array on the logstash event" do
        expect(logdev).to receive(:write) do |event_string|
          event = JSON.parse(event_string)
          expect(event['tags']).to match_array([10])
        end

        logger.tagged(tag) do
          logger.info(message)
        end
      end
    end
  end

  describe "tags set without a block" do
    let(:io) { StringIO.new }
    let(:other_io) { StringIO.new }
    let(:outputs) { [{ type: :io, io: io }, { type: :io, io: other_io }] }
    let(:logger) { LogStashLogger.new(type: :io, io: io) }

    after { Thread.current[:logstash_logger_tags] = nil }

    def logged_tags(output = io)
      output.string.lines.to_h { |line| JSON.parse(line).values_at("message", "tags") }
    end

    describe "#push_tags, #pop_tags and #clear_tags!" do
      it "adds and removes tags" do
        expect(logger.push_tags("a", ["b", nil, ""], "c")).to eq(%w[a b c])
        logger.info("pushed")
        logger.pop_tags
        logger.info("popped one")
        logger.pop_tags(2)
        logger.info("popped all")
        logger.push_tags("d")
        logger.clear_tags!
        logger.info("cleared")

        expect(logged_tags).to eq("pushed" => %w[a b c], "popped one" => %w[a b], "popped all" => nil, "cleared" => nil)
      end

      it "adds a tag once for all outputs of a multi_logger, nested ones included" do
        logger = LogStashLogger.new(type: :multi_logger, outputs: [{ type: :multi_logger, outputs: outputs }, { type: :io, io: io }])
        expect(logger.push_tags("a", "b")).to eq(%w[a b])
        expect(logger.formatter.current_tags).to eq(%w[a b])
        logger.pop_tags
        logger.info("popped one")
        logger.clear_tags!
        logger.info("cleared")

        expect(logged_tags).to eq("popped one" => ["a"], "cleared" => nil)
        expect(logged_tags(other_io)).to eq("popped one" => ["a"], "cleared" => nil)
      end

      it "does nothing in a multi_logger without loggers that have tags" do
        logger = LogStashLogger::MultiLogger.new([::Logger.new(io)])

        expect(logger.push_tags("a")).to eq([])
        expect { logger.pop_tags(1) }.not_to raise_error
      end
    end

    describe "#tagged" do
      it "returns a logger that adds the tags to its own records only" do
        tagged = logger.tagged("a", "b")
        tagged.info("copy")
        tagged.tagged("c").info("copy of the copy")
        tagged.tagged("d") { tagged.info("block") }
        tagged.info("copy again")
        logger.info("original")

        expect(tagged).to be_a(LogStashLogger)
        expect(logged_tags).to eq("copy" => %w[a b], "copy of the copy" => %w[a b c], "block" => %w[a b d],
                                  "copy again" => %w[a b], "original" => nil)
      end

      it "keeps the tags in effect when it is called" do
        tagged = logger.tagged("request") { logger.tagged("a") }
        tagged.info("later")

        expect(logged_tags).to eq("later" => %w[request a])
      end

      it "returns a multi_logger for a multi_logger" do
        logger = LogStashLogger.new(type: :multi_logger, outputs: outputs)
        logger.tagged("a").tagged("b").info("copy")
        logger.info("original")

        [io, other_io].each { |output| expect(logged_tags(output)).to eq("copy" => %w[a b], "original" => nil) }
      end

      it "works through ActiveSupport::BroadcastLogger" do
        ActiveSupport::BroadcastLogger.new(logger).tagged("a").info("copy")

        expect(logged_tags).to eq("copy" => ["a"])
      end

      it "leaves no tags behind with ActiveSupport's tag methods on the formatter" do
        logger = LogStashLogger.new(type: :io, io: io, formatter: ->(*, msg) { "#{msg}\n" })
        logger.formatter.extend(ActiveSupport::TaggedLogging::Formatter)
        logger.tagged("used") { logger.info("block") }
        logger.tagged("a").tagged("b").info("copy")
        logger.info("original")

        expect(io.string).to eq("[used] block\n[a] [b] copy\noriginal\n")
      end
    end

    it "logs without tags when the formatter has no tag methods" do
      [nil, ::Logger::Formatter.new].each do |formatter|
        logger.formatter = formatter
        expect(logger.push_tags("a")).to eq([])
        logger.pop_tags(1)
        logger.clear_tags!
        logger.tagged("a").info("copy")
        logger.tagged("a") { |yielded| yielded.info("block") }
      end

      expect(io.string.lines.map { |line| line[/\w+$/] }).to eq(%w[copy block] * 2)
    end
  end
end
