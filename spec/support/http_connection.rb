require 'net/http'

# Stands in for the connection the HTTP output opens for each request, so that
# specs can stub the answer to its post(path, body, headers).
module HTTPConnectionHelper
  def http_connection
    @http_connection ||= instance_double(Net::HTTP).tap do |connection|
      allow(Net::HTTP).to receive(:start) { |*_args, &request| request.call(connection) }
    end
  end
end

RSpec.configure { |config| config.include HTTPConnectionHelper }
