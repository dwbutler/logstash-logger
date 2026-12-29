require 'openssl'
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

      # Numeric options of the client, including ones that only some of its
      # versions know
      SECONDS_OPTIONS = %i[
        timeout connect_timeout read_timeout write_timeout idle_timeout
        reconnect_delay reconnect_delay_max
      ].freeze
      INTEGER_OPTIONS = %i[db reconnect_attempts protocol tcp_keepalive].freeze

      attr_accessor :list

      def initialize(opts)
        super
        @list = opts.delete(:list) || DEFAULT_LIST
        @buffer_group = @list

        # First, so that a db that the path overrides is not checked
        normalize_path(opts)
        convert_numbers(opts)
        translate_ssl_enable(opts)
        delete_unknown_keywords(opts)

        @redis_options = opts
      end

      def connect
        validate_ssl_enable! if @ssl_enabled
        @io = build_client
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

      # The client's errors about its url option repeat the URL
      def build_client
        ::Redis.new(@redis_options)
      rescue ::URI::InvalidURIError
        raise ::URI::InvalidURIError,
          "url is not a valid URL. Special characters in it must be percent-encoded.", cause: nil
      rescue ArgumentError => e
        raise unless @redis_options[:url] && e.message.start_with?('Unknown URL scheme', 'invalid value for Integer')
        raise ArgumentError,
          "url is not a valid Redis URL. Use redis://host:port/db, rediss://host:port/db or unix://path.", cause: nil
      end

      # Only Strings are converted: ENV and URI query values arrive as strings.
      def convert_numbers(opts)
        SECONDS_OPTIONS.each do |name|
          convert_string(opts, name, 'a number of seconds') { |value| Float(value) }
        end
        INTEGER_OPTIONS.each do |name|
          convert_string(opts, name, 'a whole number') { |value| Integer(value, 10) }
        end
      end

      def convert_string(opts, name, expected)
        value = opts[name]
        opts[name] = yield(value) if value.is_a?(String)
      rescue ArgumentError
        raise ArgumentError, "#{name} must be #{expected}: #{value.inspect}"
      end

      # Only a number in the path chooses the database. With any other path, such
      # as a lone slash, db applies, or else database 0.
      def normalize_path(opts)
        path = opts.delete(:path)
        return if path.nil? || path.empty?

        database = path.delete("/")
        if database.match?(/\A[+-]?\d/)
          opts[:db] = database.to_i
        else
          opts[:db] ||= 0
        end
      end

      # A false ssl wins over ssl_enable. A false ssl_enable is only removed, so
      # that a rediss:// url still uses TLS.
      def translate_ssl_enable(opts)
        ssl_enable = parse_boolean(opts.delete(:ssl_enable))
        # In a URI, ssl is a String, and a true one means the same as ssl_enable
        ssl_enable = opts[:ssl] = parse_boolean(opts[:ssl]) if opts[:ssl].is_a?(String)
        return if !ssl_enable || opts[:ssl] == false

        opts[:ssl] = true
        opts[:ssl_params] = { verify_mode: OpenSSL::SSL::VERIFY_PEER }.merge(opts[:ssl_params] || {})
        opts[:driver] ||= :ruby if client_version >= 5
        @ssl_enabled = true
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
