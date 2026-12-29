require 'logstash-logger'
require 'logger'
require 'socket'
require_relative '../support/http_collector'

describe LogStashLogger::Device::HTTP, 'when the collector does not answer' do
  # Connections succeed, but nobody accepts them, so nothing is read or answered
  let!(:server) { TCPServer.new('127.0.0.1', 0) }
  let(:address) { "127.0.0.1:#{server.addr[1]}" }
  let(:error_log) { StringIO.new }

  after { server.close }

  def device(**opts)
    LogStashLogger::Device.new({ type: :http, url: "http://#{address}/", buffer_max_interval: 3600,
                                 buffer_flush_at_exit: false, error_logger: ::Logger.new(error_log) }.merge(opts))
  end

  def pending_count(device)
    device.instance_variable_get(:@buffer_state)[:pending_count]
  end

  # Fails instead of waiting for as long as the output does
  def expect_to_return(limit: 5, &block)
    thread = Thread.new(&block)
    expect(thread.join(limit)).to be_truthy, "still waiting after #{limit} seconds"
  ensure
    thread&.kill
  end

  it 'gives up waiting for the answer after read_timeout and keeps the record' do
    dev = device(sync: true, read_timeout: 0.3)
    expect_to_return { dev.write('{}') }

    expect(error_log.string).to include('Net::ReadTimeout')
    expect(pending_count(dev)).to eq(1)
  end

  it 'gives up sending after write_timeout' do
    dev = device(sync: true, write_timeout: 0.3)
    expect_to_return { dev.write('x' * (8 * 1024 * 1024)) }

    expect(error_log.string).to include('Net::WriteTimeout')
    expect(pending_count(dev)).to eq(1)
  end

  it 'gives up a TLS handshake after connect_timeout' do
    dev = device(url: "https://#{address}/", sync: true, connect_timeout: 0.3)
    expect_to_return { dev.write('{}') }

    expect(error_log.string).to include('Net::OpenTimeout')
    expect(pending_count(dev)).to eq(1)
  end

  { 'close' => :close, 'the flush at exit' => :buffer_finish_at_exit }.each do |name, method|
    it "does not hold up #{name} for longer" do
      dev = device(sync: false, buffer_flush_at_exit: true, read_timeout: 0.3)
      dev.write('{}')
      expect_to_return { dev.public_send(method) }

      expect(error_log.string).to include('Net::ReadTimeout')
    ensure
      LogStashLogger::Buffer::AT_EXIT_REGISTRY.delete(dev) if dev
    end
  end

  it 'sends the batch again after a timeout, also if the collector had received it' do
    dev = device(sync: true, read_timeout: 0.3)
    expect_to_return { dev.write('{"message":"slow"}') }
    collector = HTTPCollector.new(server: server) # answers from now on, beginning with the first request
    dev.flush(force: true)

    expect(Array.new(2) { collector.request&.messages }).to eq([['slow'], ['slow']])
    expect(pending_count(dev)).to eq(0)
  ensure
    collector&.close
  end

  describe 'the limits' do
    def limits(device)
      [device.connect_timeout, device.write_timeout, device.read_timeout]
    end

    it 'are 5 seconds by default' do
      expect(limits(device)).to eq([5, 5, 5])
    end

    it 'can be turned off with nil' do
      expect(limits(device(connect_timeout: nil, write_timeout: nil, read_timeout: nil))).to eq([nil, nil, nil])
    end

    it 'can be Strings, such as values from ENV' do
      expect(limits(device(connect_timeout: '1', write_timeout: '2.5', read_timeout: '30'))).to eq([1, 2.5, 30])
    end

    it 'can be set in the query of a URI, and are not sent to the collector' do
      dev = device(uri: "http://#{address}/in?connect_timeout=1&token=a&write_timeout=2.5&read_timeout=30")
      expect(limits(dev)).to eq([1, 2.5, 30])
      expect(dev.instance_variable_get(:@url).to_s).to eq("http://#{address}/in?token=a")
    end

    %i[connect_timeout write_timeout read_timeout].each do |name|
      it "must be positive numbers (#{name})" do
        [0, -1, '', 'soon'].each do |value|
          expect { device(name => value) }.to raise_error(ArgumentError, /#{name} must be a positive number of seconds/)
        end
      end
    end
  end
end
