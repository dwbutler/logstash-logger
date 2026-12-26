require 'logstash-logger'

describe LogStashLogger::Device, '#inspect' do
  hidden = 'made-up'
  aws = { aws_access_key_id: hidden, aws_secret_access_key: hidden, aws_region: 'us-west-2', stream: 'logs' }
  outputs = {
    { type: :http, url: "https://user:#{hidden}@logs.example.com/#{hidden}?token=#{hidden}", headers: { 'Authorization' => hidden }, format: :ndjson } =>
      '#<LogStashLogger::Device::HTTP host="logs.example.com" format=:ndjson>',
    { type: :kafka, brokers: 'localhost:9092', topic: 'logs', ssl_ca_cert: hidden, ssl_client_cert: hidden, ssl_client_cert_key: hidden } =>
      '#<LogStashLogger::Device::Kafka topic="logs">',
    { type: :kinesis }.merge(aws) =>
      '#<LogStashLogger::Device::Kinesis stream="logs" aws_region="us-west-2">',
    { type: :firehose }.merge(aws) =>
      '#<LogStashLogger::Device::Firehose stream="logs" aws_region="us-west-2">',
    { type: :redis, password: hidden } =>
      '#<LogStashLogger::Device::Redis list="logstash">',
  }

  outputs.each do |options, expected|
    it "is short for the #{options[:type]} output" do
      expect(described_class.new(options.merge(buffer_flush_at_exit: false)).inspect).to eq(expected)
    end

    it "is short for the #{options[:type]} output inside a logger" do
      loggers = [LogStashLogger.new(options.merge(buffer_flush_at_exit: false))]
      %i[multi_delegator balancer multi_logger].each do |type|
        loggers << LogStashLogger.new(type: type, buffer_flush_at_exit: false, outputs: [options])
      end

      loggers.each do |logger|
        expect(logger.inspect).to include(expected)
        expect(logger.inspect).not_to include(hidden)
      end
    end
  end
end
