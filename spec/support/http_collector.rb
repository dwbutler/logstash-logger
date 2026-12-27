require 'socket'
require 'json'
require_relative 'tls_helper'

# A loopback HTTP server that accepts every request and records what arrived.
# Nothing leaves 127.0.0.1.
class HTTPCollector
  Request = Struct.new(:target, :headers, :body) do
    def messages
      JSON.parse(body).map { |event| event['message'] }
    end
  end

  attr_reader :port

  # Give a certificate and its key to serve HTTPS, or a server that already listens
  def initialize(cert: nil, key: nil, server: TCPServer.new('127.0.0.1', 0))
    @tcp = server
    @port = @tcp.addr[1]
    @requests = Queue.new
    @server = cert ? tls_server(cert, key) : @tcp
    @thread = Thread.new { serve }
  end

  # The next request, or nil if none arrives in time
  def request(timeout: 5)
    @requests.pop(timeout: timeout)
  end

  def close
    @thread.kill
    @thread.join(1)
    @tcp.close
  end

  private

  def tls_server(cert, key)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    OpenSSL::SSL::SSLServer.new(@tcp, context)
  end

  def serve
    loop do
      client = @server.accept
      record(client)
    rescue OpenSSL::SSL::SSLError, SystemCallError, IOError
      # A client that refuses the certificate or speaks plain HTTP
      next
    ensure
      client&.close
    end
  end

  def record(client)
    return unless (line = client.gets)
    headers = {}
    while (header = client.gets) && header != "\r\n"
      name, value = header.chomp.split(': ', 2)
      headers[name.downcase] = value
    end
    body = client.read(headers['content-length'].to_i)
    client.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    @requests << Request.new(line.split[1], headers, body)
  end
end
