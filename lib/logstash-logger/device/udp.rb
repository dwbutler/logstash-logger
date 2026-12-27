require 'logstash-logger/device/udp/oversized_record'

module LogStashLogger
  module Device
    class UDP < Socket
      # Largest payload of one IPv4 UDP datagram, and the largest allowed value:
      # 65,535 (IPv4 packet) - 20 (IPv4 header) - 8 (UDP header). IPv6 allows a
      # little more. Hosts or collectors with a smaller limit (macOS allows 9216
      # bytes by default) need a lower :max_datagram_size.
      DEFAULT_MAX_DATAGRAM_SIZE = 65_507
      MIN_MAX_DATAGRAM_SIZE = 512

      attr_reader :max_datagram_size

      # The option is checked before super, which starts the buffer's flush
      # timer and at_exit hook, so an invalid value leaves nothing running.
      def initialize(opts)
        @max_datagram_size = parse_max_datagram_size(opts.fetch(:max_datagram_size, DEFAULT_MAX_DATAGRAM_SIZE))
        super
      end

      # The socket is always in sync mode, whatever the device's sync is. If Ruby
      # buffered the writes, it would join several records into one datagram.
      def connect
        @io = connected_socket.tap do |socket|
          socket.sync = true
        end
      end

      # Each record is sent as one datagram. A record larger than
      # max_datagram_size, or one the host rejects as too large for a datagram,
      # is replaced by a small placeholder record (see OversizedRecord), so the
      # collector still sees that something was logged.
      def write_one(message)
        oversized = message.is_a?(String) && message.bytesize > max_datagram_size
        with_connection do
          send_datagram(message, oversized ? :placeholder : :record)
        end
      end

      private

      # IPv6 is only for hosts without an IPv4 address. UDP may not notice
      # that nothing listens at an address, so a name with both kinds, such as
      # localhost, keeps using IPv4. A lookup that failed only for now says
      # nothing about the host's addresses, so it is left to the next retry.
      def connected_socket
        open_socket
      rescue SocketError => e
        raise if temporary_lookup_failure?(e)
        begin
          open_socket(::Socket::AF_INET6)
        rescue SocketError
          raise e
        end
      end

      # IPv4 without an argument. Given AF_INET, a socket on JRuby accepts an
      # IPv6 address and fails only when it is written to.
      def open_socket(*family)
        socket = UDPSocket.new(*family)
        socket.connect(@host, @port)
        socket
      rescue StandardError
        socket&.close
        raise
      end

      # JRuby does not give the reason for a failed lookup
      def temporary_lookup_failure?(error)
        defined?(::Socket::EAI_AGAIN) && error.respond_to?(:error_code) && error.error_code == ::Socket::EAI_AGAIN
      end

      # Sends the record, its placeholder, or the placeholder's notice alone,
      # moving to the next, smaller one each time the host rejects a datagram
      # as too large (its limit is below max_datagram_size).
      def send_datagram(message, form)
        @io.write(datagram(message, form))
      rescue Errno::EMSGSIZE => e
        log_error(e)
        smaller = { record: :placeholder, placeholder: :notice }[form]
        return log_warning("unrecoverable error, aborting write") unless smaller
        send_datagram(message, smaller)
      end

      def datagram(message, form)
        case form
        when :record then message
        when :placeholder
          log_warning("replacing a record of #{message.to_s.bytesize} bytes that does not fit in one datagram (max_datagram_size: #{max_datagram_size})")
          oversized_record(message).placeholder
        else oversized_record(message).notice_placeholder
        end
      end

      def oversized_record(message)
        OversizedRecord.new(message, max_datagram_size, warn: method(:log_warning))
      end

      def parse_max_datagram_size(value)
        bytes = Integer(value)
        return bytes if (MIN_MAX_DATAGRAM_SIZE..DEFAULT_MAX_DATAGRAM_SIZE).cover?(bytes)
        raise ArgumentError, "max_datagram_size must be #{MIN_MAX_DATAGRAM_SIZE}..#{DEFAULT_MAX_DATAGRAM_SIZE} bytes: #{value.inspect}"
      rescue TypeError
        raise ArgumentError, "max_datagram_size must be a number of bytes: #{value.inspect}"
      end
    end
  end
end
