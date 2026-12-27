require 'logstash-logger'
require 'io/wait'
require 'json'
require 'socket'
require_relative '../support/tls_helper'

# Real sockets on the IPv6 loopback address, ::1
describe LogStashLogger::Device, 'IPv6 hosts' do
  before(:all) do
    TCPServer.new('::1', 0).close
  rescue SystemCallError, SocketError
    skip 'this machine has no IPv6 loopback address'
  end

  let(:error_log) { StringIO.new }
  let(:options) do
    { sync: true, buffer_max_interval: 3600, buffer_flush_at_exit: false, error_logger: ::Logger.new(error_log) }
  end

  def message(record)
    JSON.parse(record)['message']
  end

  describe 'TCP' do
    let(:server) { TCPServer.new('::1', 0) }
    let(:port) { server.addr[1] }

    after { server.close }

    def received
      expect(server.wait_readable(2)).to be_truthy, error_log.string
      message(server.accept.gets)
    end

    it 'connects to the address in a URI' do
      LogStashLogger.new(**options, uri: "tcp://[::1]:#{port}").info('from a URI')
      expect(received).to eq('from a URI')
    end

    it 'connects to the address in the host option' do
      LogStashLogger.new(**options, type: :tcp, host: '::1', port: port).info('from an option')
      expect(received).to eq('from an option')
    end

    context 'with TLS' do
      let(:addresses) { ['::1'] }
      let(:certificate) { TLSHelper.self_signed(common_name: 'collector', dns: [], ips: addresses) }
      let(:certificate_file) { TLSHelper.cert_file(certificate.first) }

      after { certificate_file.close! }

      def log_over_tls
        context = OpenSSL::SSL::SSLContext.new
        context.cert, context.key = certificate
        tls_server = OpenSSL::SSL::SSLServer.new(server, context)
        port
        collector = Thread.new do
          tls_server.accept.gets
        rescue OpenSSL::SSL::SSLError, SystemCallError
          nil
        end
        LogStashLogger.new(**options, uri: "tcp://[::1]:#{port}", ssl_certificate: certificate_file.path).info('over TLS')
        collector.join(5)&.value
      ensure
        collector&.kill
      end

      # Older versions of jruby-openssl do not recognize the address
      it 'accepts a certificate for the address',
         if: RUBY_ENGINE != 'jruby' || Gem::Version.new(JOpenSSL::VERSION) >= Gem::Version.new('0.19.0') do
        record = log_over_tls
        expect(record).not_to be_nil, error_log.string
        expect(message(record)).to eq('over TLS')
      end

      context 'when the certificate is for another address' do
        let(:addresses) { ['::2'] }

        it 'sends nothing' do
          expect(log_over_tls).to be_nil
          expect(error_log.string).to match(/SSLError/)
        end
      end
    end
  end

  describe 'UDP' do
    def collector(family, address)
      socket = UDPSocket.new(family)
      socket.bind(address, 0)
      yield socket, socket.addr[1]
    ensure
      socket&.close
    end

    def expect_records(socket, *expected)
      received = expected.map do
        expect(socket.wait_readable(2)).to be_truthy, error_log.string
        message(socket.recvfrom(9000).first)
      end
      expect(received).to eq(expected)
    end

    it 'reaches the address in a URI' do
      collector(Socket::AF_INET6, '::1') do |socket, port|
        LogStashLogger.new(**options, uri: "udp://[::1]:#{port}").info('from a URI')
        expect_records(socket, 'from a URI')
      end
    end

    it 'reaches the address in the host option, also after a reconnect' do
      collector(Socket::AF_INET6, '::1') do |socket, port|
        logger = LogStashLogger.new(**options, type: :udp, host: '::1', port: port)
        logger.info('first')
        logger.device.reconnect
        logger.info('second')
        expect_records(socket, 'first', 'second')
      end
    end

    it 'uses IPv4 for a name that has both kinds of address, and looks it up once per connection' do
      collector(Socket::AF_INET, '127.0.0.1') do |socket, port|
        # Each socket looks the name up when it connects
        expect(UDPSocket).to receive(:new).once.and_call_original
        logger = LogStashLogger.new(**options, type: :udp, host: 'localhost', port: port)
        3.times { |i| logger.info("record #{i}") }
        expect_records(socket, 'record 0', 'record 1', 'record 2')
      end
    end

    # Otherwise a short DNS failure could move a logger to an IPv6 address
    # where nothing listens, and UDP would not notice
    it 'does not try IPv6 when the IPv4 lookup failed only for now', if: defined?(Socket::EAI_AGAIN) do
      failure = Socket::ResolutionError.new('try again')
      allow(failure).to receive(:error_code).and_return(Socket::EAI_AGAIN)
      allow_any_instance_of(UDPSocket).to receive(:connect).and_raise(failure)
      expect(UDPSocket).to receive(:new).once.and_call_original
      device = described_class.new(**options, type: :udp, host: 'collector.invalid', port: 5228)
      expect { device.connect }.to raise_error(failure)
    end

    it 'reports a name that has no address at all' do
      device = described_class.new(**options, type: :udp, host: 'collector.invalid', port: 5228)
      expect { device.connect }.to raise_error(SocketError)
      expect(device).not_to be_connected
    end
  end

  # These only check that the client connects to the address
  { 'Redis' => 'redis://[::1]:%d', 'Kafka' => 'kafka://[::1]:%d/logs' }.each do |name, uri|
    it "#{name} connects to the address in a URI" do
      server = TCPServer.new('::1', 0)
      connected = Thread.new { server.accept.close }
      LogStashLogger.new(**options, uri: format(uri, server.addr[1])).info('x')
      expect(connected.join(2)).to be_truthy, error_log.string
    ensure
      connected&.kill
      server&.close
    end
  end

  it 'Kafka connects to the address in the host option' do
    device = described_class.new(**options, type: :kafka, host: '::1', port: 9092, topic: 'logs')
    expect(device.brokers).to eq(['[::1]:9092'])
  end
end
