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
    @cert, @key = TLSHelper.self_signed(dns: ['localhost'], ips: [])
    @cert_file = TLSHelper.cert_file(@cert)
  end

  after(:all) { @cert_file.close! }

  let(:received) { Queue.new }
  let(:server) do
    tcp = TCPServer.new('127.0.0.1', 0)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = @cert
    ctx.key = @key
    OpenSSL::SSL::SSLServer.new(tcp, ctx)
  end
  let(:port) { server.to_io.addr[1] }

  before do
    srv = server
    @server_thread = Thread.new do
      loop do
        begin
          serve(srv.accept)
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
    expect { push(host: 'localhost', ssl_enable: true) }.to raise_error(/certificate/)
    expect(received).to be_empty
  end

  it 'delivers when the certificate is trusted through ssl_params' do
    expect(push(host: 'localhost', ssl_enable: true, ssl_params: { ca_file: @cert_file.path }))
      .to eq(%w[rpush logstash hello])
  end

  it 'refuses a certificate whose name does not match the host' do
    expect { push(host: '127.0.0.1', ssl_enable: true, ssl_params: { ca_file: @cert_file.path }) }
      .to raise_error(/certificate|hostname/)
    expect(received).to be_empty
  end

  context 'with a rediss:// URI' do
    let(:uri) { "rediss://user:made%2Dup@localhost:#{port}" }

    it 'delivers when the certificate is trusted through ssl_params' do
      expect(push(uri: "#{uri}?timeout=5&ssl=false&ssl_enable=false", ssl_params: { ca_file: @cert_file.path }))
        .to eq(%w[rpush logstash hello])
    end

    it 'refuses a self-signed certificate' do
      expect { push(uri: uri) }.to raise_error(/certificate/)
      expect(received).to be_empty
    end

    it 'refuses a certificate whose name does not match the host' do
      expect { push(uri: "rediss://127.0.0.1:#{port}", ssl_params: { ca_file: @cert_file.path }) }
        .to raise_error(/certificate|hostname/)
      expect(received).to be_empty
    end
  end
end
