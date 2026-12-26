require 'redis'

module LogStashLogger
  module Device
    class Redis < Connectable
      DEFAULT_LIST = 'logstash'
      MINIMUM_JRUBY_OPENSSL_VERSION = '0.19.0'

      # Options of this library that are still in opts once Connectable has
      # read them, and that every output accepts or ignores
      LOGGER_OPTIONS = %i[
        sync error_logger
        buffer_max_items buffer_max_interval buffer_logger
        formatter customize_event logger_class
      ].freeze

      attr_accessor :list

      def initialize(opts)
        super
        @list = opts.delete(:list) || DEFAULT_LIST
        @buffer_group = @list

        normalize_path(opts)
        translate_ssl_enable(opts)
        delete_unknown_keywords(opts)

        @redis_options = opts
      end

      def connect
        validate_ssl_enable! if @ssl_enabled
        @io = ::Redis.new(@redis_options)
      end

      def reconnect
        @io.client.reconnect
      rescue => e
        log_error(e)
      end

      def with_connection
        connect unless connected?
        yield
      rescue ::Redis::InheritedError
        reconnect
        retry
      rescue => e
        log_error(e)
        disconnect
        raise
      end

      def write_batch(messages, list = nil)
        list ||= @list
        with_connection do
          @io.rpush(list, messages)
        end
      end

      def write_one(message, list = nil)
        write_batch(message, list)
      end

      def close!
        @io && @io.quit
      end

      # Leaves out the client's options, which can contain a password
      def inspect
        "#<#{self.class} list=#{@list.inspect}>"
      end

      private

      def normalize_path(opts)
        path = opts.fetch(:path, nil)
        if path
          opts[:db] = path.delete("/").to_i unless path.empty?
          opts.delete(:path)
        end
      end

      # The client's own option is ssl, which wins when both are set. A false
      # ssl_enable is only removed, so that a rediss:// url still uses TLS. A
      # String, such as a value from a URI, enables TLS unless it is "false".
      def translate_ssl_enable(opts)
        enabled = opts.delete(:ssl_enable)
        return if !enabled || enabled.to_s.strip.casecmp?('false')
        return unless opts[:ssl].nil?
        opts[:ssl] = true
        @ssl_enabled = true
        opts[:driver] ||= :ruby if client_version >= 5
      end

      # With client 5 and later, ssl_enable supports the client's ruby driver,
      # and on JRuby it needs MINIMUM_JRUBY_OPENSSL_VERSION.
      def validate_ssl_enable!
        return if client_version < 5

        driver = @redis_options[:driver]
        unless %w[ruby RedisClient::RubyConnection].include?(driver.to_s)
          raise ArgumentError, "ssl_enable supports only the ruby driver of the Redis client, not #{driver}"
        end

        if RUBY_ENGINE == 'jruby' && Gem::Version.new(JOpenSSL::VERSION) < Gem::Version.new(MINIMUM_JRUBY_OPENSSL_VERSION)
          raise ArgumentError, "ssl_enable on a Redis output requires jruby-openssl " \
            "#{MINIMUM_JRUBY_OPENSSL_VERSION} or later, not #{JOpenSSL::VERSION}"
        end
      end

      def client_version
        ::Redis::VERSION.to_i
      end

      # Redis client 5 and later raises an ArgumentError for a keyword it does
      # not know, so remove the options that belong to this library. Anything
      # else is left for the client to check.
      def delete_unknown_keywords(opts)
        LOGGER_OPTIONS.each { |option| opts.delete(option) }
      end
    end
  end
end
