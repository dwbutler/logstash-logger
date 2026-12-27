require 'logstash-logger'
require_relative '../support/http_connection'

describe LogStashLogger::Device::HTTP do
  include_context 'device'

  it "Post event to HTTP" do
    expect(http_connection).to receive(:post).and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
    http_device.write('test')
  end

  describe "body format" do
    let(:url) { 'http://localhost' }
    let(:messages) { ["{\"a\":1}\n", "{\"b\":2}"] }

    it "sends a JSON array by default" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true)
      expect(http_connection).to receive(:post)
        .with(URI(url), "[{\"a\":1}\n,{\"b\":2}]", anything)
        .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
      device.write_batch(messages)
    end

    it "sends a JSON array with format: :json_array" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true, format: :json_array)
      expect(http_connection).to receive(:post)
        .with(URI(url), "[{\"a\":1}\n,{\"b\":2}]", anything)
        .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
      device.write_batch(messages)
    end

    it "sends newline-delimited JSON with format: :ndjson" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true, format: :ndjson)
      expect(http_connection).to receive(:post)
        .with(URI(url), "{\"a\":1}\n{\"b\":2}\n", anything)
        .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
      device.write_batch(messages)
    end

    it "accepts the format as a string" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true, format: "ndjson")
      expect(http_connection).to receive(:post)
        .with(URI(url), "{\"a\":1}\n{\"b\":2}\n", anything)
        .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
      device.write_batch(messages)
    end

    it "raises an error for an unknown format" do
      expect {
        LogStashLogger::Device.new(type: :http, url: url, sync: true, format: :xml)
      }.to raise_error(ArgumentError, /Unknown HTTP body format: :xml/)
    end
  end

  describe "content type" do
    let(:url) { 'http://localhost' }

    def expect_content_type(type)
      expect(http_connection).to receive(:post)
        .with(anything, anything, {"Content-Type" => type})
        .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
    end

    it "is application/json by default" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true)
      expect_content_type("application/json")
      device.write_batch(["{}"])
    end

    it "is application/x-ndjson for format: :ndjson" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true, format: :ndjson)
      expect_content_type("application/x-ndjson")
      device.write_batch(["{}"])
    end

    it "can be overridden with content_type" do
      device = LogStashLogger::Device.new(type: :http, url: url, sync: true, format: :ndjson, content_type: "application/json")
      expect_content_type("application/json")
      device.write_batch(["{}"])
    end
  end

  it "sends custom headers along with the Content-Type" do
    device = LogStashLogger::Device.new(type: :http, url: 'http://localhost', sync: true, headers: { "Authorization" => "Bearer secret" })
    expect(http_connection).to receive(:post)
      .with(anything, anything, { "Content-Type" => "application/json", "Authorization" => "Bearer secret" })
      .and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
    device.write_batch(["{}"])
  end

  it "does not raise on a successful response" do
    allow(http_connection).to receive(:post).and_return(Net::HTTPOK.new('1.1', '200', 'OK'))
    expect { http_device.write_batch(['test']) }.not_to raise_error
  end

  it "raises on an error response" do
    allow(http_connection).to receive(:post).and_return(Net::HTTPInternalServerError.new('1.1', '500', 'Internal Server Error'))
    expect { http_device.write_batch(['test']) }.to raise_error(RuntimeError, "HTTP log upload failed: 500 Internal Server Error")
  end

  it "raises on a client error response" do
    allow(http_connection).to receive(:post).and_return(Net::HTTPUnauthorized.new('1.1', '401', 'Unauthorized'))
    expect { http_device.write_batch(['test']) }.to raise_error(RuntimeError, /401 Unauthorized/)
  end
end

describe LogStashLogger::Device::HTTP, 'errors reported to error_logger' do
  let(:error_log) { StringIO.new }
  let(:closed_port) { TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] } }

  def errors
    error_log.string.lines.grep(/ERROR/)
  end

  def device(**opts)
    LogStashLogger::Device.new({ type: :http, url: 'http://localhost', buffer_max_interval: 3600,
                                 buffer_flush_at_exit: false, error_logger: ::Logger.new(error_log) }.merge(opts))
  end

  it 'reports a refused connection once per failed attempt and keeps the records' do
    dev = device(url: "http://127.0.0.1:#{closed_port}/")
    dev.write('a')
    dev.write('b')

    2.times do |n|
      dev.buffer_flush(force: true)
      expect(errors.size).to eq(n + 1)
    end
    expect(errors).to all(include('[LogStashLogger::Device::HTTP] Errno::ECONNREFUSED - '))
    expect(dev.instance_variable_get(:@buffer_state)[:pending_count]).to eq(2)
  end

  [SocketError.new('unknown host'), Net::OpenTimeout.new('too slow'), OpenSSL::SSL::SSLError.new('untrusted')].each do |error|
    it "reports and raises #{error.class}" do
      allow(http_connection).to receive(:post).and_raise(error)
      expect { device.write_batch(['{}']) }.to raise_error(error)
      expect(errors).to match([include("#{error.class} - #{error.message}")])
    end
  end

  it 'reports an error status once' do
    allow(http_connection).to receive(:post).and_return(Net::HTTPServiceUnavailable.new('1.1', '503', 'Unavailable'))
    expect { device.write_batch(['{}']) }.to raise_error(RuntimeError)
    expect(errors).to match([include('RuntimeError - HTTP log upload failed: 503 Unavailable')])
  end

  it 'reports a connection error once while sending the records of a rejected batch one at a time' do
    responses = [Net::HTTPBadRequest.new('1.1', '400', 'Bad Request'), Errno::ECONNRESET.new]
    allow(http_connection).to receive(:post) { responses.shift.then { |r| r.is_a?(Exception) ? raise(r) : r } }
    expect { device.write_batch(['a', 'b']) }.to raise_error(Errno::ECONNRESET)
    expect(errors).to match([include('Errno::ECONNRESET')])
  end
end

describe LogStashLogger::Device::HTTP, 'with an invalid url' do
  def device(**opts)
    LogStashLogger::Device.new({ type: :http, url: 'http://localhost', buffer_flush_at_exit: false }.merge(opts))
  end

  ['http://user:made up@localhost', 'https://user:made/up@localhost', 'http://user:made-up@localhost:port',
   "http://user:m\u00E1de@localhost", 'mailto:made-up'].each do |url|
    it "does not repeat #{url.inspect} in the error" do
      expect { device(url: url) }.to raise_error(URI::InvalidURIError) { |e|
        expect(e.message).to start_with('url is not a valid URL')
        expect(e.cause).to be_nil
      }
    end
  end

  it 'still raises an ArgumentError for a missing url' do
    expect { device(url: nil) }.to raise_error(ArgumentError, /expected URI object or URI string/)
  end
end

describe LogStashLogger::Device::HTTP, 'records the collector rejects' do
  let(:url) { 'http://localhost' }
  let(:error_log) { StringIO.new }
  let(:sent) { [] }
  let(:small) { (1..5).map { |i| %({"n":#{i}}) } }

  def device(**opts)
    LogStashLogger::Device.new({ type: :http, url: url, sync: false, buffer_max_interval: 3600,
                                 buffer_flush_at_exit: false, error_logger: ::Logger.new(error_log) }.merge(opts))
  end

  # Stubs the HTTP endpoint: any request containing a "BAD" record gets the
  # given error status, and every other request succeeds and is recorded.
  def stub_endpoint_rejecting_bad_records(status:, message:)
    allow(http_connection).to receive(:post) do |_url, body, _headers|
      if body.include?('BAD')
        klass = Net::HTTPResponse::CODE_TO_OBJ[status]
        klass.new('1.1', status, message)
      else
        sent << body
        Net::HTTPOK.new('1.1', '200', 'OK')
      end
    end
  end

  it 'delivers the other records and drops only the rejected one' do
    stub_endpoint_rejecting_bad_records(status: '413', message: 'Payload Too Large')
    device.write_batch(small + ['"BAD"'])
    expect(sent).to eq(small.map { |m| "[#{m}]" })
    expect(error_log.string).to include('dropping a record of 5 bytes that the collector rejected: HTTP 413')
  end

  it 'drops a rejected single-record batch without raising' do
    stub_endpoint_rejecting_bad_records(status: '400', message: 'Bad Request')
    expect { device.write_batch(['"BAD"']) }.not_to raise_error
    expect(error_log.string).to include('HTTP 400')
  end

  it 'clears a buffered batch instead of retrying the rejected record forever' do
    stub_endpoint_rejecting_bad_records(status: '422', message: 'Unprocessable Entity')
    dev = device
    small.each { |m| dev.write(m) }
    dev.write('"BAD"')
    dev.buffer_flush(force: true)
    expect(dev.instance_variable_get(:@buffer_state)[:pending_count]).to eq(0)
    expect(sent.size).to eq(small.size)
  end

  # Errors that do not depend on the records, so the batch is retried
  {
    '401' => 'Unauthorized',          # missing or wrong credentials
    '403' => 'Forbidden',             # credentials not allowed
    '404' => 'Not Found',             # wrong URL, or the collector is not deployed yet
    '429' => 'Too Many Requests',     # rate limited
    '500' => 'Internal Server Error', # collector error
    '503' => 'Service Unavailable',   # collector down or restarting
  }.each do |status, message|
    it "retries the whole batch on HTTP #{status} #{message}" do
      stub_endpoint_rejecting_bad_records(status: status, message: message)
      expect { device.write_batch(['"BAD"', 'ok']) }.to raise_error(RuntimeError, /HTTP log upload failed: #{status}/)
      expect(error_log.string).to include("HTTP log upload failed: #{status}")
    end
  end

  it 'raises if a record sent on its own hits a retryable error' do
    calls = 0
    allow(http_connection).to receive(:post) do
      calls += 1
      calls == 1 ? Net::HTTPRequestEntityTooLarge.new('1.1', '413', 'Too Large') : Net::HTTPServiceUnavailable.new('1.1', '503', 'Unavailable')
    end
    expect { device.write_batch(['a', 'b']) }.to raise_error(RuntimeError, /503/)
  end

  it 'sends records that are not Strings as text' do
    allow(http_connection).to receive(:post) { |_u, body, _h| sent << body; Net::HTTPOK.new('1.1', '200', 'OK') }
    device(format: :ndjson).write_batch([123, '{"a":1}'])
    expect(sent).to eq(["123\n{\"a\":1}\n"])
  end
end
