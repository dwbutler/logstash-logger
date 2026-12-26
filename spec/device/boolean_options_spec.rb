require 'logstash-logger'

describe LogStashLogger::Device, 'on/off options' do
  outputs = {
    udp: { port: 5228 },
    tcp: { port: 5228 },
    unix: { path: '/tmp/logstash' },
    redis: {},
    http: { url: 'http://localhost' },
    kafka: { brokers: 'localhost:9092', topic: 'logstash' },
    kinesis: {},
    firehose: {},
  }

  # The name each option has in the buffer's configuration
  options = {
    sync: :autoflush,
    buffer_flush_at_exit: :flush_at_exit,
    drop_messages_on_flush_error: :drop_messages_on_flush_error,
    drop_messages_on_full_buffer: :drop_messages_on_full_buffer,
  }

  def buffer_config(opts)
    device = described_class.new({ buffer_flush_at_exit: false }.merge(opts))
    device.close
    device = device.devices.first if device.respond_to?(:devices)
    device.instance_variable_get(:@buffer_config)
  end

  outputs.each do |type, required|
    it "reads the String \"false\" as false on the #{type} output" do
      strings = options.transform_values { 'false' }
      expect(buffer_config({ type: type }.merge(required, strings))).to include(options.to_h { |_, name| [name, false] })
    end
  end

  options.each do |option, name|
    { 'FALSE' => false, ' false ' => false, 'true' => true, '0' => true, '' => true }.each do |value, expected|
      it "reads #{value.inspect} as #{expected} for #{option}" do
        expect(buffer_config(type: :udp, port: 5228, option => value)[name]).to be(expected)
      end
    end

    [true, false, nil, 0, :false].each do |value|
      it "leaves #{value.inspect} as it is for #{option}" do
        expect(buffer_config(type: :udp, port: 5228, option => value)[name]).to be(value)
      end
    end

    %w[udp://localhost:5228 http://localhost:8080/in].each do |uri|
      it "reads #{option}=false in the query of #{uri}" do
        expect(buffer_config(uri: "#{uri}?#{option}=false")[name]).to be(false)
      end
    end
  end

  %i[multi_delegator balancer].each do |type|
    it "reads a String given at the top level of a #{type}" do
      expect(buffer_config(type: type, sync: 'false', outputs: [{ type: :udp, port: 5228 }])).to include(autoflush: false)
    end
  end

  it "reads a String for sync on the file output" do
    Tempfile.create('sync') do |file|
      { 'false' => false, 'true' => true }.each do |value, expected|
        device = described_class.new(uri: "file://#{file.path}?sync=#{value}")
        expect(device.io.sync).to be(expected)
        device.close
      end
    end
  end

  it "reads a String for sync on the io output" do
    File.open(File::NULL, 'w') do |io|
      io.sync = true
      described_class.new(type: :io, io: io, sync: 'false')
      expect(io.sync).to be(false)
    end
  end
end
