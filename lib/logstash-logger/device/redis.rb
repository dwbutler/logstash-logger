require 'redis'

module LogStashLogger
  module Device
    class Redis < Connectable
      DEFAULT_LIST = 'logstash'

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
        delete_unknown_keywords(opts)

        @redis_options = opts
      end

      def connect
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

      private

      def normalize_path(opts)
        path = opts.fetch(:path, nil)
        if path
          opts[:db] = path.delete("/").to_i unless path.empty?
          opts.delete(:path)
        end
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
