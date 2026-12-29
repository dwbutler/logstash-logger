require 'socket'
require 'json'

# A loopback server that answers the Kinesis and Firehose requests that send
# records, accepts all of them, and keeps their data. Nothing leaves 127.0.0.1.
class AWSEndpoint
  def initialize
    @tcp = TCPServer.new('127.0.0.1', 0)
    @records = Queue.new
    @thread = Thread.new { serve }
  end

  def url
    "http://127.0.0.1:#{@tcp.addr[1]}"
  end

  # The data of all records received so far
  def records
    Array.new(@records.size) { @records.pop }
  end

  def close
    @thread.kill
    @thread.join(1)
    @tcp.close
  end

  private

  def serve
    loop do
      client = @tcp.accept
      answer(client)
    rescue SystemCallError, IOError
      next
    ensure
      client&.close
    end
  end

  def answer(client)
    length = 0
    while (line = client.gets) && line != "\r\n"
      length = line[/\d+/].to_i if line.match?(/\Acontent-length:/i)
    end
    records = JSON.parse(client.read(length))['Records']
    records.each { |record| @records << record['Data'].unpack1('m') }

    results = Array.new(records.size) { { SequenceNumber: '1', ShardId: 's', RecordId: '1' } }
    body = JSON.generate(FailedRecordCount: 0, Records: results, FailedPutCount: 0, RequestResponses: results)
    client.write("HTTP/1.1 200 OK\r\nContent-Type: application/x-amz-json-1.1\r\n" \
                 "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  end
end
