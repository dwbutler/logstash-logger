require 'logstash-logger'
require_relative 'support/unserializable_value'

describe LogStashLogger do
  let(:program_name) { 'MyApp' }
  let(:facility) { 128 } #Syslog::LOG_LOCAL0 }

  context 'Syslog' do
    subject { LogStashLogger.new(type: :syslog, program_name: program_name, facility: facility) }
    let(:syslog) { subject.class.class_variable_get(:@@syslog) }

    it { is_expected.to be_a Syslog::Logger }

    it 'writes formatted messages to syslog' do
      expect(syslog).to receive(:log)
      subject.info('test')
    end

    it 'sets the syslog identity' do
      expect(syslog.ident).to eq(program_name)
    end

    it 'sets the default facility if supported' do
      expect(subject.facility).to eq(facility) if subject.respond_to?(:facility)
    end
  end

  # Syslog::Logger passes the severity to its formatter as a number
  describe 'the severity field' do
    labels = { debug: 'DEBUG', info: 'INFO', warn: 'WARN', error: 'ERROR', fatal: 'FATAL', unknown: 'ANY' }

    # The records Syslog::Logger hands to syslog for the block
    def syslog_records(formatter: nil)
      # The process keeps the first program name
      logger = LogStashLogger.new(type: :syslog, program_name: program_name, formatter: formatter, error_logger: Logger.new(IO::NULL))
      records = []
      allow(logger.class.class_variable_get(:@@syslog)).to receive(:log) { |_, *text| records << format(*text) }
      yield logger
      records.map { |record| JSON.parse(record[/\{.*\}/m]) }
    end

    %i[json_lines json logstash_event cee cee_syslog].each do |formatter|
      it "is the name of the level with #{formatter}" do
        records = syslog_records(formatter: formatter) do |logger|
          labels.each_key { |level| logger.public_send(level, 'text') }
        end
        expect(records.map { |record| record['severity'] }).to eq(labels.values)
      end

      it "is the name of the level in the #{formatter} placeholder" do
        records = syslog_records(formatter: formatter) { |logger| logger.warn('n' => UnserializableValue.new) }
        expect(records).to match([include('message' => LogStashLogger::Formatter::Base::FAILED_TO_FORMAT_MSG, 'severity' => 'WARN')])
      end
    end

    it 'is the name of the level for JSON, Hash and LogStash::Event messages' do
      records = syslog_records do |logger|
        logger.warn('{"message":"json","severity":"DEBUG"}')
        logger.warn(message: 'hash')
        logger.warn(LogStash::Event.new('message' => 'event'))
      end
      expect(records.map { |record| record['severity'] }).to eq(%w[WARN WARN WARN])
    end

    it 'is still the one a LogStash::Event sets itself' do
      records = syslog_records { |logger| logger.warn(LogStash::Event.new('severity' => 7)) }
      expect(records.first['severity']).to eq(7)
    end

    it 'is the name of the level in customize_event' do
      seen = nil
      LogStashLogger.configure { |config| config.customize_event { |event| seen = event['severity'] } }
      syslog_records { |logger| logger.warn('text') }
      expect(seen).to eq('WARN')
    end
  end

  context 'when logger type is a string' do
    subject { LogStashLogger.new(type: 'syslog', program_name: program_name, facility: facility) }

    it { is_expected.to be_a Syslog::Logger }
  end
end
