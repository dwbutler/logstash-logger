require 'logstash-logger'
require_relative '../support/recording_device'

describe LogStashLogger::Device::Connectable do
  include_context 'device'

  let(:io) { double("IO") }

  subject { udp_device }

  describe "#reconnect" do
    context "with active IO connection" do
      before do
        subject.instance_variable_set(:@io, io)
      end

      it "closes the connection" do
        expect(io).to receive(:close).once
        subject.reconnect
      end
    end

    context "with no active IO connection" do
      before do
        subject.instance_variable_set(:@io, nil)
      end

      it "does nothing" do
        expect(io).to_not receive(:close)
        subject.reconnect
      end
    end
  end

  describe "#with_connection" do
    context "on exception" do
      before do
        allow(subject).to receive(:connected?) { raise(StandardError) }
        allow(subject).to receive(:warn)
      end

      context "with active IO connection" do
        before do
          subject.instance_variable_set(:@io, io)
        end

        it "closes the connection" do
          expect(io).to receive(:close).once

          expect {
            subject.with_connection do |connection|
              connection
            end
          }.to raise_error(StandardError)
        end
      end

      context "with no active IO connection" do
        before do
          subject.instance_variable_set(:@io, nil)
        end

        it "does nothing" do
          expect(io).to_not receive(:close)

          expect {
            subject.with_connection do |connection|
              connection
            end
          }.to raise_error(StandardError)
        end
      end
    end
  end
end

describe LogStashLogger::Device::Connectable, 'max_record_bytes' do
  let(:error_log) { StringIO.new }

  def device(**opts)
    LogStashLogger::Device.new({ type: :udp, port: 5228, sync: false, buffer_max_interval: 3600,
                                 buffer_flush_at_exit: false, error_logger: ::Logger.new(error_log) }.merge(opts))
  end

  def pending(dev)
    dev.instance_variable_get(:@buffer_state)[:pending_items][nil]
  end

  it 'is off by default' do
    dev = device
    dev.write('x' * 2_000_000)
    expect(pending(dev).size).to eq(1)
  end

  it 'drops only records over the limit, logging the size but not the content' do
    dev = device(max_record_bytes: 100)
    dev.write('small')
    dev.write('secret' * 50)
    expect(pending(dev)).to eq(['small'])
    expect(error_log.string).to include('dropping a record of 300 bytes: over max_record_bytes (100)')
    expect(error_log.string).not_to include('secret')
  end

  it 'measures records that are not Strings' do
    dev = device(max_record_bytes: 2)
    dev.write(123)
    expect(pending(dev)).to be_empty
  end

  it 'accepts a String value, as URI query options arrive' do
    dev = LogStashLogger::Device.new(uri: 'udp://localhost:5228?max_record_bytes=100', buffer_flush_at_exit: false,
                                     error_logger: ::Logger.new(error_log))
    dev.write('x' * 101)
    expect(pending(dev)).to be_empty
  end

  it 'rejects a value that is not a positive number' do
    expect { device(max_record_bytes: 'lots') }.to raise_error(ArgumentError)
    expect { device(max_record_bytes: 0) }.to raise_error(ArgumentError, /positive/)
  end

  it 'is not forwarded to the Redis client' do
    expect(::Redis).to receive(:new).with(hash_excluding(:max_record_bytes)).and_return(double('redis'))
    LogStashLogger::Device.new(type: :redis, max_record_bytes: 100, buffer_flush_at_exit: false).connect
  end
end

describe LogStashLogger::Device::Connectable, 'buffer_max_interval' do
  def device(interval)
    RecordingDevice.new(buffer_max_interval: interval)
  end

  def max_interval(dev)
    dev.instance_variable_get(:@buffer_config)[:max_interval]
  end

  it 'flushes on the timer when given as a String with a fraction' do
    dev = device('0.05')
    dev.write('a')
    wait_until(timeout: 2) { dev.lines.any? }

    expect(dev.lines).to eq(['a'])
    expect(dev.timer).to be_alive
    expect(max_interval(dev)).to eq(0.05)
  end

  it 'uses the default for nil or a blank String' do
    [nil, '', ' '].each { |blank| expect(max_interval(device(blank))).to eq(5) }
  end

  ['soon', '5s', [5], '-0.01', -1, '1e309', Float::INFINITY, -Float::INFINITY, Float::NAN].each do |invalid|
    it "rejects #{invalid.inspect}" do
      expect { device(invalid) }
        .to raise_error(ArgumentError, "buffer_max_interval must be a finite number of seconds, 0 or more: #{invalid.inspect}")
    end
  end

  it 'does not build the buffer again when the timer runs before the constructor returns' do
    device_class = Class.new(RecordingDevice) do
      attr_reader :resets

      def reset_buffer
        @resets = @resets.to_i + 1
        super
      end

      def flush_timer_thread
        super.tap { sleep 0.1 }
      end
    end
    dev = device_class.new(buffer_max_interval: 0)

    expect(dev.resets).to eq(1)
  ensure
    dev&.close
  end

  [0, '0'].each do |zero|
    it "flushes on the timer when it is #{zero.inspect}" do
      dev = device(zero)
      dev.write('a')
      wait_until(timeout: 2) { dev.lines.any? }

      expect(dev.lines).to eq(['a'])
      expect(dev.timer).to be_alive
    ensure
      dev&.close
    end
  end

  it 'leaves numeric values as they are' do
    require 'active_support'
    require 'active_support/duration'
    [2, 0.5, Rational(1, 2), ActiveSupport::Duration.seconds(2)].each { |number| expect(max_interval(device(number))).to equal(number) }
  end
end

describe LogStashLogger::Device::Connectable, 'buffer_max_items' do
  def device(items, **opts)
    RecordingDevice.new(buffer_max_items: items, buffer_max_interval: 3600, **opts)
  end

  def max_items(dev)
    dev.instance_variable_get(:@buffer_config)[:max_items]
  end

  it 'keeps the records logged when given as a String' do
    dev = device('3')
    logger = ::Logger.new(dev, formatter: ->(_severity, _time, _progname, message) { message })
    expect { %w[a b c].each { |message| logger.info(message) } }.not_to output.to_stderr

    expect(dev.lines).to eq(%w[a b c])
  end

  it 'reads a String as a decimal number' do
    { '10' => 10, '010' => 10, ' 7 ' => 7, '0' => 0, '-1' => -1 }.each do |string, number|
      expect(max_items(device(string))).to eq(number)
    end
  end

  it 'uses the default for nil or a blank String' do
    [nil, '', ' '].each { |blank| expect(max_items(device(blank))).to eq(50) }
  end

  it 'rejects a value that is not a whole number' do
    ['many', '5 items', '2.5', '0x10', [5]].each do |invalid|
      expect { device(invalid) }.to raise_error(ArgumentError, "buffer_max_items must be a whole number: #{invalid.inspect}")
    end
  end

  it 'leaves numeric values as they are' do
    [2, 2.5, Rational(5, 2)].each { |number| expect(max_items(device(number))).to equal(number) }
  end
end
