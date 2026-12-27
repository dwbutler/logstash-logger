require 'openssl'
require 'ipaddr'

module LogStashLogger
  module Device
    class TCP < Socket
      include WriteDeadline

      DEFAULT_CONNECT_TIMEOUT = 5

      # The longest a close or an exit waits for the collector to end the
      # connection too, in seconds. write_timeout applies if it is shorter, or if
      # the collector has not finished the TLS 1.3 handshake on its side.
      FINISH_TIMEOUT = 1

      attr_reader :ssl_certificate, :connect_timeout

      def initialize(opts)
        super

        @ssl_certificate = opts[:ssl_certificate]
        @ssl_context = opts[:ssl_context]
        @use_ssl = !!(@ssl_certificate || opts[:ssl_context])
        @use_ssl = opts[:ssl_enable] if opts.has_key? :ssl_enable
        @verify_hostname = opts.fetch(:verify_hostname, true)
        @connect_timeout = parse_timeout(:connect_timeout, opts.fetch(:connect_timeout, DEFAULT_CONNECT_TIMEOUT))
        @write_timeout = parse_timeout(:write_timeout, opts.fetch(:write_timeout, DEFAULT_WRITE_TIMEOUT))
        validate_ssl_certificate! if use_ssl? && @ssl_certificate && !@ssl_context
        # Records already written need finish_connection at exit even if
        # buffer_flush_at_exit is off
        AT_EXIT_REGISTRY[self] = true
      end

      # The TLS context used for the connection. Without an operator-supplied
      # :ssl_context, the server certificate is always verified: against the
      # :ssl_certificate file when one is given, otherwise against the system
      # trust store.
      def ssl_context
        return unless use_ssl?
        @ssl_context || certificate_context || default_context
      end

      def use_ssl?
        @use_ssl
      end

      def connect
        if use_ssl?
          ssl_handshake
          verify_hostname!
        end
        io
      end

      def io
        forget_connection_after_fork
        @io ||= if use_ssl?
          ssl_io
        else
          tcp_io
                end
      end

      protected

      # Ends the connection without losing what was written to it. If a socket
      # is closed while it holds received data that nobody read, or if data
      # arrives after that, the system resets the connection, and records the
      # collector has not read yet are lost. A TLS 1.3 server normally sends
      # something: its session tickets, at any time after the handshake.
      #
      # So this says that no more records will come, then reads and discards what
      # the collector sends until it ends the connection as well. A collector
      # that keeps up does so at once. One that is behind is given
      # FINISH_TIMEOUT seconds; the system still delivers the records afterwards.
      def finish_connection
        forget_connection_after_fork
        return unless @io
        # Only for data written with write_timeout: nil, which Ruby may buffer
        @io.flush
        socket = @io.to_io
        tickets_expected = use_ssl? && @io.ssl_version == 'TLSv1.3'
        send_close_notify(socket) if use_ssl?
        socket.shutdown(::Socket::SHUT_WR)
        discard_received(socket, tickets_expected)
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil # The connection is already gone
      ensure
        # Not @io.close, which would use the TLS session again
        @io, socket = nil, @io&.to_io
        socket&.close
      end

      def finish_timeout
        [FINISH_TIMEOUT, @write_timeout].compact.min
      end

      # Ends the TLS session but leaves the TCP connection open
      def send_close_notify(socket)
        return unless ::IO.select(nil, [socket], nil, finish_timeout)
        @io.sync_close = false
        @io.sysclose
      end

      # Reads from the TCP socket, also with TLS: the content does not matter,
      # and non-blocking reads from a TLS socket behave differently on JRuby.
      # Nothing has read from the socket since the handshake, so if it is empty,
      # expected session tickets are still to come. The collector then gets as
      # long as for a write, because closing before they arrive loses records.
      def discard_received(socket, tickets_expected)
        timeout = tickets_expected ? @write_timeout || DEFAULT_WRITE_TIMEOUT : finish_timeout
        deadline = monotonic_now + timeout
        while (remaining = deadline - monotonic_now) > 0
          return unless ::IO.select([socket], nil, nil, remaining)
          return if socket.read_nonblock(16_384, exception: false).nil?
          if tickets_expected
            tickets_expected = false
            deadline = [deadline, monotonic_now + finish_timeout].min
          end
        end
      end

      # The TLS handshake is bounded by connect_timeout, so a server that
      # accepts the TCP connection but never answers cannot hold the thread.
      # One deadline covers both the TCP connect, which io makes, and the
      # handshake.
      def ssl_handshake
        return io.connect unless @connect_timeout
        deadline = monotonic_now + @connect_timeout
        ssl = io
        loop do
          case ssl.connect_nonblock(exception: false)
          when :wait_readable then wait_for_socket(deadline, :read, "TLS handshake", @connect_timeout)
          when :wait_writable then wait_for_socket(deadline, :write, "TLS handshake", @connect_timeout)
          else return
          end
        end
      end

      def tcp_io
        TCPSocket.new(@host, @port, **tcp_timeouts).tap do |socket|
          socket.sync = sync unless sync.nil?
        end
      end

      # connect_timeout also bounds name resolution where Ruby supports it;
      # JRuby's TCPSocket has no resolv_timeout.
      def tcp_timeouts
        timeouts = { connect_timeout: @connect_timeout }
        timeouts[:resolv_timeout] = @connect_timeout if RUBY_ENGINE == 'ruby'
        timeouts
      end

      def ssl_io
        socket = tcp_io
        begin
          OpenSSL::SSL::SSLSocket.new(socket, ssl_context).tap do |ssl|
            # Closing the TLS socket also closes the TCP socket underneath it
            ssl.sync_close = true
            # SNI is only sent for DNS names, never for IP addresses
            ssl.hostname = hostname unless ip_address?(hostname)
          end
        rescue StandardError
          socket.close rescue nil
          raise
        end
      end

      # Trusts the certificate (or CA bundle) in the :ssl_certificate file, in
      # addition to the system trust store.
      def certificate_context
        return unless @ssl_certificate
        @certificate_context ||= verifying_context(ca_file: @ssl_certificate)
      end

      # Used when TLS is enabled without an :ssl_context or :ssl_certificate.
      def default_context
        @default_context ||= verifying_context
      end

      def verifying_context(params = {})
        OpenSSL::SSL::SSLContext.new.tap do |ctx|
          # VERIFY_PEER, hostname verification and the system certificate store
          ctx.set_params(params)
          # Honour an explicit verify_hostname: false
          ctx.verify_hostname = !!@verify_hostname
        end
      end

      def validate_ssl_certificate!
        path = @ssl_certificate.to_s
        unless ::File.file?(path) && ::File.readable?(path)
          raise ArgumentError, "ssl_certificate must be a readable certificate file: #{path.inspect}"
        end
        OpenSSL::X509::Certificate.new(::File.read(path))
      rescue OpenSSL::X509::CertificateError => e
        raise ArgumentError, "ssl_certificate #{path.inspect} is not a PEM or DER certificate: #{e.message}"
      end

      def ip_address?(name)
        IPAddr.new(name.to_s)
        true
      rescue IPAddr::Error
        false
      end

      def verify_hostname?
        return false unless use_ssl?
        !! @verify_hostname
      end

      def verify_hostname!
        @io.post_connection_check(hostname) if verify_hostname?
      end

      def hostname
        if String === @verify_hostname
          @verify_hostname
        else
          @host
        end
      end
    end
  end
end
