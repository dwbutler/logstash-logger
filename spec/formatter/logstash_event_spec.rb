require 'logstash-logger'

describe LogStashLogger::Formatter::LogStashEvent do
  include_context "formatter"

  it "outputs a LogStash::Event" do
    expect(formatted_message).to be_a LogStash::Event
    expect(formatted_message["message"]).to eq(message)
  end

  it "keeps the class of a logged event, and leaves that event alone" do
    event_class = Class.new(LogStash::Event)
    event = event_class.new("message" => "hello", "@timestamp" => time)
    formatted = subject.call(severity, time, progname, event)

    expect(formatted).to be_an_instance_of(event_class)
    expect(formatted).not_to equal(event)
    expect(event.to_hash).to eq("message" => "hello", "@timestamp" => time, "@version" => "1")
    expect(event.singleton_class.included_modules).to eq(event_class.included_modules)
  end

  it "does not change the event's fields when it is written" do
    formatted = subject.call(severity, time, progname, "a\xFF")
    allow(subject).to receive(:error_logger).and_return(Logger.new(IO::NULL))

    expect { formatted.to_s }.not_to(change { formatted.to_hash.dup })
  end

  it "writes what a subclass or a caller changed in the returned event" do
    formatter = Class.new(described_class) do
      def call(*)
        super.tap { |event| event["added"] = "by subclass" }
      end
    end.new
    event = formatter.call(severity, time, progname, message)
    event["also"] = "by caller"

    expect(JSON.parse(event.to_s)).to include("message" => message, "added" => "by subclass", "also" => "by caller")
  end
end
