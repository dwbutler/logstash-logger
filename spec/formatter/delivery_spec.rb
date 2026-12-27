require 'logstash-logger'
require 'aws-sdk-firehose'
require 'aws-sdk-kinesis'
require 'io/wait'
require 'json'
require 'logger'
require 'redis'
require 'ruby-kafka'
require 'socket'
require 'tmpdir'
require_relative '../support/http_collector'
require_relative '../support/unserializable_value'

# What a collector receives with each built-in formatter, through real outputs.
describe LogStashLogger::Formatter, 'delivery' do
  # How a collector reads one record of each format
  json = ->(record) { JSON.parse(record) }
  cee = ->(record) { JSON.parse(record[/@cee:(.*)/m, 1]) }
  built_in = { json: json, json_lines: json, logstash_event: json, cee: cee, cee_syslog: cee }
  own_line = %i[json_lines logstash_event cee_syslog]

  let(:error_log) { StringIO.new }

  # Everything an IO output writes for the block
  def output(**options)
    io = StringIO.new
    yield LogStashLogger.new(type: :io, io: io, error_logger: ::Logger.new(error_log), **options)
    io.string
  end

  it 'is tested here for every built-in formatter' do
    classes = described_class.constants.map { |name| described_class.const_get(name) }
    classes = classes.select { |const| const.is_a?(Class) } - [described_class::Base]
    expect(built_in.keys.map { |type| described_class.formatter_klass(type) }).to match_array(classes)
  end

  built_in.each do |type, parse|
    context "with #{type}" do
      it 'delivers the record' do
        record = parse.call(output(formatter: type) { |logger| logger.info('message' => 'hello', 'user' => 1) })

        expect(record).to include('message' => 'hello', 'user' => 1, 'severity' => 'INFO', '@version' => '1')
        expect(Time.iso8601(record['@timestamp'])).to be_within(60).of(Time.now)
      end

      it 'delivers nothing for a cancelled event' do
        expect(output(formatter: type, customize_event: :cancel.to_proc) { |logger| logger.info('hello') }).to eq('')
      end

      it 'cuts a message at max_message_size without splitting a character' do
        text = "a\u00E9\u65E5\u{1F600}" # characters of 1, 2, 3 and 4 bytes
        messages = (0..text.bytesize + 1).map do |limit|
          LogStashLogger.configure { |config| config.max_message_size = limit }
          parse.call(output(formatter: type) { |logger| logger.info(text) })['message']
        end

        expect(messages).to eq([0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 4, 4].map { |size| text[0, size] })
        expect(error_log.string).to eq('')
      end

      next unless own_line.include?(type)

      it 'writes each record on its own line' do
        text = output(formatter: type) { |logger| %W[one two\nlines three].each { |message| logger.info(message) } }

        expect(text).to end_with("\n")
        expect(text.lines.map { |line| parse.call(line)['message'] }).to eq(%W[one two\nlines three])
      end
    end
  end

  describe 'of logstash_event, compared with json_lines' do
    # The same log calls with both formatters. An event keeps its own time.
    def expect_same_output(**options, &block)
      expected, actual = %i[json_lines logstash_event].map do |formatter|
        output(formatter: formatter, **options, &block).gsub(/(?<="@timestamp":")[^"]+/, 'time')
      end
      expect(expected).not_to eq('')
      expect(actual).to eq(expected)
      actual
    end

    after { LogStashLogger.configure { |config| config.max_message_size = nil } }

    it 'is the same for Strings, JSON, Hashes and events' do
      expect_same_output do |logger|
        logger.warn('text')
        logger.warn('{"message":"json","severity":"DEBUG"}')
        logger.warn(message: 'hash', nested: { a: [1, nil] })
        logger.warn(LogStash::Event.new('message' => 'event', '@timestamp' => Time.at(0)))
      end
    end

    it 'is the same with customize_event' do
      remove_time = ->(event) { event['extra'] = 'x'; event.remove('@timestamp') }
      expect(expect_same_output(customize_event: remove_time) { |logger| logger.info('hello') }).to include('"extra":"x"')
    end

    it 'is the same with tags' do
      text = expect_same_output { |logger| logger.tagged('a', 'b') { logger.info('hello') } }
      expect(JSON.parse(text)['tags']).to eq(%w[a b])
    end

    it 'is the same with max_message_size' do
      LogStashLogger.configure { |config| config.max_message_size = 3 }
      expect(JSON.parse(expect_same_output { |logger| logger.info('hello') })['message']).to eq('hel')
    end

    it 'is the same for invalid bytes, and both report them' do
      text = expect_same_output { |logger| logger.info('message' => "a\xFFb", 'nested' => { "k\xFF" => ["\xFE".b] }) }
      expect(JSON.parse(text)).to include('message' => "a\uFFFDb", 'nested' => { "k\uFFFD" => ["\uFFFD"] })
      expect(error_log.string.scan('Invalid encoding in event').size).to eq(2)
    end

    it 'is the same placeholder for a record that cannot be serialized' do
      circular = {}.tap { |hash| hash['self'] = hash }
      text = expect_same_output do |logger|
        logger.info('n' => UnserializableValue.new)
        logger.info(circular)
        logger.info('next')
      end
      expect(text.lines.map { |line| JSON.parse(line)['message'] })
        .to eq([described_class::Base::FAILED_TO_FORMAT_MSG] * 2 + ['next'])
    end

    it 'is the same through each output of a multi_logger, multi_delegator and balancer' do
      %i[multi_logger multi_delegator balancer].each do |type|
        texts = %i[json_lines logstash_event].map do |formatter|
          io = StringIO.new
          outputs = [{ type: :io, io: io }, { type: :io, io: io }]
          LogStashLogger.new(type: type, formatter: formatter, outputs: outputs).info('hello')
          io.string.gsub(/(?<="@timestamp":")[^"]+/, 'time')
        end
        expect(texts.last.lines.size).to eq(type == :balancer ? 1 : 2)
        expect(texts.last).to eq(texts.first)
      end
    end

    it 'is the same through a plain Logger that gets its formatter from a MultiLogger' do
      io = StringIO.new
      LogStashLogger::MultiLogger.new([::Logger.new(io)]).tap do |logger|
        logger.loggers.first.formatter = nil
        logger.formatter = described_class.new(:logstash_event)
      end.info('hello')
      expect(JSON.parse(io.string)['message']).to eq('hello')
    end
  end

  describe 'of logstash_event through each output' do
    let(:messages) { %W[one two\nlines three] }

    def log(sync: nil, **options)
      logger = LogStashLogger.new(
        formatter: :logstash_event, sync: sync, buffer_max_interval: 3600, buffer_flush_at_exit: false,
        error_logger: ::Logger.new(error_log), **options
      )
      messages.each { |message| logger.info(message) }
      yield if block_given?
      logger.close
    end

    def expect_messages(records)
      expect(error_log.string).to eq('')
      expect(records.map { |record| JSON.parse(record)['message'] }).to eq(messages)
    end

    it 'writes one line per record to a file, also with rotation' do
      Dir.mktmpdir do |dir|
        [{}, { shift_age: 2, shift_size: 1_000_000 }].each_with_index do |options, index|
          path = File.join(dir, "#{index}.log")
          log(type: :file, path: path, **options)
          expect_messages(File.readlines(path).reject { |line| line.start_with?('#') })
        end
      end
    end

    it 'writes one record per syslog message' do
      # The process keeps the first program name, which syslog_spec.rb checks
      logger = LogStashLogger.new(type: :syslog, program_name: 'MyApp', formatter: :logstash_event)
      records = []
      allow(logger.class.class_variable_get(:@@syslog)).to receive(:log) { |_, *text| records << format(*text) }
      messages.each { |message| logger.info(message) }
      expect_messages(records)
    end

    { 'in sync mode' => true, 'buffered' => nil }.each do |mode, sync|
      context mode do
        it 'writes one line per record to TCP and Unix sockets' do
          Dir.mktmpdir do |dir|
            tcp = TCPServer.new('127.0.0.1', 0)
            unix = UNIXServer.new(File.join(dir, 's'))
            { tcp => { type: :tcp, host: '127.0.0.1', port: tcp.addr[1] },
              unix => { type: :unix, path: File.join(dir, 's') } }.each do |server, options|
              received = Thread.new { server.accept.then { |socket| socket.read.tap { socket.close } } }
              log(sync: sync, **options)
              expect(received.join(5)).to be_truthy
              expect_messages(received.value.lines)
            ensure
              received&.kill
              server.close
            end
          end
        end

        it 'sends one UDP datagram per record, and the placeholder for one that is too large' do
          socket = UDPSocket.new.tap { |udp| udp.bind('127.0.0.1', 0) }
          messages << 'x' * 8000
          log(type: :udp, host: '127.0.0.1', port: socket.addr[1], max_datagram_size: 5000, sync: sync)
          records = messages.map { socket.wait_readable(2) && JSON.parse(socket.recv(65_535)) }

          expect(records.first(3).map { |record| record['message'] }).to eq(messages.first(3))
          expect(records.last['tags']).to eq([LogStashLogger::Device::UDP::OversizedRecord::TAG])
        ensure
          socket&.close
        end

        it 'posts the records to HTTP' do
          collector = HTTPCollector.new
          log(type: :http, url: "http://127.0.0.1:#{collector.port}", sync: sync)
          received = []
          received.concat(collector.request&.messages || break) while received.size < messages.size
          expect(received).to eq(messages)
        ensure
          collector&.close
        end

        it 'pushes the records to Redis' do
          server = TCPServer.new('127.0.0.1', 0)
          received = []
          thread = Thread.new do
            client = server.accept
            while (header = client.gets)
              command = Array.new(header[1..].to_i) { client.read(client.gets[1..].to_i + 2).delete_suffix("\r\n") }
              received.concat(command.drop(2)) if command.first.casecmp?('rpush')
              client.write({ 'hello' => "%1\r\n+proto\r\n:3\r\n", 'rpush' => ":1\r\n" }.fetch(command.first.downcase, "+OK\r\n"))
            end
          end
          log(type: :redis, host: '127.0.0.1', port: server.addr[1], reconnect_attempts: 0, sync: sync)
          expect_messages(received)
        ensure
          thread&.kill
          server&.close
        end

        # The client's own producer, which checks each value; only the broker is missing
        it 'produces the records to Kafka' do
          produced = []
          producer = ::Kafka.new(['127.0.0.1:1']).producer
          allow(producer).to receive(:produce).and_wrap_original do |original, value, **options|
            original.call(value, **options)
            produced << value
          end
          allow(producer).to receive(:deliver_messages)
          allow_any_instance_of(::Kafka::Client).to receive(:producer).and_return(producer)
          log(type: :kafka, brokers: '127.0.0.1:1', topic: 'logs', sync: sync)
          expect_messages(produced)
        end

        # The clients' own stubs, which check the request
        it 'puts the records on Kinesis and Firehose' do
          { kinesis: [::Aws::Kinesis::Client, :put_records, { failed_record_count: 0, records: [] }],
            firehose: [::Aws::Firehose::Client, :put_record_batch, { failed_put_count: 0, request_responses: [] }]
          }.each do |type, (client_class, operation, response)|
            client = client_class.new(region: 'us-east-1', stub_responses: { operation => response })
            allow(client_class).to receive(:new).and_return(client)
            log(type: type, sync: sync)
            expect_messages(client.api_requests.flat_map { |request| request[:params][:records] }.map { |record| record[:data] })
          end
        end
      end
    end

    it 'sends a buffered record as it was when it was logged' do
      details = { 'state' => 'before' }
      server = TCPServer.new('127.0.0.1', 0)
      received = Thread.new { server.accept.read }
      messages.replace([{ 'details' => details }])
      log(type: :tcp, host: '127.0.0.1', port: server.addr[1]) { details['state'] = 'after' }
      expect(received.join(5)).to be_truthy
      expect(JSON.parse(received.value)['details']).to eq('state' => 'before')
    ensure
      received&.kill
      server&.close
    end

    it 'applies max_record_bytes to the text of the record' do
      messages << 'x' * 8000
      collector = HTTPCollector.new
      log(type: :http, url: "http://127.0.0.1:#{collector.port}", max_record_bytes: 5000)
      expect(collector.request&.messages).to eq(messages.first(3))
      expect(error_log.string).to match(/dropping a record of \d+ bytes: over max_record_bytes/)
    ensure
      collector&.close
    end
  end
end
