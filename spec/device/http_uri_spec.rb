require 'logstash-logger'
require 'logger'
require_relative '../support/http_collector'

describe LogStashLogger::Device::HTTP, 'configured by a URI' do
  let(:collector) { HTTPCollector.new }
  let(:base) { "http://127.0.0.1:#{collector.port}" }

  after { collector.close }

  def logger(**opts)
    LogStashLogger.new({ sync: true, buffer_flush_at_exit: false, error_logger: ::Logger.new(IO::NULL) }.merge(opts))
  end

  def buffer_config(logger)
    logger.device.instance_variable_get(:@buffer_config)
  end

  it 'delivers records to the host, port and path of the URI' do
    logger(uri: "#{base}/ingest/logs").info('hello')

    request = collector.request
    expect(request.messages).to eq(['hello'])
    expect(request.target).to eq('/ingest/logs')
    expect(request.headers['host']).to eq("127.0.0.1:#{collector.port}")
  end

  describe 'the request' do
    def ipv6_server
      TCPServer.new('::1', 0)
    rescue SystemCallError, SocketError
      skip 'no IPv6 on this machine'
    end

    it 'is sent to an IPv6 address' do
      ipv6 = HTTPCollector.new(server: ipv6_server)
      logger(uri: "http://[::1]:#{ipv6.port}/in?token=a").info('hello')

      request = ipv6.request
      expect(request&.messages).to eq(['hello'])
      expect(request.target).to eq('/in?token=a')
      expect(request.headers['host']).to eq("[::1]:#{ipv6.port}")
    ensure
      ipv6&.close
    end

    it 'has the host name in the Host header' do
      logger(uri: "http://localhost:#{collector.port}/in").info('hello')
      expect(collector.request.headers['host']).to eq("localhost:#{collector.port}")
    end

    { '' => '/', '?token=a' => '/?token=a', '/' => '/' }.each do |path, target|
      it "goes to #{target} for a URL that ends with #{path.inspect} after the port" do
        logger(uri: "#{base}#{path}").info('hello')
        expect(collector.request.target).to eq(target)
      end
    end
  end

  it 'uses the default ports' do
    urls = %w[http://logs.example.com/a https://logs.example.com/a].map do |uri|
      LogStashLogger::Device.new(uri: uri, buffer_flush_at_exit: false).instance_variable_get(:@url)
    end
    expect(urls.map(&:port)).to eq([80, 443])
  end

  describe 'query parameters' do
    it 'sends the ones that are not logger options to the collector, unchanged' do
      query = 'token=a%2Fb+c%20d&tag=x&tag=y&flag&&empty=&'
      logger(uri: "#{base}/in?#{query}").info('hello')
      expect(collector.request.target).to eq("/in?#{query}")
    end

    it 'reads logger options and leaves them out of the request' do
      log = logger(uri: "#{base}/in?buffer_max_items=75&token=made-up&format=ndjson&buffer_max_interval=0.5")
      log.info('hello')

      expect(buffer_config(log)).to include(max_items: 75, max_interval: 0.5)
      request = collector.request
      expect(request.target).to eq('/in?token=made-up')
      expect(request.headers['content-type']).to eq('application/x-ndjson')
      expect(request.body).to start_with('{').and end_with("}\n")
    end

    it 'leaves no empty query behind when all of them are logger options' do
      logger(uri: "#{base}/in?buffer_max_items=75").info('hello')
      expect(collector.request.target).to eq('/in')
    end

    it 'sends names that could redirect or break the output to the collector' do
      query = 'type=udp&host=192.0.2.1&port=1&path=/x&url=http://192.0.2.1&uri=y&outputs=z&headers=h&error_logger=e&buffer_logger=b&formatter=f'
      logger(uri: "#{base}/in?#{query}").info('hello')
      expect(collector.request.target).to eq("/in?#{query}")
    end

    it 'lets a logger option in the query win over the same option next to it' do
      expect(buffer_config(logger(uri: "#{base}?buffer_max_items=75", buffer_max_items: 10))).to include(max_items: 75)
    end

    it 'rejects a format it does not know' do
      expect { logger(uri: "#{base}?format=xml") }.to raise_error(ArgumentError, /Unknown HTTP body format: :xml/)
    end
  end

  describe 'a user and password' do
    it 'are not sent, as with url' do
      uri = "http://user:made-up@127.0.0.1:#{collector.port}/in"
      logger(uri: uri).info('from uri')
      logger(type: :http, url: uri).info('from url')

      from_uri, from_url = collector.request, collector.request
      expect([from_uri, from_url].map { |r| r.messages.first }).to eq(['from uri', 'from url'])
      expect(from_uri.headers.except('content-length')).to eq(from_url.headers.except('content-length'))
      expect(from_uri.headers).not_to include('authorization')
    end

    it 'are not repeated in an error about the URI' do
      ['http://user:made up@localhost', 'https://user:made/up@localhost', 'https://localhost?token=made%up'].each do |uri|
        expect { logger(uri: uri) }.to raise_error(URI::InvalidURIError) { |e|
          expect(e.message).to start_with('uri is not a valid URI')
          expect(e.cause).to be_nil
        }
      end
    end

    it 'are not repeated when a request fails' do
      closed_port = TCPServer.open('127.0.0.1', 0) { |s| s.addr[1] }
      device = logger(uri: "http://user:made-up@127.0.0.1:#{closed_port}/in?token=made-up").device
      expect { device.write_batch(['{}']) }.to raise_error(Errno::ECONNREFUSED) { |e|
        expect(e.full_message).not_to include('made-up')
      }
    end
  end

  it 'sends records to the URI, not to url, when both are given' do
    other = HTTPCollector.new
    logger(type: :http, url: "http://127.0.0.1:#{other.port}/other", uri: "#{base}/in").info('hello')

    expect(collector.request.target).to eq('/in')
    expect(other.request(timeout: 0.2)).to be_nil
  ensure
    other&.close
  end

  it 'leaves url on its own alone, including logger options in its query' do
    log = logger(type: :http, url: "#{base}/in?buffer_max_items=75&token=a")
    log.info('hello')

    expect(buffer_config(log)).to include(max_items: 50)
    expect(collector.request.target).to eq('/in?buffer_max_items=75&token=a')
  end

  it 'does not change the options hash' do
    opts = { uri: "#{base}/in?token=a&buffer_max_items=75", buffer_flush_at_exit: false }.freeze
    expect { LogStashLogger.new(opts).close }.not_to change { opts.transform_values(&:dup) }
  end

  %i[multi_delegator balancer multi_logger].each do |type|
    it "delivers records from an output of a #{type}" do
      logger(type: type, outputs: [{ uri: "#{base}/in?token=a&buffer_max_items=75" }]).info('hello')

      request = collector.request
      expect(request.messages).to eq(['hello'])
      expect(request.target).to eq('/in?token=a')
    end
  end

  describe 'https' do
    before(:all) do
      @cert, @key = TLSHelper.self_signed(dns: ['localhost'], ips: ['127.0.0.1'])
      @cert_file = TLSHelper.cert_file(@cert)
    end

    after(:all) { @cert_file.close! }

    let(:collector) { HTTPCollector.new(cert: @cert, key: @key) }
    let(:base) { "https://127.0.0.1:#{collector.port}" }

    # Net::HTTP trusts the certificates in this store, by default the system's
    def trust_certificate
      store = OpenSSL::X509::Store.new
      store.add_cert(@cert)
      stub_const('OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE', store)
    end

    it 'delivers records over TLS' do
      trust_certificate
      logger(uri: "#{base}/in?token=a").info('hello')

      request = collector.request
      expect(request.messages).to eq(['hello'])
      expect(request.target).to eq('/in?token=a')
    end

    it 'refuses a certificate that is not trusted' do
      expect { logger(uri: "#{base}/in").device.write_batch(['{}']) }.to raise_error(OpenSSL::SSL::SSLError)
      expect(collector.request(timeout: 0.2)).to be_nil
    end

    it 'stays on whatever the query and the other options say' do
      query = 'type=http&url=http://192.0.2.1&scheme=http&ssl=false&ssl_enable=false&use_ssl=false&port=80'
      trust_certificate
      logger(uri: "#{base}/in?#{query}", type: :udp, url: 'http://127.0.0.1:1', ssl_enable: false, ssl: false).info('hello')

      request = collector.request
      expect(request.messages).to eq(['hello'])
      expect(request.target).to eq("/in?#{query}")
    end
  end
end
