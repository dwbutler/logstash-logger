require 'json'
require 'openssl'
require 'redis'
require 'securerandom'
require 'socket'
require_relative '../../spec/support/tls_helper'
require_relative 'waiting'

module E2E
  # One record as it arrived. +event+ is nil when it is not valid JSON.
  # +connection+ names the connection it came in on, nil if unknown.
  Received = Struct.new(:event, :raw, :connection) do
    def self.parse(raw, connection)
      event = JSON.parse(raw)
      new(event.is_a?(Hash) ? event : nil, raw, connection)
    rescue JSON::ParserError
      new(nil, raw, connection)
    end

    def id
      event && event['e2e_id']
    end
  end

  # Every collector has the same methods:
  #   options   the config.logstash options that send records to it
  #   start     starts it, also again after stop, on the same port
  #   answer    TCP, TLS and HTTP: call after start(answering: false)
  #   stop      takes it down, like a collector that is restarted
  #   finish    call when no sender is left: takes in what is still on its way
  #   received  the records so far
  #   close     cleans up

  # Listeners that reserve ports, see free_port. Open until this process ends.
  CLAIMS = []

  # An even port below the range the system picks from for outgoing connections
  # (32768 and up on Linux, 49152 on macOS), so nothing takes it while a
  # collector is down, and a client cannot connect to itself. The odd port after
  # it stays taken, which keeps another run of these tests away as well.
  def self.free_port
    loop do
      port = rand(10_000..16_000) * 2
      claim = TCPServer.new('127.0.0.1', port + 1)
      TCPServer.new('127.0.0.1', port).close
      CLAIMS << claim
      return port
    rescue Errno::EADDRINUSE
      claim&.close
    end
  end

  # Newline-delimited JSON over TCP
  class TcpCollector
    # +reading+ false: accepts connections but reads nothing until finish.
    # +receive_buffer+: bytes the system may hold for a connection meanwhile.
    def initialize(_dir, reading: true, receive_buffer: nil)
      @port = E2E.free_port
      @receive_buffer = receive_buffer
      @may_read = Queue.new
      @may_read.close if reading
      @received = []
      @lock = Mutex.new
      @connections = 0
      @readers = {}
    end

    def options
      { type: 'tcp', host: '127.0.0.1', port: @port }
    end

    # +answering+ false: the system accepts connections, but nothing reads from
    # them or answers a TLS handshake until answer is called.
    def start(answering: true)
      @server = Socket.new(:INET, :STREAM)
      @server.setsockopt(:SOCKET, :REUSEADDR, true)
      @server.setsockopt(:SOCKET, :RCVBUF, @receive_buffer) if @receive_buffer
      @server.bind(Addrinfo.tcp('127.0.0.1', @port))
      @server.listen(128)
      answer if answering
    end

    def answer
      @wake, @waker = IO.pipe
      @acceptor = Thread.new { accept_connections }
    end

    def stop
      stop_accepting
      @readers.each_value { |socket| hang_up(socket) }
      join_readers
    end

    def finish
      stop_accepting
      @may_read.close
      join_readers
    end

    def received
      @lock.synchronize { @received.dup }
    end

    def close
      stop_accepting
      @readers.each { |thread, socket| thread.kill; socket.close }
    end

    private

    # Once woken, still takes the connections that are already waiting
    def accept_connections
      loop do
        ready, = IO.select([@server, @wake])
        loop do
          socket, = @server.accept_nonblock(exception: false)
          break if socket == :wait_readable
          @readers[read_in_thread(socket, "connection #{@connections += 1}")] = socket
        end
        break if ready.include?(@wake)
      end
    end

    def read_in_thread(socket, name)
      Thread.new do
        read(socket, name)
      rescue SystemCallError, IOError, OpenSSL::SSL::SSLError
        nil # the sender is gone; the comparison shows what that did
      ensure
        socket.close
      end
    end

    def read(socket, name)
      @may_read.pop # returns at once when closed
      # A record cut off before its newline counts as damaged
      while (line = socket.gets("\n"))
        add(line.end_with?("\n") ? Received.parse(line, name) : Received.new(nil, line, name))
      end
    end

    def add(*records)
      @lock.synchronize { @received.concat(records) }
    end

    def hang_up(socket)
      socket.shutdown
    rescue SystemCallError, IOError
      nil # already closed
    end

    def stop_accepting
      return unless @server
      answer unless @acceptor
      @waker.close
      @acceptor.join
      [@server, @wake].each(&:close)
      @acceptor = @server = nil
    end

    # The other end of each connection is closed or its process has ended, so
    # the operating system tells the collector at once
    def join_readers
      E2E.wait_until('the collector was told that every connection has ended', limit: 20) { @readers.keys.none?(&:alive?) }
      @readers.clear
    end
  end

  class TlsCollector < TcpCollector
    def initialize(dir, **)
      super
      certificate, key = TLSHelper.self_signed
      @certificate_file = File.join(dir, 'collector.crt')
      File.write(@certificate_file, certificate.to_pem)
      @context = OpenSSL::SSL::SSLContext.new
      @context.add_certificate(certificate, key)
    end

    def options
      super.merge(ssl_certificate: @certificate_file)
    end

    private

    def read(socket, name)
      super(OpenSSL::SSL::SSLSocket.new(socket, @context).tap(&:accept), name)
    end
  end

  # Like the Logstash HTTP input: JSON arrays, one request per connection
  class HttpCollector < TcpCollector
    def options
      { type: 'http', url: "http://127.0.0.1:#{@port}/" }
    end

    private

    def read(socket, name)
      head = socket.gets("\r\n\r\n") or return
      length = head[/^content-length: *(\d+)/i, 1].to_i
      body = socket.read(length)
      return unless body && body.bytesize == length # not answered, so sent again

      add(*parse(body, name))
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    end

    def parse(body, name)
      JSON.parse(body).map { |event| Received.new(event, event.to_json, name) }
    rescue JSON::ParserError
      [Received.new(nil, body, name)]
    end

    # Requests already accepted are answered: hanging up on one could make the
    # sender repeat records that did arrive
    def hang_up(_socket); end
  end

  # A redis-server of its own, with its own port, directory and password
  class RedisCollector
    def self.available?
      ENV['PATH'].split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, 'redis-server')) }
    end

    LIST = 'logstash'

    def initialize(dir)
      @dir = dir
      @port = E2E.free_port
      @password = SecureRandom.hex(16)
      @received = []
      @connection_of = {}
      File.write(File.join(dir, 'redis.conf'), <<~CONF, perm: 0o600)
        bind 127.0.0.1
        port #{@port}
        requirepass #{@password}
        dir "#{dir}"
        save ""
      CONF
    end

    def options
      { type: 'redis', host: '127.0.0.1', port: @port, password: @password, list: LIST }
    end

    def start
      @pid = Process.spawn('redis-server', File.join(@dir, 'redis.conf'),
        %i[out err] => [File.join(@dir, 'redis.log'), 'a'])
      @client = Redis.new(host: '127.0.0.1', port: @port, password: @password)
      E2E.wait_until('redis-server answers') { ping }
      @monitor = monitor
    end

    # Saves the list to disk, so it is there again after start
    def stop
      redis_command('SHUTDOWN SAVE').read
      Process.wait(@pid)
      @pid = nil
      @monitor.join
      @client.close
    end

    # Whatever was sent is in the list by now. MONITOR may lag behind.
    def finish
      E2E.wait_until('MONITOR has shown every record') { received.all? { |r| r.id.nil? || r.connection } }
    end

    def received
      @received.concat(@client.lrange(LIST, @received.size, -1).map { |raw| Received.parse(raw, nil) }) if @pid
      @received.each { |record| record.connection ||= @connection_of[record.id] }
      @received.dup
    end

    def close
      return unless @pid
      Process.kill(:KILL, @pid)
      Process.wait(@pid)
      @pid = nil
    end

    private

    def ping
      @client.ping
    rescue Redis::BaseError
      raise Failure, "redis-server did not start:\n#{File.read(File.join(@dir, 'redis.log'))}" if Process.wait(@pid, Process::WNOHANG)
      false
    end

    # A list does not say who pushed a record, but MONITOR shows each command
    # with the address of its client.
    def monitor
      socket = redis_command('MONITOR')
      2.times { socket.gets } # the replies to AUTH and MONITOR
      Thread.new do
        while (line = socket.gets)
          client = line[/\[\d+ ([\d.:]+)\]/, 1]
          line.scan(/e2e_id\\":\\"([\w-]+)/) { |(id)| @connection_of[id] ||= "connection from #{client}" }
        end
      rescue SystemCallError
        nil # redis-server is gone
      end
    end

    def redis_command(command)
      TCPSocket.new('127.0.0.1', @port).tap { |socket| socket.write("AUTH #{@password}\r\n#{command}\r\n") }
    end
  end

  # The file of a file output, read when the app has stopped
  class FileCollector
    def initialize(dir)
      @path = File.join(dir, 'output.log')
    end

    def options
      { type: 'file', path: @path, sync: true } # sync as docs/buffering.md recommends for files
    end

    def received
      return [] unless File.exist?(@path)
      File.readlines(@path).map { |line| Received.parse(line, nil) }
    end

    def start; end
    def stop; end
    def finish; end
    def close; end
  end

  COLLECTORS = {
    'tcp' => TcpCollector, 'tls' => TlsCollector, 'http' => HttpCollector,
    'redis' => RedisCollector, 'file' => FileCollector
  }.freeze
end
