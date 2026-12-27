require 'logstash-logger'
require 'logger'
require 'redis'
require 'socket'
require_relative '../support/tls_helper'

# Real TLS handshakes against a loopback server that presents a throwaway
# self-signed certificate and answers just enough of the Redis protocol for
# the client to push a record. Nothing leaves 127.0.0.1.
describe LogStashLogger::Device::Redis, 'TLS verification against a real server' do
  before(:all) do
    @cert, @key = TLSHelper.self_signed(dns: [], ips: ['127.0.0.1'])
    @cert_file = TLSHelper.cert_file(@cert)
    @other_cert, @other_key = TLSHelper.self_signed(common_name: 'other.example', dns: ['other.example'], ips: [])
    @other_cert_file = TLSHelper.cert_file(@other_cert)
  end

  after(:all) { [@cert_file, @other_cert_file].each(&:close!) }

  let(:received) { Queue.new }
  let(:certificate) { [@cert, @key] }
  let(:server) do
    tcp = TCPServer.new('127.0.0.1', 0)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert, ctx.key = certificate
    OpenSSL::SSL::SSLServer.new(tcp, ctx)
  end
  let(:port) { server.to_io.addr[1] }

  before do
    srv = server
    @server_thread = Thread.new do
      loop do
        begin
          # Older clients leave a rejected connection open and then open another
          Thread.new(srv.accept) { |client| serve(client) }
        rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
          # A rejected handshake is expected in several examples
          break if srv.to_io.closed?
        end
      end
    end
  end

  after do
    server.close rescue nil
    @server_thread.kill
    @server_thread.join(1)
  end

  def serve(client)
    while (header = client.gets)
      command = Array.new(header[1..-1].to_i) { client.read(client.gets[1..-1].to_i + 2).chomp }
      case command.first.downcase
      when 'hello'
        client.write("%1\r\n+proto\r\n:3\r\n")
      when 'rpush'
        received << command
        client.write(":1\r\n")
      else
        client.write("+OK\r\n")
      end
    end
  rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
    # The client hung up
  ensure
    client.close
  end

  def push(**opts)
    device = LogStashLogger::Device.new(
      { type: :redis, port: port, buffer_flush_at_exit: false, reconnect_attempts: 0,
        error_logger: ::Logger.new(IO::NULL) }.merge(opts)
    )
    device.write_one('hello')
    received.pop(timeout: 5)
  ensure
    device.close! rescue nil
  end

  it 'refuses a self-signed certificate when only ssl_enable is set' do
    expect { push(host: '127.0.0.1', ssl_enable: true) }.to raise_error(/certificate/)
    expect(received).to be_empty
  end

  it 'delivers when the certificate is trusted through ssl_params' do
    expect(push(host: '127.0.0.1', ssl_enable: true, ssl_params: { ca_file: @cert_file.path }))
      .to eq(%w[rpush logstash hello])
  end

  {
    'ssl: true as well' => { ssl: true },
    'empty ssl_params' => { ssl_params: {} },
    'ssl_params: nil' => { ssl_params: nil },
    'ssl_params without verify_mode' => { ssl_params: { verify_hostname: true } }
  }.each do |description, opts|
    it "refuses a self-signed certificate with ssl_enable and #{description}" do
      expect { push(host: '127.0.0.1', ssl_enable: true, **opts) }.to raise_error(/certificate/)
      expect(received).to be_empty
    end
  end

  %w[redis rediss].each do |scheme|
    it "refuses a self-signed certificate with ssl_enable and a #{scheme}:// url" do
      expect { push(url: "#{scheme}://127.0.0.1:#{port}", port: nil, ssl_enable: true) }.to raise_error(/certificate/)
      expect(received).to be_empty
    end
  end

  it 'refuses a self-signed certificate with ssl_enable in a URI' do
    expect { push(uri: "redis://127.0.0.1:#{port}?ssl_enable=true") }.to raise_error(/certificate/)
    expect(received).to be_empty
  end

  it 'refuses a self-signed certificate with ssl=true in a URI' do
    expect { push(uri: "redis://127.0.0.1:#{port}?ssl=true") }.to raise_error(/certificate/)
    expect(received).to be_empty
  end

  it 'keeps a verify_mode set by the user' do
    expect(push(host: '127.0.0.1', ssl_enable: true, ssl_params: { verify_mode: OpenSSL::SSL::VERIFY_NONE }))
      .to eq(%w[rpush logstash hello])
  end

  context 'when the name in the certificate does not match the host' do
    let(:certificate) { [@other_cert, @other_key] }

    it 'refuses a trusted certificate' do
      expect { push(host: '127.0.0.1', ssl_enable: true, ssl_params: { ca_file: @other_cert_file.path }) }
        .to raise_error(/certificate|hostname/)
      expect(received).to be_empty
    end

    it 'refuses a trusted certificate with a rediss:// URI' do
      expect { push(uri: "rediss://127.0.0.1:#{port}", ssl_params: { ca_file: @other_cert_file.path }) }
        .to raise_error(/certificate|hostname/)
      expect(received).to be_empty
    end
  end

  context 'with a rediss:// URI' do
    let(:uri) { "rediss://user:made%2Dup@127.0.0.1:#{port}" }

    it 'delivers when the certificate is trusted through ssl_params' do
      expect(push(uri: "#{uri}?timeout=5&ssl=false&ssl_enable=false", ssl_params: { ca_file: @cert_file.path }))
        .to eq(%w[rpush logstash hello])
    end

    it 'refuses a self-signed certificate' do
      expect { push(uri: uri) }.to raise_error(/certificate/)
      expect(received).to be_empty
    end
  end
end
