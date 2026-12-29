require 'socket'

# A loopback TCP server that keeps the lines it receives. It can be stopped, so
# that connections are refused, and started again on the same port.
class LineCollector
  attr_reader :port

  def initialize(start: true)
    @received = Queue.new
    @lines = []
    @port = 0
    self.start
    stop unless start
  end

  def start
    @server = TCPServer.new('127.0.0.1', @port)
    @port = @server.addr[1]
    @clients = Queue.new
    @acceptor = Thread.new(@server, @clients) do |server, clients|
      loop do
        client = server.accept
        clients << client
        Thread.new { read_lines(client) }
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  def stop
    @acceptor.kill
    @acceptor.join(5)
    @server.close
    @clients.pop.close until @clients.empty?
  end

  # Everything received so far
  def lines
    @lines << @received.pop until @received.empty?
    @lines
  end

  private

  def read_lines(client)
    while (line = client.gets)
      @received << line.chomp
    end
  rescue IOError, SystemCallError
    nil
  end
end
